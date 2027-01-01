//! Applies the mechanical fixes that rules attach to their diagnostics.
//!
//! A fix pass is: lint, collect the edits, splice them into the source, and
//! re-parse. Nothing is written unless the spliced source parses, so a bad
//! fix can break a build at worst in the fixer's own tests, never in a repo.
//! Passes repeat until no rule offers an edit, because wrapping one line
//! often leaves a shorter line that still exceeds the limit.

const std = @import("std");
const print = std.debug.print;
const Io = std.Io;
const mem = std.mem;
const Allocator = mem.Allocator;
const testing = std.testing;
const Ast = std.zig.Ast;

const Config = @import("Config.zig");
const Linter = @import("Linter.zig");
const ModuleGraph = @import("ModuleGraph.zig");
const rules = @import("rules.zig");
const TypeResolver = @import("TypeResolver.zig");

/// Each pass strictly reduces the number of breakable spots, so this is a
/// backstop against a rule that keeps re-fixing its own output, not a budget.
const max_passes = 8;

/// Matches the read limit in main.zig. Files larger than this are not fixed.
const max_file_bytes = 16 * 1024 * 1024;

// ast-grep-ignore: public-struct-field-default -- an accumulator, started at zero
pub const Stats = struct {
    /// Diagnostics whose edits were applied, summed over passes.
    fixes_applied: usize = 0,
    /// Fix passes that changed the source.
    passes: usize = 0,
    /// The source differs from what was read from disk.
    changed: bool = false,
};

/// Which diagnostics may be fixed. Mirrors the filter the reporter uses so
/// that `--ignore` and the config file suppress edits, not just output.
// ast-grep-ignore: public-struct-field-default -- an options bag; nothing ignored by default
pub const Filter = struct {
    config: *const Config,
    ignored_rules: []const rules.Rule = &.{},
    /// When set, fix passes run the semantic rules too. The fixer refreshes
    /// the module's tree from the text it is editing on every pass.
    semantics: ?Semantics = null,

    pub fn allows(self: Filter, rule: rules.Rule) bool {
        for (self.ignored_rules) |ignored| {
            if (ignored == rule) return false;
        }
        return self.config.isRuleEnabled(rule);
    }
};

/// What a fix pass needs to resolve types: a loaded module graph and the
/// module the fixed source belongs to.
// ast-grep-ignore: public-struct-field-default -- a pair, both required by the caller
pub const Semantics = struct {
    graph: *ModuleGraph,
    module_path: []const u8,
};

/// Fixes `path` in place. Returns stats; `changed` tells the caller whether
/// the file was rewritten.
pub fn fixFile(
    allocator: Allocator,
    io: Io,
    path: []const u8,
    filter: Filter,
) !Stats {
    const original = try Io.Dir.cwd().readFileAllocOptions(
        io,
        path,
        allocator,
        .limited(max_file_bytes),
        .@"1",
        0,
    );
    defer allocator.free(original);

    var stats: Stats = .{};
    const fixed = try fixSource(allocator, original, filter, &stats) orelse return stats;
    defer allocator.free(fixed);

    try Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = fixed });
    stats.changed = true;
    return stats;
}

/// Runs fix passes over an in-memory source and returns the new text, or null
/// when nothing changed. The caller owns the result.
pub fn fixSource(
    allocator: Allocator,
    source: [:0]const u8,
    filter: Filter,
    stats: *Stats,
) !?[:0]u8 {
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // A file that does not parse has no reliable node positions, so every
    // rule is guessing. Leave it to the reporter.
    {
        var tree = try parseTree(arena, source) orelse return null;
        tree.deinit(arena);
    }

    // Every fix inserts `\n`, and the renderer rewrites CRLF as LF, so a fix
    // pass would convert the whole file's line endings. Skip instead.
    if (mem.find(u8, source, "\r\n") != null) return null;

    var current: [:0]const u8 = source;
    while (stats.passes < max_passes) {
        var maybe_resolver: ?TypeResolver = null;
        var module_path: []const u8 = "";
        var module_tree: ?Ast = null;
        var module_source: ?[:0]const u8 = null;
        if (filter.semantics) |sem| {
            module_path = sem.module_path;
            if (sem.graph.setModuleSource(sem.module_path, current)) |_| {
                if (sem.graph.getModule(sem.module_path)) |mod| {
                    module_path = mod.path;
                    module_tree = mod.tree;
                    module_source = mod.source;
                }
                maybe_resolver = .init(arena, sem.graph);
            } else |_| {}
        }

        var linter: Linter = if (maybe_resolver) |*resolver| blk: {
            if (module_tree) |tree| {
                break :blk Linter.initWithBorrowedTree(
                    arena,
                    module_source.?,
                    "",
                    tree,
                    resolver,
                    module_path,
                    &filter.config.*,
                );
            }
            break :blk Linter.initWithSemantics(
                arena,
                current,
                "",
                resolver,
                module_path,
                &filter.config.*,
            );
        } else .init(arena, current, "", &filter.config.*);
        defer linter.deinit();
        linter.lint();

        const groups = try collectGroups(arena, linter.diagnostics.items, filter);
        if (groups.len == 0) break;

        const next = try applyGroups(arena, current, groups) orelse break;
        if (mem.eql(u8, next, current)) break;

        // Render before the next pass. Inserted newlines have no indentation,
        // so measuring the raw intermediate text would under-count line
        // length and leave lines long in the file that is actually written.
        current = try formatSource(arena, next) orelse next;
        stats.fixes_applied += groupFixCount(groups);
        stats.passes += 1;
    }

    // Rendering is gated on having applied a fix so `--fix` never reformats a
    // file it did not otherwise touch; that would let its bundled formatter
    // version fight whatever `zig fmt` the project runs.
    if (stats.fixes_applied == 0) return null;
    if (mem.eql(u8, current, source)) return null;
    const owned = try allocator.dupeSentinel(u8, current, 0);
    return owned;
}

