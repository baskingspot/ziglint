//! ziglint as a library: `lint` runs the rules and returns what they found.
//!
//! It does not print, exit, or read `.ziglint.zon`. The caller chooses the
//! files and the rules, and decides what to do with the diagnostics.
//!
//! A tool that runs the binary instead can use `ziglint --format=json`, which
//! prints one JSON object per finding with `code`, `path`, `line`, `column`,
//! and `message`.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const testing = std.testing;

const Config = @import("Config.zig");
const Linter = @import("Linter.zig");
const Session = @import("Session.zig");

/// One edit: replace the bytes `start..end` of the source with `replacement`.
pub const Fix = Linter.Fix;
/// A rule, named by its code: `.Z011`. `Rule.Config` has a field per rule.
pub const Rule = @import("rules.zig").Rule;

const max_file_bytes = 16 * 1024 * 1024;

// ast-grep-ignore: public-struct-field-default -- a file on disk has only a path
pub const File = struct {
    /// Where the file is, which decides what its imports mean. `lint` also
    /// takes a path that is not on disk, when `source` is set; the rules that
    /// need types then say less.
    path: []const u8,
    /// The text to lint instead of what is on disk, such as an unsaved buffer.
    source: ?[:0]const u8 = null,
};

// ast-grep-ignore: public-struct-field-default -- options bag: call sites override one knob
pub const Options = struct {
    /// Which rules run. The default is ziglint's own.
    rules: Rule.Config = .{},
    /// Zig's `lib` directory. Rules that need the types or the deprecations of
    /// `std` find less without it.
    zig_lib_path: ?[]const u8 = null,
    /// Where imported packages are found: `ZIG_LOCAL_PKG_DIR` and `HOME`.
    environ_map: ?*const std.process.Environ.Map = null,
};

pub const Diagnostic = struct {
    /// `File.path`, as it was given.
    path: []const u8,
    /// Line and column count from 1. The column counts bytes.
    line: u32,
    column: u32,
    rule: Rule,
    message: []const u8,
    /// The edits that resolve this, to be applied together. Empty when there
    /// is no mechanical fix.
    fixes: []const Fix,
};

/// Lint `files` together, so a rule can follow an import from one to another.
/// Those that a `ziglint-ignore` comment or `options.rules` turns off are left
/// out. The rest come in the order of `files`, and by line within a file.
///
/// The result is allocated in `arena`, except for each `path`. `gpa` is for
/// memory that is freed before this returns.
pub fn lint(
    gpa: Allocator,
    arena: Allocator,
    io: Io,
    files: []const File,
    options: Options,
) ![]const Diagnostic {
    const config: Config = .{ .rules = options.rules };
    var session: Session = .init(gpa, io, options.zig_lib_path, options.environ_map);
    defer session.deinit();
    for (files) |file| session.load(file.path);
    for (files) |file| if (file.source) |source| try session.setSource(file.path, source);

    var diagnostics: std.ArrayList(Diagnostic) = .empty;
    for (files) |file| {
        var on_disk: ?[:0]const u8 = null;
        defer if (on_disk) |source| gpa.free(source);
        var linter = session.linter(file.path, &config) orelse linter: {
            if (file.source == null) on_disk = try Io.Dir.cwd().readFileAllocOptions(
                io,
                file.path,
                gpa,
                .limited(max_file_bytes),
                .@"1",
                0,
            );
            break :linter Linter.init(gpa, file.source orelse on_disk.?, file.path, &config);
        };
        defer linter.deinit();
        linter.lint();

        std.mem.sort(Linter.Diagnostic, linter.diagnostics.items, {}, isBefore);
        for (linter.diagnostics.items) |found| {
            if (!config.isRuleEnabled(found.rule)) continue;
            var message: Io.Writer.Allocating = .init(arena);
            found.rule.writeMessage(&message.writer, found.context, false) catch
                return error.OutOfMemory;
            const fixes = try arena.dupe(Fix, found.fixes);
            for (fixes) |*fix| fix.replacement = try arena.dupe(u8, fix.replacement);
            try diagnostics.append(arena, .{
                .path = file.path,
                .line = found.line,
                .column = found.column,
                .rule = found.rule,
                .message = message.written(),
                .fixes = fixes,
            });
        }
    }
    return diagnostics.items;
}

