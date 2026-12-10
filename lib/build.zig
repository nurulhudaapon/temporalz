const std = @import("std");
const targets = @import("tools/targets.zig");

pub fn build(b: *std.Build) !void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const force_build_rust = b.option(bool, "build-rust", "Always build Rust library from source") orelse false;

    const arch_str = @tagName(target.result.cpu.arch);
    const os_str = @tagName(target.result.os.tag);
    const abi = target.result.abi;
    const target_triple = if (abi == .none)
        b.fmt("{s}-{s}", .{ arch_str, os_str })
    else
        b.fmt("{s}-{s}-{s}", .{ arch_str, os_str, @tagName(abi) });
    const prebuilt_name = targets.prebuiltName(b, target);

    const lib_name = if (target.result.os.tag == .windows and abi == .msvc)
        "temporal_capi.lib"
    else
        "libtemporal_capi.a";

    // --- Module --- //
    // WASI: Zig 0.18 no longer ships wasi-libc, so the libc symbols the Rust
    // `wasm32-wasip1` build needs are provided by `src/libc/wasi.zig`.
    const is_wasm_no_libc = switch (target.result.os.tag) {
        .freestanding, .wasi => true,
        else => false,
    };
    const mod = b.addModule("libtemporal", .{
        .root_source_file = b.path("src/lib.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = !is_wasm_no_libc,
    });


    // --- Rust Misc Deps --- //
    if (target.result.os.tag == .windows) {
        // Rust std: env (userenv), networking (ws2_32), WaitOnAddress & co (synchronization).
        mod.linkSystemLibrary("userenv", .{});
        mod.linkSystemLibrary("ws2_32", .{});
        mod.linkSystemLibrary("synchronization", .{});
    }
    const unwind_stubs = b.addLibrary(.{ .linkage = .static, .name = "unwind_stubs", .root_module = b.createModule(.{
        .root_source_file = b.path("src/libunwind.zig"),
        .target = target,
        .optimize = optimize,
    }) });
    mod.linkLibrary(unwind_stubs);
    if (target.result.os.tag == .wasi) {
        const wasi_libc = b.addLibrary(.{ .linkage = .static, .name = "wasi_libc", .root_module = b.createModule(.{
            .root_source_file = b.path("src/libc/wasi.zig"),
            .target = target,
            .optimize = optimize,
        }) });
        mod.linkLibrary(wasi_libc);
    }

    // Development steps are only offered when this is the package being built,
    // not when it is a dependency. (`b.isRoot()` was removed in Zig 0.18 by
    // ziglang/zig@8ff41f2; this is the check std itself now uses.)
    const is_root = b.package.pkg_hash.len == 0;

    // --- Steps: update prebuilt dependency hashes --- //
    if (is_root) {
        const update_step = b.step("update", "Fetch prebuilt packages and update build.zig.zon");
        addPrebuiltDependencyFetches(b, update_step);
    }

    // --- Step: regenerate src/lib.zig --- //
    if (is_root) {
        const bindings_step = b.step("bindings", "Regenerate src/lib.zig from the temporal_capi C headers (translate-c)");
        addBindingsGeneration(b, bindings_step);
    }

    // --- Static lib resolution (prebuilt or source) --- //
    var selected_lib_file: std.Build.LazyPath = undefined;

    if (!force_build_rust and targets.isDeclared(prebuilt_name)) {
        const prebuilt_dep = b.lazyDependency(prebuilt_name, .{}) orelse {
            return;
        };
        // std.log.info("using prebuilt libtemporal for {s}", .{prebuilt_name});
        selected_lib_file = prebuilt_dep.path(lib_name);
    } else {
        std.log.info("building libtemporal from source for {s}, requires rust toolchain", .{target_triple});
        const build_crab = lazyImport(b, "build_crab") orelse return;

        var zig_target = target.result;
        if (zig_target.os.tag == .windows) zig_target.abi = .gnu;
        const rust_target_str: []const u8 = if (zig_target.cpu.arch == .arm and zig_target.os.tag == .linux)
            switch (zig_target.abi) {
                .gnu, .none => "armv7-unknown-linux-gnueabihf",
                .gnusf, .sf => "armv7-unknown-linux-gnueabi",
                .musl => "armv7-unknown-linux-musleabihf",
                .muslsf => "armv7-unknown-linux-musleabi",
                else => "armv7-unknown-linux-gnueabihf",
            }
        else blk: {
            const rust_target = build_crab.rust.Target.fromZig(zig_target) catch
                @panic("unable to convert target triple to Rust");
            break :blk b.fmt("{f}", .{rust_target});
        };
        const build_dir = build_crab.addCargoBuild(
            b,
            .{
                .manifest_path = b.path("Cargo.toml"),
                .cargo_args = if (optimize == .debug) &.{} else &.{"--release"},
                .rust_target = .{ .value = rust_target_str },
            },
            .{
                .optimize = .ReleaseSafe,
            },
        );
        selected_lib_file = build_dir.path(b, lib_name);
    }

    mod.addObjectFile(selected_lib_file);

    // --- Install Step (for publishing) --- //
    const install_lib = b.addInstallFile(selected_lib_file, b.fmt("lib/{s}/{s}", .{ prebuilt_name, lib_name }));
    b.getInstallStep().dependOn(&install_lib.step);
}