fn parseTree(allocator: Allocator, source: [:0]const u8) !?Ast {
    var tree = Ast.parse(allocator, source, .{}) catch return null;
    if (tree.errors.len > 0) {
        tree.deinit(allocator);
        return null;
    }
    return tree;
}

/// Formats with the std renderer, which is the same code `zig fmt` runs.
/// Returns null when the source already renders to itself.
fn formatSource(allocator: Allocator, source: [:0]const u8) !?[:0]u8 {
    var tree = try parseTree(allocator, source) orelse return null;
    defer tree.deinit(allocator);

    var aw: Io.Writer.Allocating = .init(allocator);
    defer aw.deinit();
    tree.render(allocator, &aw.writer, .{}) catch return null;
    if (mem.eql(u8, aw.written(), source)) return null;
    const owned = try aw.toOwnedSliceSentinel(0);
    return owned;
}

/// The fixes from one diagnostic, kept together so a rejected edit can be
/// dropped without dropping the rest of the file's fixes.
const Group = []const Linter.Fix;

/// Caps the greedy fallback. A file with hundreds of conflicting edits is not
/// worth one parse per edit; the pass is discarded instead.
const max_fallback_groups = 64;

/// Collects the fixes from every allowed diagnostic and drops the ones whose
/// byte ranges overlap an earlier edit. Two rules that want the same bytes is a
/// conflict; the first edit wins and the other diagnostic stays reported.
///
/// Edits stay grouped by diagnostic, because some fixes are only correct as a
/// set: renaming `print` to `writeAll` without dropping the args tuple would
/// leave a call that parses but is wrong.
fn collectGroups(
    allocator: Allocator,
    diagnostics: []const Linter.Diagnostic,
    filter: Filter,
) ![]Group {
    var tagged: std.ArrayList(TaggedFix) = .empty;
    defer tagged.deinit(allocator);

    for (diagnostics, 0..) |diagnostic, di| {
        if (diagnostic.fixes.len == 0) continue;
        if (!filter.allows(diagnostic.rule)) continue;
        for (diagnostic.fixes) |fix| {
            try tagged.append(allocator, .{ .diag = @intCast(di), .fix = fix });
        }
    }
    if (tagged.items.len == 0) return &.{};

    mem.sort(TaggedFix, tagged.items, {}, taggedLessThan);

    // Kept edits must stay ordered, so the overlap check runs over the sorted
    // list. Insertions are zero-width, so a run of them at one offset is fine.
    var kept: std.ArrayList(TaggedFix) = .empty;
    defer kept.deinit(allocator);
    var covered_to: u32 = 0;
    for (tagged.items) |entry| {
        if (kept.items.len > 0 and entry.fix.start < covered_to) continue;
        try kept.append(allocator, entry);
        covered_to = @max(covered_to, entry.fix.end);
    }

    // One group per diagnostic, ordered by its first surviving edit.
    const counts = try allocator.alloc(u32, diagnostics.len);
    defer allocator.free(counts);
    @memset(counts, 0);
    for (kept.items) |entry| counts[entry.diag] += 1;

    const write_at = try allocator.alloc(u32, diagnostics.len);
    defer allocator.free(write_at);
    @memset(write_at, 0);

    const built = try allocator.alloc(?[]Linter.Fix, diagnostics.len);
    defer allocator.free(built);
    @memset(built, null);

    var groups: std.ArrayList(Group) = .empty;
    errdefer groups.deinit(allocator);

    for (kept.items) |entry| {
        if (built[entry.diag] == null) {
            const slice = try allocator.alloc(Linter.Fix, counts[entry.diag]);
            built[entry.diag] = slice;
            try groups.append(allocator, slice);
        }
        built[entry.diag].?[write_at[entry.diag]] = entry.fix;
        write_at[entry.diag] += 1;
    }

    return groups.toOwnedSlice(allocator);
}

const TaggedFix = struct {
    diag: u32,
    fix: Linter.Fix,
};

fn taggedLessThan(_: void, lhs: TaggedFix, rhs: TaggedFix) bool {
    if (lhs.fix.start != rhs.fix.start) return lhs.fix.start < rhs.fix.start;
    return lhs.fix.end < rhs.fix.end;
}

fn groupFixCount(groups: []const Group) usize {
    var count: usize = 0;
    for (groups) |group| count += group.len;
    return count;
}