fn isBefore(_: void, a: Linter.Diagnostic, b: Linter.Diagnostic) bool {
    return if (a.line != b.line) a.line < b.line else a.column < b.column;
}

fn testLint(
    arena: Allocator,
    dir: Io.Dir,
    files: []const File,
    options: Options,
) ![]const Diagnostic {
    const paths = try arena.dupe(File, files);
    const root = try dir.realPathFileAlloc(testing.io, ".", arena);
    for (paths) |*file| file.path = try Io.Dir.path.join(arena, &.{ root, file.path });
    return lint(testing.allocator, arena, testing.io, paths, options);
}

test "lint follows imports, honors ignores and options, and returns fixes" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const dep =
        \\pub const Thing = struct {
        \\    /// Deprecated: use `new`.
        \\    pub fn old(_: Thing) void {}
        \\};
        \\
    ;
    const main =
        \\const Thing = @import("dep.zig").Thing;
        \\
        \\const thing: Thing = Thing{};
        \\pub fn run() void {
        \\    thing.old();
        \\    thing.old(); // ziglint-ignore: Z011
        \\}
        \\
    ;
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "dep.zig", .data = dep });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "main.zig", .data = main });

    const found = try testLint(arena, tmp.dir, &.{.{ .path = "main.zig" }}, .{});
    try testing.expectEqual(2, found.len);
    try testing.expectEqual(Rule.Z010, found[0].rule);
    try testing.expectEqual(3, found[0].line);
    try testing.expectEqual(22, found[0].column);
    try testing.expectEqual(Rule.Z011, found[1].rule);
    try testing.expectEqual(5, found[1].line);
    try testing.expectStringEndsWith(found[1].path, "main.zig");
    try testing.expect(std.mem.find(u8, found[1].message, "use `new`") != null);

    const other_rules = try testLint(arena, tmp.dir, &.{.{ .path = "main.zig" }}, .{
        .rules = .{ .Z010 = .{ .enabled = false }, .Z024 = .{ .max_length = 39 } },
    });
    try testing.expectEqual(2, other_rules.len);
    try testing.expectEqual(Rule.Z011, other_rules[0].rule);
    try testing.expectEqual(Rule.Z024, other_rules[1].rule);
    try testing.expectEqual(6, other_rules[1].line);

    // An unsaved change to a file that another one imports.
    const undeprecated =
        \\pub const Thing = struct {
        \\    pub fn old(_: Thing) void {}
        \\};
        \\
    ;
    const edited = try testLint(arena, tmp.dir, &.{
        .{ .path = "main.zig" },
        .{ .path = "dep.zig", .source = undeprecated },
    }, .{ .rules = .{ .Z010 = .{ .enabled = false } } });
    try testing.expectEqual(0, edited.len);
}

test "lint takes a file that is not on disk only with its source" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const unused = "const std = @import(\"std\");\n";
    const found = try testLint(arena, tmp.dir, &.{.{ .path = "new.zig", .source = unused }}, .{});
    try testing.expectEqual(1, found.len);
    try testing.expectEqual(Rule.Z013, found[0].rule);
    // The fix deletes the line.
    try testing.expectEqual(1, found[0].fixes.len);
    try testing.expectEqual(0, found[0].fixes[0].start);
    try testing.expectEqual(unused.len, found[0].fixes[0].end);
    try testing.expectEqualStrings("", found[0].fixes[0].replacement);

    const missing: []const File = &.{.{ .path = "new.zig" }};
    try testing.expectError(error.FileNotFound, testLint(arena, tmp.dir, missing, .{}));
}