/// Translates `src/lib.h` with translate-c and writes the trimmed result to
/// `src/lib.zig`. `translate_c` and `temporal_rs` are lazy and tied to `step`, so
/// they are only fetched when `zig build bindings` actually runs.
fn addBindingsGeneration(b: *std.Build, step: *std.Build.Step) void {
    const temporal_rs = b.dependencyStep(step, "temporal_rs", .{});
    const translate_c = b.dependencyStep(step, "translate_c", .{});
    if (temporal_rs == null or translate_c == null) return;
    // Only reached once `translate_c` is fetched, so this marks nothing as needed.
    const Translator = (lazyImport(b, "translate_c") orelse return).Translator;

    // The C headers only include the libc headers in `src/libc`, so the output
    // is the same for every target: translate for the host.
    const translated: Translator = .init(b, translate_c.?, .{
        .name = "lib",
        .c_source_file = b.path("src/lib.h"),
        .target = b.graph.host,
        .optimize = null,
        .link_libc = false,
        .default_init = true,
    });
    translated.addIncludePath(temporal_rs.?.path("crates/temporal_capi/bindings/c"));
    translated.addIncludePath(b.path("src/libc"));

    const trim = b.addRunArtifact(b.addExecutable(.{
        .name = "trim_bindings",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tools/trim_bindings.zig"),
            .target = b.graph.host,
        }),
    }));
    trim.addFileArg(translated.output_file);
    const trimmed = trim.addOutputFileArg("lib.zig");

    const update = b.addUpdateSourceFiles();
    update.addCopyFileToSource(trimmed, "src/lib.zig");
    step.dependOn(&update.step);
}

/// For each prebuilt target: fetch it, save it to build.zig.zon, then set its
/// `.version` and the matching versioned hash (`zig fetch` can't do either).
fn addPrebuiltDependencyFetches(b: *std.Build, parent: *std.Build.Step) void {
    const zon_version = b.addExecutable(.{
        .name = "zon_version",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tools/zon_version.zig"),
            .target = b.graph.host,
        }),
    });

    var prev: ?*std.Build.Step = null;

    inline for (targets.config.targets) |target_triple| {
        const url = targets.releaseUrl(b, target_triple);

        const save = b.addSystemCommand(&.{
            b.graph.zig_exe,
            "fetch",
            b.fmt("--save={s}", .{target_triple}),
            url,
        });
        save.setName(b.fmt("save {s}", .{target_triple}));
        save.setCwd(b.path("."));
        save.has_side_effects = true;
        save.expectExitCode(0);
        _ = save.captureStdErr(.{});
        if (prev) |p| save.step.dependOn(p);

        const set_version = b.addRunArtifact(zon_version);
        set_version.setName(b.fmt("set version {s}", .{target_triple}));
        set_version.setCwd(b.path("."));
        set_version.has_side_effects = true;
        set_version.addArgs(&.{ "build.zig.zon", target_triple, targets.config.version });
        set_version.step.dependOn(&save.step);

        parent.dependOn(&set_version.step);
        prev = &set_version.step;
    }
}

/// Like `b.lazyImport(@This(), dep_name)`. In Zig 0.18.0-dev.1708 that returns
/// the asking package's own build.zig (not the dependency's) whenever this
/// package is itself a dependency, so look the dependency's hash up here.
inline fn lazyImport(b: *std.Build, comptime dep_name: []const u8) ?type {
    const runner = @import("root");
    const deps = runner.dependencies;
    const own_deps = comptime if (@This() == runner.root) deps.root_deps else for (@typeInfo(deps.packages).@"struct".decl_names) |hash| {
        const pkg = @field(deps.packages, hash);
        if (@hasDecl(pkg, "build_zig") and pkg.build_zig == @This()) break pkg.deps;
    } else @compileError("libtemporal's build.zig not found in @dependencies");
    const dep_hash = comptime for (own_deps) |dep| {
        if (std.mem.eql(u8, dep[0], dep_name)) break dep[1];
    } else @compileError("no dependency named '" ++ dep_name ++ "' in build.zig.zon");

    const pkg = @field(deps.packages, dep_hash);
    if (@hasDecl(pkg, "available") and !pkg.available) {
        b.declareDependency(dep_name);
        return null;
    }
    return pkg.build_zig;
}