/// Applies every group, then falls back to applying them one at a time when
/// the combined result does not parse. Returns null when no combination of
/// edits parses, which leaves the caller's source untouched.
fn applyGroups(allocator: Allocator, source: [:0]const u8, groups: []const Group) !?[:0]u8 {
    var all: std.ArrayList(Linter.Fix) = .empty;
    defer all.deinit(allocator);
    for (groups) |group| try all.appendSlice(allocator, group);

    const combined = try applyFixes(allocator, source, all.items);
    if (try parses(allocator, combined)) return combined;
    allocator.free(combined);

    // One bad edit must not discard the rest. The fallback applies groups from
    // the end of the file backwards so earlier offsets stay valid, which is
    // only sound when the groups do not interleave. A group whose edits
    // straddle another group's edits is a rewrite in progress; skip it.
    if (groups.len <= 1 or groups.len > max_fallback_groups) return null;
    if (!groupsAreOrdered(groups)) return null;

    var current: [:0]const u8 = source;
    var applied = false;
    var i = groups.len;
    while (i > 0) {
        i -= 1;
        const candidate = try applyFixes(allocator, current, groups[i]);
        if (mem.eql(u8, candidate, current)) {
            allocator.free(candidate);
            continue;
        }
        if (!try parses(allocator, candidate)) {
            allocator.free(candidate);
            continue;
        }
        current = candidate;
        applied = true;
    }
    if (!applied) return null;
    return @constCast(current);
}

fn groupsAreOrdered(groups: []const Group) bool {
    var previous_end: u32 = 0;
    for (groups, 0..) |group, i| {
        if (group.len == 0) return false;
        if (i > 0 and group[0].start < previous_end) return false;
        previous_end = group[group.len - 1].end;
        // Fixes inside a group must be ascending too, or `applyFixes` skips one.
        for (group[1..], 0..) |fix, j| {
            if (fix.start < group[j].start) return false;
        }
    }
    return true;
}

fn parses(allocator: Allocator, source: [:0]const u8) !bool {
    var tree = try parseTree(allocator, source) orelse return false;
    tree.deinit(allocator);
    return true;
}

/// Splices non-overlapping, sorted fixes into `source`. Offsets past the end
/// of the source are clamped rather than trusted, so a stale fix cannot read
/// out of bounds.
fn applyFixes(allocator: Allocator, source: []const u8, fixes: []const Linter.Fix) ![:0]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.ensureTotalCapacity(allocator, source.len);

    var cursor: usize = 0;
    for (fixes) |fix| {
        const start = @min(@as(usize, fix.start), source.len);
        const end = @min(@as(usize, fix.end), source.len);
        if (start < cursor or end < start) continue;
        try out.appendSlice(allocator, source[cursor..start]);
        try out.appendSlice(allocator, fix.replacement);
        cursor = end;
    }
    try out.appendSlice(allocator, source[cursor..]);
    return out.toOwnedSliceSentinel(allocator, 0);
}

fn fixWith(config: Config, source: [:0]const u8) !?[:0]u8 {
    var stats: Stats = .{};
    const filter: Filter = .{ .config = &config };
    return fixSource(testing.allocator, source, filter, &stats);
}

test "fixSource: wraps a long call at its commas" {
    const config: Config = .{ .rules = .{ .Z024 = .{ .max_length = 40 } } };
    const source =
        \\const x = some_function(parameter_one, parameter_two, parameter_three);
        \\
    ;
    var stats: Stats = .{};
    const filter: Filter = .{ .config = &config };
    const fixed = (try fixSource(testing.allocator, source, filter, &stats)).?;
    defer testing.allocator.free(fixed);

    try testing.expectEqualStrings(
        \\const x = some_function(
        \\    parameter_one,
        \\    parameter_two,
        \\    parameter_three,
        \\);
        \\
    , fixed);
    try testing.expect(stats.fixes_applied > 0);
}

test "fixSource: leaves a short line alone" {
    const config: Config = .{ .rules = .{ .Z024 = .{ .max_length = 40 } } };
    try testing.expectEqual(null, try fixWith(config, "const x = 1;\n"));
}

test "fixSource: leaves a long line with no commas alone" {
    const config: Config = .{ .rules = .{ .Z024 = .{ .max_length = 20 } } };
    const source = "const a_name_that_is_long = undeclared_value;\n";
    try testing.expectEqual(null, try fixWith(config, source));
}

test "fixSource: does not wrap when only the comment is long" {
    const config: Config = .{ .rules = .{ .Z024 = .{ .max_length = 40 } } };
    const source = "const x = f(a, b); // a long trailing comment that overflows\n";
    try testing.expectEqual(null, try fixWith(config, source));
}

test "fixSource: does not touch multiline string content" {
    const config: Config = .{ .rules = .{ .Z024 = .{ .max_length = 20 } } };
    const source =
        \\const s =
        \\    \\one, two, three, four
        \\;
        \\
    ;
    try testing.expectEqual(null, try fixWith(config, source));
}

test "fixSource: does nothing for a source that does not parse" {
    const config: Config = .{ .rules = .{ .Z024 = .{ .max_length = 20 } } };
    const source = "const x = f(a, b, c\n";
    try testing.expectEqual(null, try fixWith(config, source));
}

test "fixSource: respects a disabled rule" {
    const config: Config = .{ .rules = .{ .Z024 = .{ .enabled = false, .max_length = 20 } } };
    const source = "const x = some_function(parameter_one, parameter_two);\n";
    try testing.expectEqual(null, try fixWith(config, source));
}

test "fixSource: respects a ziglint-ignore comment" {
    const config: Config = .{ .rules = .{ .Z024 = .{ .max_length = 40 } } };
    const source =
        \\// ziglint-ignore: Z024
        \\const x = some_function(parameter_one, parameter_two);
        \\
    ;
    try testing.expectEqual(null, try fixWith(config, source));
}

