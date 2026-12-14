//! Finding the Zig standard library for semantic analysis.
//!
//! `ModuleGraph` needs the standard library path to resolve `std` imports. The
//! command and the language server both use this helper, so they analyze the
//! same module graph.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const testing = std.testing;

/// Ask `zig env` for the library directory. Returns null when Zig is absent,
/// when the command fails, or when the output has no `.lib_dir` field.
pub fn detect(allocator: Allocator, io: Io) !?[]const u8 {
    const result = try std.process.run(allocator, io, .{
        .argv = &.{ "zig", "env" },
        .stdout_limit = .limited(64 * 1024),
        .stderr_limit = .limited(4 * 1024),
    });
    defer allocator.free(result.stdout);
    defer allocator.free(result.stderr);

    switch (result.term) {
        .exited => |code| if (code != 0) return null,
        else => return null,
    }

    return parseLibDir(allocator, result.stdout);
}

/// Extract `.lib_dir = "..."` from `zig env` output.
pub fn parseLibDir(allocator: Allocator, output: []const u8) ?[]const u8 {
    const needle = ".lib_dir = \"";
    const start_idx = std.mem.find(u8, output, needle) orelse return null;
    const value_start = start_idx + needle.len;
    const end_idx = std.mem.findPos(u8, output, value_start, "\"") orelse return null;
    return allocator.dupe(u8, output[value_start..end_idx]) catch null;
}

test "parseLibDir" {
    const output =
        \\.{
        \\    .zig_exe = "/nix/store/zig/bin/zig",
        \\    .lib_dir = "/nix/store/zig/lib",
        \\    .std_dir = "/nix/store/zig/lib/std",
        \\}
    ;
    const result = parseLibDir(testing.allocator, output);
    defer if (result) |path| testing.allocator.free(path);
    try testing.expectEqualStrings("/nix/store/zig/lib", result.?);
}

test "parseLibDir: missing field" {
    try testing.expectEqual(null, parseLibDir(testing.allocator, ".{}"));
}
