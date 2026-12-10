//! Turns translate-c output for `src/lib.h` into the committed `src/lib.zig`.
//!
//! translate-c imports its `c_builtins`/`helpers` modules and appends every
//! preprocessor macro it saw: the compiler's predefined ones (host-specific)
//! and the headers' include guards. None of them are used, so this drops the
//! two imports, cuts the file at the first predefined macro (`__VERSION__`),
//! and prepends a header, leaving a file with no imports.
//!
//! Usage: trim_bindings <translated.zig> <out.zig>

const std = @import("std");

const header =
    \\//! Zig bindings for temporal_capi, generated from `src/lib.h`. Do not edit.
    \\//!
    \\//! Regenerate with `zig build bindings` (run in `lib/`), e.g. after bumping
    \\//! `temporal_rs`. That runs the official translate-c package
    \\//! (https://codeberg.org/ziglang/translate-c) with `link_libc = false` and
    \\//! `default_init = true`, then `tools/trim_bindings.zig`, which removes
    \\//! the imports and the macros translate-c appends.
    \\
    \\
;

const dropped_lines = [_][]const u8{
    "pub const __builtin = @import(\"c_builtins\");",
    "pub const __helpers = @import(\"helpers\");",
};

const macros_start = "pub const __VERSION__ = ";

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const io = init.io;
    const args = try init.minimal.args.toSlice(arena);
    if (args.len != 3) {
        std.log.err("usage: {s} <translated.zig> <out.zig>", .{args[0]});
        return error.InvalidArgs;
    }

    const cwd = std.Io.Dir.cwd();
    const src = try cwd.readFileAlloc(io, args[1], arena, .limited(64 * 1024 * 1024));

    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(arena, header);

    var found_macros = false;
    var lines = std.mem.splitScalar(u8, src, '\n');
    while (lines.next()) |line| {
        if (std.mem.startsWith(u8, line, macros_start)) {
            found_macros = true;
            break;
        }
        if (isDropped(line)) continue;
        try out.appendSlice(arena, line);
        try out.append(arena, '\n');
    }
    if (!found_macros) {
        std.log.err("'{s}' not found; translate-c output format changed?", .{macros_start});
        return error.UnexpectedFormat;
    }

    // Collapse the trailing blank lines into a single newline.
    const trimmed = std.mem.trimEnd(u8, out.items, "\n");
    try cwd.writeFile(io, .{ .sub_path = args[2], .data = try std.mem.concat(arena, u8, &.{ trimmed, "\n" }) });
}

fn isDropped(line: []const u8) bool {
    for (dropped_lines) |d| {
        if (std.mem.eql(u8, line, d)) return true;
    }
    return false;
}