test "fixSource: leaves a line under another rule's ignore alone" {
    const config: Config = .{ .rules = .{ .Z024 = .{ .max_length = 40 } } };
    const source =
        \\// ziglint-ignore: Z026 -- best effort
        \\const x = some_function(parameter_one, parameter_two) catch {};
        \\
    ;
    try testing.expectEqual(null, try fixWith(config, source));
}

test "fixSource: leaves a line with a trailing ignore alone" {
    const config: Config = .{ .rules = .{ .Z024 = .{ .max_length = 40 } } };
    const source =
        \\const x = some_function(parameter_one, parameter_two) catch {}; // ziglint-ignore: Z026
        \\
    ;
    // The comment is long enough to overflow, but the code before it is too.
    try testing.expectEqual(null, try fixWith(config, source));
}

test "fixSource: leaves a CRLF file alone" {
    // The renderer would rewrite every line ending, which is a bigger change
    // than the wrap itself.
    const config: Config = .{ .rules = .{ .Z024 = .{ .max_length = 40 } } };
    const source = "const x = some_function(parameter_one, parameter_two);\r\n";
    try testing.expectEqual(null, try fixWith(config, source));
}

test "fixSource: is idempotent" {
    const config: Config = .{ .rules = .{ .Z024 = .{ .max_length = 40 } } };
    const source =
        \\const x = some_function(parameter_one, parameter_two, parameter_three);
        \\
    ;
    var stats: Stats = .{};
    const filter: Filter = .{ .config = &config };
    const once = (try fixSource(testing.allocator, source, filter, &stats)).?;
    defer testing.allocator.free(once);

    var second_stats: Stats = .{};
    const twice = try fixSource(testing.allocator, once, filter, &second_stats);
    defer if (twice) |t| testing.allocator.free(t);
    try testing.expectEqual(null, twice);
}

test "fixSource: output is zig fmt clean" {
    const config: Config = .{ .rules = .{ .Z024 = .{ .max_length = 40 } } };
    const source =
        \\const x = some_function(parameter_one, parameter_two, parameter_three);
        \\
    ;
    var stats: Stats = .{};
    const filter: Filter = .{ .config = &config };
    const fixed = (try fixSource(testing.allocator, source, filter, &stats)).?;
    defer testing.allocator.free(fixed);

    var tree = try parseTree(testing.allocator, fixed) orelse return error.TestUnexpectedResult;
    defer tree.deinit(testing.allocator);
    const rendered = try tree.renderAlloc(testing.allocator);
    defer testing.allocator.free(rendered);
    try testing.expectEqualStrings(fixed, rendered);
}

test "fixSource: keeps nesting readable when the group is already open" {
    const config: Config = .{ .rules = .{ .Z024 = .{ .max_length = 30 } } };
    const source =
        \\const x = f(
        \\    first_argument, second_argument,
        \\);
        \\
    ;
    var stats: Stats = .{};
    const filter: Filter = .{ .config = &config };
    const fixed = (try fixSource(testing.allocator, source, filter, &stats)).?;
    defer testing.allocator.free(fixed);

    try testing.expectEqualStrings(
        \\const x = f(
        \\    first_argument,
        \\    second_argument,
        \\);
        \\
    , fixed);
}

test "fixSource: breaks the right list when a sibling group follows" {
    // `callconv(.c)` opens at the same depth after the parameter list closes.
    // The parameter list must win, or the fix breaks the wrong brackets.
    const config: Config = .{ .rules = .{ .Z024 = .{ .max_length = 30 } } };
    const source =
        \\pub extern fn f(a: u32, b: bool) callconv(.c) void;
        \\
    ;
    var stats: Stats = .{};
    const filter: Filter = .{ .config = &config };
    const fixed = (try fixSource(testing.allocator, source, filter, &stats)).?;
    defer testing.allocator.free(fixed);

    try testing.expectEqualStrings(
        \\pub extern fn f(
        \\    a: u32,
        \\    b: bool,
        \\) callconv(.c) void;
        \\
    , fixed);
}

test "fixSource: explodes a nested literal over several passes" {
    const config: Config = .{ .rules = .{ .Z024 = .{ .max_length = 30 } } };
    const source =
        \\fn f() void {
        \\    try setup(&env, .{ .cursor = false, .sudo = true, .title = false }, true);
        \\}
        \\
    ;
    var stats: Stats = .{};
    const filter: Filter = .{ .config = &config };
    const fixed = (try fixSource(testing.allocator, source, filter, &stats)).?;
    defer testing.allocator.free(fixed);

    try testing.expectEqualStrings(
        \\fn f() void {
        \\    try setup(
        \\        &env,
        \\        .{
        \\            .cursor = false,
        \\            .sudo = true,
        \\            .title = false,
        \\        },
        \\        true,
        \\    );
        \\}
        \\
    , fixed);
    try testing.expectEqual(2, stats.passes);
}

test "fixSource: a trailing separator does not hide the list it closes" {
    // The comma after `}` is the shallowest comma on the line, but breaking
    // there would do nothing. The literal's own commas are the real target.
    const config: Config = .{ .rules = .{ .Z024 = .{ .max_length = 30 } } };
    const source =
        \\fn f() void {
        \\    g(
        \\        .{ .alpha = 1, .beta = 2, .gamma = 3 },
        \\    );
        \\}
        \\
    ;
    var stats: Stats = .{};
    const filter: Filter = .{ .config = &config };
    const fixed = (try fixSource(testing.allocator, source, filter, &stats)).?;
    defer testing.allocator.free(fixed);

    try testing.expectEqualStrings(
        \\fn f() void {
        \\    g(
        \\        .{
        \\            .alpha = 1,
        \\            .beta = 2,
        \\            .gamma = 3,
        \\        },
        \\    );
        \\}
        \\
    , fixed);
}

test "fixSource: a switch prong line is left alone" {
    // `3, 4 =>` is one prong. Breaking after `3,` makes two, which does not
    // parse, so the case list must never be a break candidate.
    const config: Config = .{ .rules = .{ .Z024 = .{ .max_length = 40 } } };
    const source =
        \\fn g(k: u32) void {
        \\    switch (k) {
        \\        3, 4 => try testing.expectEqual(oracle.remove(k), map.fetchRemove(gpa, k)),
        \\        else => {},
        \\    }
        \\}
        \\
    ;
    var stats: Stats = .{};
    const filter: Filter = .{ .config = &config };
    const fixed = (try fixSource(testing.allocator, source, filter, &stats)).?;
    defer testing.allocator.free(fixed);

    // The prong body still wraps; the case list stays on one line.
    try testing.expect(mem.find(u8, fixed, "3, 4 =>") != null);
    try testing.expect(mem.find(u8, fixed, "fetchRemove") != null);
    var tree = try parseTree(testing.allocator, fixed) orelse return error.TestUnexpectedResult;
    tree.deinit(testing.allocator);
}

test "applyGroups: drops only the edit that does not parse" {
    const source = "const a = 1;\nconst b = 2;\n";
    const good: Group = &.{.{ .start = 12, .end = 12, .replacement = "\n" }};
    const bad: Group = &.{.{ .start = 0, .end = 0, .replacement = "{" }};
    const groups = [_]Group{ bad, good };

    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const applied = (try applyGroups(arena_state.allocator(), source, &groups)).?;
    try testing.expectEqualStrings("const a = 1;\n\nconst b = 2;\n", applied);
}

test "fixSource: an ignored block is not rewritten" {
    const config: Config = .{ .rules = .{ .Z024 = .{ .max_length = 40 } } };
    const source =
        \\// ziglint-ignore-start: Z024
        \\const x = some_function(parameter_one, parameter_two);
        \\// ziglint-ignore-end: Z024
        \\
    ;
    try testing.expectEqual(null, try fixWith(config, source));
}

test "fixSource: fixes outside an ignored block still apply" {
    const config: Config = .{ .rules = .{ .Z024 = .{ .max_length = 40 } } };
    const source =
        \\// ziglint-ignore-start: Z024
        \\const kept = some_function(parameter_one, parameter_two);
        \\// ziglint-ignore-end: Z024
        \\const wrapped = other_function(parameter_one, parameter_two);
        \\
    ;
    var stats: Stats = .{};
    const filter: Filter = .{ .config = &config };
    const fixed = (try fixSource(testing.allocator, source, filter, &stats)).?;
    defer testing.allocator.free(fixed);

    try testing.expect(mem.find(
        u8,
        fixed,
        "const kept = some_function(parameter_one, parameter_two);",
    ) != null);
    try testing.expect(mem.find(u8, fixed, "other_function(\n") != null);
}

test "fixSource: deletes an unused import" {
    const config: Config = .{};
    const source =
        \\const std = @import("std");
        \\const unused = @import("unused.zig");
        \\
        \\pub fn main() void {
        \\    std.debug.print("hi", .{});
        \\}
        \\
    ;
    var stats: Stats = .{};
    const filter: Filter = .{ .config = &config };
    const fixed = (try fixSource(testing.allocator, source, filter, &stats)).?;
    defer testing.allocator.free(fixed);

    try testing.expectEqualStrings(
        \\const std = @import("std");
        \\
        \\pub fn main() void {
        \\    std.debug.print("hi", .{});
        \\}
        \\
    , fixed);
}

test "fixSource: deletes an unused duplicate import" {
    const config: Config = .{};
    const source =
        \\const std = @import("std");
        \\const std2 = @import("std");
        \\
        \\pub fn main() void {
        \\    std.debug.print("hi", .{});
        \\}
        \\
    ;
    var stats: Stats = .{};
    const filter: Filter = .{ .config = &config };
    const fixed = (try fixSource(testing.allocator, source, filter, &stats)).?;
    defer testing.allocator.free(fixed);

    try testing.expectEqualStrings(
        \\const std = @import("std");
        \\
        \\pub fn main() void {
        \\    std.debug.print("hi", .{});
        \\}
        \\
    , fixed);
}

test "fixSource: keeps a duplicate import whose name is used" {
    const config: Config = .{};
    const source =
        \\const std = @import("std");
        \\const std2 = @import("std");
        \\
        \\pub fn main() void {
        \\    std.debug.print("hi", .{});
        \\    std2.debug.print("hi", .{});
        \\}
        \\
    ;
    // Deleting `std2` would leave a dangling reference, so no edit is offered.
    try testing.expectEqual(null, try fixWith(config, source));
}

test "fixSource: leaves a shared-line import alone" {
    const config: Config = .{};
    const source = "const a = @import(\"a.zig\"); const b = @import(\"b.zig\");\n";
    try testing.expectEqual(null, try fixWith(config, source));
}

test "fixSource: print with a literal rewrites to writeAll" {
    const config: Config = .{};
    const source =
        \\const std = @import("std");
        \\
        \\fn render(writer: *std.Io.Writer) !void {
        \\    try writer.print("hello\n", .{});
        \\}
        \\
    ;
    var stats: Stats = .{};
    const filter: Filter = .{ .config = &config };
    const fixed = (try fixSource(testing.allocator, source, filter, &stats)).?;
    defer testing.allocator.free(fixed);

    try testing.expect(mem.find(u8, fixed, "writer.writeAll(\"hello\\n\");") != null);
    try testing.expect(mem.find(u8, fixed, ".{}") == null);
}

test "fixSource: a multi-line print collapses to one writeAll call" {
    const config: Config = .{};
    const source =
        \\const std = @import("std");
        \\
        \\fn render(writer: *std.Io.Writer) !void {
        \\    try writer.print(
        \\        "hello",
        \\        .{},
        \\    );
        \\}
        \\
    ;
    var stats: Stats = .{};
    const filter: Filter = .{ .config = &config };
    const fixed = (try fixSource(testing.allocator, source, filter, &stats)).?;
    defer testing.allocator.free(fixed);

    try testing.expect(mem.find(u8, fixed, "try writer.writeAll(\"hello\");") != null);
}

test "fixSource: print with placeholders is untouched" {
    const config: Config = .{};
    const source =
        \\const std = @import("std");
        \\
        \\fn render(writer: *std.Io.Writer) !void {
        \\    try writer.print("{s}", .{"x"});
        \\}
        \\
    ;
    try testing.expectEqual(null, try fixWith(config, source));
}

test "fixSource: catch returning the payload becomes try" {
    const config: Config = .{};
    const source =
        \\fn work() !u32 {
        \\    return 1;
        \\}
        \\fn run() !void {
        \\    const x = work() catch |err| return err;
        \\    _ = x;
        \\}
        \\
    ;
    var stats: Stats = .{};
    const filter: Filter = .{ .config = &config };
    const fixed = (try fixSource(testing.allocator, source, filter, &stats)).?;
    defer testing.allocator.free(fixed);

    try testing.expect(mem.find(u8, fixed, "const x = try work();") != null);
}

test "fixSource: catch switch returning each error becomes try" {
    const config: Config = .{};
    const source =
        \\fn work() !u32 {
        \\    return 1;
        \\}
        \\fn run() !void {
        \\    const x = work() catch |err| switch (err) {
        \\        error.Foo => return error.Foo,
        \\        error.Bar => return error.Bar,
        \\    };
        \\    _ = x;
        \\}
        \\
    ;
    var stats: Stats = .{};
    const filter: Filter = .{ .config = &config };
    const fixed = (try fixSource(testing.allocator, source, filter, &stats)).?;
    defer testing.allocator.free(fixed);

    try testing.expect(mem.find(u8, fixed, "const x = try work();") != null);
}

test "fixSource: catch return switch returning each error becomes try" {
    const config: Config = .{};
    const source =
        \\fn work() !u32 {
        \\    return 1;
        \\}
        \\fn run() !void {
        \\    const x = work() catch |err| return switch (err) {
        \\        error.Foo => error.Foo,
        \\        error.Bar => error.Bar,
        \\    };
        \\    _ = x;
        \\}
        \\
    ;
    var stats: Stats = .{};
    const filter: Filter = .{ .config = &config };
    const fixed = (try fixSource(testing.allocator, source, filter, &stats)).?;
    defer testing.allocator.free(fixed);

    try testing.expect(mem.find(u8, fixed, "const x = try work();") != null);
}

test "fixSource: catch in return position is left for the user" {
    // `return try work()` is exactly what Z017 asks to hoist, so the Z025 fix
    // would trade one diagnostic for another.
    const config: Config = .{};
    const source =
        \\fn work() !u32 {
        \\    return 1;
        \\}
        \\fn run() !u32 {
        \\    return work() catch |err| return err;
        \\}
        \\
    ;
    try testing.expectEqual(null, try fixWith(config, source));
}

test "fixSource: catch on a binary expression is left alone" {
    // `try foo() + bar()` means `(try foo()) + bar()`, which is not the same
    // program as `(foo() + bar()) catch ...`.
    const config: Config = .{};
    const source =
        \\fn foo() !u32 {
        \\    return 1;
        \\}
        \\fn bar() u32 {
        \\    return 2;
        \\}
        \\fn run() !u32 {
        \\    const x = foo() + bar() catch |err| return err;
        \\    return x;
        \\}
        \\
    ;
    try testing.expectEqual(null, try fixWith(config, source));
}

test "fixSource: drops a redundant @as in a declaration" {
    const config: Config = .{};
    const source =
        \\const global: u32 = @as(u32, 1);
        \\
    ;
    var stats: Stats = .{};
    const filter: Filter = .{ .config = &config };
    const fixed = (try fixSource(testing.allocator, source, filter, &stats)).?;
    defer testing.allocator.free(fixed);
    try testing.expectEqualStrings("const global: u32 = 1;\n", fixed);
}

test "fixSource: drops a redundant @as in a return" {
    const config: Config = .{};
    const source =
        \\fn ret() u32 {
        \\    return @as(u32, 42);
        \\}
        \\
    ;
    var stats: Stats = .{};
    const filter: Filter = .{ .config = &config };
    const fixed = (try fixSource(testing.allocator, source, filter, &stats)).?;
    defer testing.allocator.free(fixed);
    try testing.expect(mem.find(u8, fixed, "return 42;") != null);
}

test "fixSource: drops a redundant @as in a call argument" {
    const config: Config = .{};
    const source =
        \\fn take(x: u32) void {
        \\    _ = x;
        \\}
        \\fn run() void {
        \\    take(@as(u32, 7));
        \\}
        \\
    ;
    var stats: Stats = .{};
    const filter: Filter = .{ .config = &config };
    const fixed = (try fixSource(testing.allocator, source, filter, &stats)).?;
    defer testing.allocator.free(fixed);
    try testing.expect(mem.find(u8, fixed, "take(7);") != null);
}

test "fixSource: leaves a multi-line @as alone" {
    const config: Config = .{};
    const source =
        \\const global: u32 = @as(
        \\    u32,
        \\    1,
        \\);
        \\
    ;
    try testing.expectEqual(null, try fixWith(config, source));
}

test "fixSource: escaped braces are not rewritten to writeAll" {
    // print collapses `{{` to `{`; writeAll does not, so the output would change.
    const config: Config = .{};
    const source =
        \\const std = @import("std");
        \\
        \\fn render(writer: *std.Io.Writer) !void {
        \\    try writer.print("{{}}", .{});
        \\}
        \\
    ;
    try testing.expectEqual(null, try fixWith(config, source));
}

test "fixSource: Z038 adds the type annotation and the anonymous call" {
    const source =
        \\const Foo = struct {
        \\    pub fn init() !Foo {
        \\        return .{};
        \\    }
        \\};
        \\fn make() !void {
        \\    var foo = try Foo.init();
        \\    _ = &foo;
        \\}
        \\
    ;
    var tmp_dir = testing.tmpDir(.{});
    defer tmp_dir.cleanup();
    try tmp_dir.dir.writeFile(testing.io, .{ .sub_path = "test.zig", .data = source });
    const path = try tmp_dir.dir.realPathFileAlloc(testing.io, "test.zig", testing.allocator);
    defer testing.allocator.free(path);

    var graph: ModuleGraph = try .init(testing.allocator, testing.io, path, null);
    defer graph.deinit();

    const config: Config = .{};
    const filter: Filter = .{
        .config = &config,
        .semantics = .{ .graph = &graph, .module_path = path },
    };
    var stats: Stats = .{};
    const fixed = (try fixSource(testing.allocator, source, filter, &stats)).?;
    defer testing.allocator.free(fixed);

    try testing.expectEqualStrings(
        \\const Foo = struct {
        \\    pub fn init() !Foo {
        \\        return .{};
        \\    }
        \\};
        \\fn make() !void {
        \\    var foo: Foo = try .init();
        \\    _ = &foo;
        \\}
        \\
    , fixed);
}

test "fixSource: Z038 fixes a generic constructor" {
    const source =
        \\fn Box(comptime T: type) type {
        \\    return struct {
        \\        const Self = @This();
        \\        value: T,
        \\        pub fn init(value: T) !Self {
        \\            return .{ .value = value };
        \\        }
        \\    };
        \\}
        \\fn make() !void {
        \\    var box = try Box(u16).init(1);
        \\    _ = &box;
        \\}
        \\
    ;
    var tmp_dir = testing.tmpDir(.{});
    defer tmp_dir.cleanup();
    try tmp_dir.dir.writeFile(testing.io, .{ .sub_path = "test.zig", .data = source });
    const path = try tmp_dir.dir.realPathFileAlloc(testing.io, "test.zig", testing.allocator);
    defer testing.allocator.free(path);

    var graph: ModuleGraph = try .init(testing.allocator, testing.io, path, null);
    defer graph.deinit();

    const config: Config = .{};
    const filter: Filter = .{
        .config = &config,
        .semantics = .{ .graph = &graph, .module_path = path },
    };
    var stats: Stats = .{};
    const fixed = (try fixSource(testing.allocator, source, filter, &stats)).?;
    defer testing.allocator.free(fixed);

    try testing.expectEqualStrings(
        \\fn Box(comptime T: type) type {
        \\    return struct {
        \\        const Self = @This();
        \\        value: T,
        \\        pub fn init(value: T) !Self {
        \\            return .{ .value = value };
        \\        }
        \\    };
        \\}
        \\fn make() !void {
        \\    var box: Box(u16) = try .init(1);
        \\    _ = &box;
        \\}
        \\
    , fixed);
}

test "fixSource: Z038 fixes assignment, return, and struct field calls" {
    const source =
        \\const Foo = struct {
        \\    x: u32,
        \\    pub fn init(x: u32) !Foo {
        \\        return .{ .x = x };
        \\    }
        \\};
        \\const Holder = struct {
        \\    foo: Foo = undefined,
        \\    pub fn set(self: *Holder) !void {
        \\        self.foo = try Foo.init(1);
        \\    }
        \\};
        \\fn ret() !Foo {
        \\    return try Foo.init(2);
        \\}
        \\const Conf = struct {
        \\    foo: Foo,
        \\    pub fn make() !Conf {
        \\        return .{ .foo = try Foo.init(3) };
        \\    }
        \\};
        \\
    ;
    var tmp_dir = testing.tmpDir(.{});
    defer tmp_dir.cleanup();
    try tmp_dir.dir.writeFile(testing.io, .{ .sub_path = "test.zig", .data = source });
    const path = try tmp_dir.dir.realPathFileAlloc(testing.io, "test.zig", testing.allocator);
    defer testing.allocator.free(path);

    var graph: ModuleGraph = try .init(testing.allocator, testing.io, path, null);
    defer graph.deinit();

    const config: Config = .{};
    const filter: Filter = .{
        .config = &config,
        .semantics = .{ .graph = &graph, .module_path = path },
    };
    var stats: Stats = .{};
    const fixed = (try fixSource(testing.allocator, source, filter, &stats)).?;
    defer testing.allocator.free(fixed);

    try testing.expectEqualStrings(
        \\const Foo = struct {
        \\    x: u32,
        \\    pub fn init(x: u32) !Foo {
        \\        return .{ .x = x };
        \\    }
        \\};
        \\const Holder = struct {
        \\    foo: Foo = undefined,
        \\    pub fn set(self: *Holder) !void {
        \\        self.foo = try .init(1);
        \\    }
        \\};
        \\fn ret() !Foo {
        \\    return try .init(2);
        \\}
        \\const Conf = struct {
        \\    foo: Foo,
        \\    pub fn make() !Conf {
        \\        return .{ .foo = try .init(3) };
        \\    }
        \\};
        \\
    , fixed);
}

test "fixSource: branch returns in a switch become one return" {
    const config: Config = .{};
    const source =
        \\fn pick(x: u32) u32 {
        \\    switch (x) {
        \\        0 => return 10,
        \\        else => return 20,
        \\    }
        \\}
        \\
    ;
    const fixed = (try fixWith(config, source)).?;
    defer testing.allocator.free(fixed);

    try testing.expectEqualStrings(
        \\fn pick(x: u32) u32 {
        \\    return switch (x) {
        \\        0 => 10,
        \\        else => 20,
        \\    };
        \\}
        \\
    , fixed);
}

test "fixSource: branch returns in an if-else become one return" {
    const config: Config = .{};
    const source =
        \\fn pick(flag: bool) u32 {
        \\    if (flag) {
        \\        return 1;
        \\    } else {
        \\        return 2;
        \\    }
        \\}
        \\
    ;
    const fixed = (try fixWith(config, source)).?;
    defer testing.allocator.free(fixed);

    try testing.expectEqualStrings(
        \\fn pick(flag: bool) u32 {
        \\    return if (flag) 1 else 2;
        \\}
        \\
    , fixed);
}

test "fixSource: branch returns with a comment keep the report and skip the edit" {
    const config: Config = .{};
    const source =
        \\fn pick(x: u32) u32 {
        \\    switch (x) {
        \\        0 => {
        \\            // keep me
        \\            return 10;
        \\        },
        \\        else => return 20,
        \\    }
        \\}
        \\
    ;
    try testing.expectEqual(null, try fixWith(config, source));
}

test "fixSource: catch block returning the payload becomes try" {
    const config: Config = .{};
    const source =
        \\fn work() !u32 {
        \\    return 1;
        \\}
        \\fn run() !void {
        \\    const x = work() catch |err| {
        \\        return err;
        \\    };
        \\    _ = x;
        \\}
        \\
    ;
    const fixed = (try fixWith(config, source)).?;
    defer testing.allocator.free(fixed);

    try testing.expect(mem.find(u8, fixed, "const x = try work();") != null);
}

test "fixSource: enum tag nested casts become the inner expression" {
    const config: Config = .{};
    const source =
        \\const c = struct {
        \\    const T_Foo: c_int = 1;
        \\};
        \\pub const Tag = enum(u32) {
        \\    foo = @as(u32, @intCast(c.T_Foo)),
        \\    _,
        \\};
        \\
    ;
    var stats: Stats = .{};
    const filter: Filter = .{ .config = &config };
    const fixed = (try fixSource(testing.allocator, source, filter, &stats)).?;
    defer testing.allocator.free(fixed);
    try testing.expect(mem.find(u8, fixed, "foo = c.T_Foo,") != null);
}

test "fixSource: enum tag bare @intCast becomes the inner expression" {
    const config: Config = .{};
    const source =
        \\const c = struct {
        \\    const T_Foo: c_int = 1;
        \\};
        \\pub const Tag = enum(u32) {
        \\    foo = @intCast(c.T_Foo),
        \\    _,
        \\};
        \\
    ;
    var stats: Stats = .{};
    const filter: Filter = .{ .config = &config };
    const fixed = (try fixSource(testing.allocator, source, filter, &stats)).?;
    defer testing.allocator.free(fixed);
    try testing.expect(mem.find(u8, fixed, "foo = c.T_Foo,") != null);
}

test "fixSource: redundant comptime keyword is removed" {
    const config: Config = .{};
    const source =
        \\fn count(comptime s: []const u8) usize {
        \\    return comptime s.len;
        \\}
        \\
    ;
    var stats: Stats = .{};
    const filter: Filter = .{ .config = &config };
    const fixed = (try fixSource(testing.allocator, source, filter, &stats)).?;
    defer testing.allocator.free(fixed);
    try testing.expect(mem.find(u8, fixed, "return s.len;") != null);
}
