//! Import block ordering for Z039.
//!
//! The rule is pure AST and source work: collect every top-level `const` whose
//! initializer is rooted at an `@import`, decide the one order, and build the
//! replacement block. The linter reports the diagnostic; the fixer applies the
//! edits. The check and the fix share this file so they cannot drift.
//!
//! The order is the decision sheet in `docs/slop/import-order-decisions.md`:
//! three sections (compiler, modules, files) in a private block and again in a
//! public re-export block, a blank line between sections and between blocks,
//! direct and member imports as parents with their aliases attached, and a
//! case-insensitive natural key on the resolved import path. Z039 never adds or
//! removes an import; Z007 and Z013 own duplicates and unused bindings.
//!
//! A top-level declaration that appears before the import block is normal
//! code, not an import. It stays below the block after the block moves above
//! it, and import aliases move with the block. A `const Name = @This();`
//! alias is the same normal declaration.

const std = @import("std");
const Allocator = std.mem.Allocator;
const testing = std.testing;
const Ast = std.zig.Ast;

pub const Section = enum(u8) { compiler = 0, module = 1, file = 2 };
pub const Deletion = struct { start: u32, end: u32 };

pub const Plan = struct {
    /// Where the diagnostic points: the first import in source order.
    location: Ast.Location,
    block_start: u32,
    block_end: u32,
    /// Replacement text for `block_start..block_end`.
    block_text: []const u8,
    /// Top-level imports that sit below a non-import declaration.
    deletions: []const Deletion,
    /// False when a declaration shares a line with other code: report, do not
    /// move it.
    fixable: bool,
};

const Candidate = struct {
    node: Ast.Node.Index,
    order: usize,
    name_token: Ast.TokenIndex,
    binding: []const u8,
    init: Ast.Node.Index,
    resolved: bool = false,
};

const RootInfo = struct {
    /// The base `@import` string, for the section.
    path: []const u8,
    /// The fully resolved dotted path, for sorting aliases.
    full_path: []const u8,
    /// The direct or member import this binding resolves through.
    root: Ast.Node.Index,
};

const Resolved = struct {
    path: []const u8,
    full_path: []const u8,
    /// True when the initializer is rooted at another binding, not a literal
    /// `@import`. Aliases attach to the parent group; parents do not.
    is_alias: bool,
    root: Ast.Node.Index,
};

const ResolvedCandidate = struct {
    candidate: Candidate,
    resolved: Resolved,
};

const Entry = struct {
    node: Ast.Node.Index,
    order: usize,
    name_token: Ast.TokenIndex,
    binding: []const u8,
    path: []const u8,
    full_path: []const u8,
    is_alias: bool,
    is_public: bool,
    root: Ast.Node.Index,
    section: Section,
    source_start: usize,
    source_end: usize,
    line_start: usize,
    line_end: usize,
    unsafe: bool,
    plain_blank_before: bool,
};

/// Returns null when the file has no imports, is already correct, or has a
/// construct the fix must not cross (a freestanding comment, a `zig fmt: off`
/// region, a leading comment that is not a header).
pub fn analyze(arena: Allocator, tree: *const Ast, source: [:0]const u8) !?Plan {
    if (tree.errors.len != 0) return null;

    var candidates: std.ArrayList(Candidate) = .empty;
    for (tree.rootDecls(), 0..) |node, order| {
        if (tree.nodeTag(node) != .simple_var_decl) continue;
        const var_decl = tree.fullVarDecl(node) orelse continue;
        if (!std.mem.eql(u8, tree.tokenSlice(var_decl.ast.mut_token), "const")) continue;
        const init = var_decl.ast.init_node.unwrap() orelse continue;
        const name_token = var_decl.ast.mut_token + 1;
        try candidates.append(arena, .{
            .node = node,
            .order = order,
            .name_token = name_token,
            .binding = tree.tokenSlice(name_token),
            .init = init,
        });
    }
    if (candidates.items.len == 0) return null;

    var roots: std.StringHashMapUnmanaged(RootInfo) = .empty;
    var resolved_candidates: std.ArrayList(ResolvedCandidate) = .empty;

    // Direct and member imports resolve on the first pass. Aliases resolve in
    // later passes, which lets `const Allocator = mem.Allocator;` follow
    // `const mem = std.mem;` without depending on source order.
    var changed = true;
    while (changed) {
        changed = false;
        for (candidates.items) |*candidate| {
            if (candidate.resolved) continue;
            const resolved = (try resolveExpr(
                arena,
                tree,
                candidate.init,
                &roots,
                candidate.node,
                candidate.binding,
            )) orelse continue;
            try resolved_candidates.append(
                arena,
                .{ .candidate = candidate.*, .resolved = resolved },
            );
            try roots.put(arena, candidate.binding, .{
                .path = resolved.path,
                .full_path = resolved.full_path,
                .root = resolved.root,
            });
            candidate.resolved = true;
            changed = true;
        }
    }
    if (resolved_candidates.items.len == 0) return null;

    // The top region is the run of imports and aliases before the first root
    // declaration that is neither. Aliases below that boundary stay where they
    // are; a direct import below it is out of place and gets hoisted.
    var resolved_set: std.AutoHashMapUnmanaged(Ast.Node.Index, void) = .empty;
    for (resolved_candidates.items) |resolved| {
        try resolved_set.put(arena, resolved.candidate.node, {});
    }
    var first_import_order: ?usize = null;
    for (resolved_candidates.items) |resolved| {
        const order = resolved.candidate.order;
        if (first_import_order == null or order < first_import_order.?) first_import_order = order;
    }

    var first_non_entry: ?struct { node: Ast.Node.Index, order: usize } = null;
    var first_code_boundary: ?struct { node: Ast.Node.Index, order: usize } = null;
    for (tree.rootDecls(), 0..) |node, order| {
        if (resolved_set.contains(node)) continue;
        if (first_non_entry == null) first_non_entry = .{ .node = node, .order = order };
        // A declaration before the import block is normal code, not an
        // import. It stays below the block after the block moves above it.
        // Do not let it filter import aliases out: direct imports would move
        // above it while aliases stayed below.
        if (first_import_order) |import_order| {
            if (order < import_order) continue;
        }
        // A file-as-struct `const Name = @This();` is the same normal
        // declaration even when it appears after imports.
        if (isThisAlias(tree, node)) continue;
        first_code_boundary = .{ .node = node, .order = order };
        break;
    }

    var entries: std.ArrayList(Entry) = .empty;
    for (resolved_candidates.items) |resolved| {
        if (resolved.resolved.is_alias) {
            if (first_code_boundary) |boundary| {
                if (resolved.candidate.order > boundary.order) continue;
            }
        }
        try entries.append(arena, makeEntry(tree, source, &resolved.candidate, resolved.resolved));
    }
    if (entries.items.len == 0) return null;

    if (try overlapsFmtOff(arena, source, entries.items)) return null;

    var entry_set: std.AutoHashMapUnmanaged(Ast.Node.Index, void) = .empty;
    for (entries.items) |entry| try entry_set.put(arena, entry.node, {});

    var source_order = try arena.dupe(Entry, entries.items);
    std.mem.sort(Entry, source_order, {}, orderLessThan);

    // A plain comment with a blank line before it that heads a run of imports
    // is a group label. Keep that group and the declarations after it opaque:
    // sort the imports before it and leave the group intact.
    var group_boundary: ?Entry = null;
    for (source_order) |entry| {
        if (!entry.plain_blank_before) continue;
        const next_order = entry.order + 1;
        const root_decls = tree.rootDecls();
        if (next_order >= root_decls.len) continue;
        if (!entry_set.contains(root_decls[next_order])) continue;
        for (source_order) |other| {
            if (other.order != next_order) continue;
            if (other.source_start == entry.line_end) group_boundary = entry;
            break;
        }
        if (group_boundary != null) break;
    }
    if (group_boundary) |boundary| {
        var filtered: std.ArrayList(Entry) = .empty;
        for (entries.items) |entry| {
            if (entry.order < boundary.order) try filtered.append(arena, entry);
        }
        entries = filtered;
        if (entries.items.len == 0) return null;
        first_non_entry = .{ .node = boundary.node, .order = boundary.order };
        entry_set = .empty;
        for (entries.items) |entry| try entry_set.put(arena, entry.node, {});
        source_order = try arena.dupe(Entry, entries.items);
        std.mem.sort(Entry, source_order, {}, orderLessThan);
    }

    const in_place_count = if (first_non_entry) |boundary| blk: {
        var count: usize = 0;
        for (source_order) |entry| {
            if (entry.order < boundary.order) count += 1;
        }
        break :blk count;
    } else entries.items.len;

    // Private imports first, then import-derived public re-exports, with the
    // same parent grouping inside each block.
    const private_ordered = try buildOrdered(arena, entries.items, false);
    const public_ordered = try buildOrdered(arena, entries.items, true);
    var ordered: std.ArrayList(Entry) = .empty;
    try ordered.appendSlice(arena, private_ordered);
    try ordered.appendSlice(arena, public_ordered);
    if (ordered.items.len != entries.items.len) return null;

    var issue = in_place_count != entries.items.len;
    var fixable = true;
    for (entries.items) |entry| {
        if (entry.unsafe) fixable = false;
    }

    if (!issue) {
        for (source_order[0..in_place_count], ordered.items) |actual, expected| {
            if (actual.node != expected.node) {
                issue = true;
                break;
            }
        }
    }

    // A declaration that shares a line with other code cannot be moved. If
    // the order is already right there is nothing to say; if it is wrong,
    // report it and leave the fix to the author.
    if (!fixable) {
        if (!issue) return null;
        return .{
            .location = tree.tokenLocation(0, source_order[0].name_token),
            .block_start = 0,
            .block_end = 0,
            .block_text = "",
            .deletions = &.{},
            .fixable = false,
        };
    }

    const header_end = headerEnd(tree, source);

    // Freestanding comments are barriers. Check every gap the replacement
    // would rewrite before deciding anything; a comment we cannot classify is
    // not ours to move.
    if (in_place_count > 0) {
        const first_gap_start: usize = if (header_end) |end| end else 0;
        if (gapNewlines(source, first_gap_start, source_order[0].source_start) == null) return null;
        var gap_index: usize = 1;
        while (gap_index < in_place_count) : (gap_index += 1) {
            if (gapNewlines(
                source,
                source_order[gap_index - 1].source_end,
                source_order[gap_index].source_start,
            ) == null) return null;
        }
        if (first_non_entry) |boundary| {
            const stop = attachedStart(tree, source, boundary.node);
            if (gapNewlines(
                source,
                source_order[in_place_count - 1].source_end,
                stop,
            ) == null) return null;
        }
    }

    if (!issue) {
        // Header to first import: exactly one blank line.
        if (header_end) |end| {
            const gap = gapNewlines(source, end, source_order[0].source_start) orelse return null;
            if (gap != 2) issue = true;
        } else {
            const gap = gapNewlines(source, 0, source_order[0].source_start) orelse return null;
            if (gap != 0) issue = true;
        }

        // Between imports: one newline in a section, two between sections. A
        // freestanding comment is a barrier; do not guess across it.
        var i: usize = 1;
        while (i < in_place_count) : (i += 1) {
            const previous = source_order[i - 1];
            const next = source_order[i];
            const gap = gapNewlines(
                source,
                previous.source_end,
                next.source_start,
            ) orelse return null;
            const want: usize = if (blankBetween(previous, next)) 2 else 1;
            if (gap != want) {
                issue = true;
                break;
            }
        }

        // After the block: one blank line before the next declaration.
        // Comments after the blank line are not ours. At EOF, `zig fmt` owns
        // the trailing newlines, so there is nothing to check.
        if (!issue) {
            if (first_non_entry) |boundary| {
                const last = source_order[in_place_count - 1];
                const stop = attachedStart(tree, source, boundary.node);
                const gap = gapNewlines(source, last.source_end, stop) orelse return null;
                if (gap != 2) issue = true;
            }
        }
    }

    if (!issue) return null;

    // Build the replacement block from the source slices, not from re-rendered
    // text, so comments and multiline declarations survive.
    var block: std.ArrayList(u8) = .empty;
    if (header_end != null) try block.appendSlice(arena, "\n\n");
    for (ordered.items, 0..) |entry, i| {
        if (i != 0) {
            if (blankBetween(ordered.items[i - 1], entry)) {
                try block.appendSlice(arena, "\n\n");
            } else {
                try block.append(arena, '\n');
            }
        }
        try block.appendSlice(arena, source[entry.source_start..entry.source_end]);
    }
    if (first_non_entry != null) {
        try block.appendSlice(arena, "\n\n");
    } else {
        try block.append(arena, '\n');
    }

    const block_start: usize = if (header_end) |end| end else 0;
    const block_end: usize = if (first_non_entry) |boundary| attachedStart(
        tree,
        source,
        boundary.node,
    ) else source.len;

    var deletions: std.ArrayList(Deletion) = .empty;
    if (first_non_entry) |boundary| {
        for (source_order) |entry| {
            if (entry.order <= boundary.order) continue;
            const start = deletionStart(source, entry.line_start, block_end);
            try deletions.append(
                arena,
                .{ .start = @intCast(start), .end = @intCast(entry.line_end) },
            );
        }
    }

    return .{
        .location = tree.tokenLocation(0, source_order[0].name_token),
        .block_start = @intCast(block_start),
        .block_end = @intCast(block_end),
        .block_text = block.items,
        .deletions = deletions.items,
        .fixable = fixable,
    };
}

/// True for a top-level `const Name = @This();` alias. It is a normal
/// declaration and stays below imports, but it must not split the import
/// aliases from their parents.
fn isThisAlias(tree: *const Ast, node: Ast.Node.Index) bool {
    if (tree.nodeTag(node) != .simple_var_decl) return false;
    const var_decl = tree.fullVarDecl(node) orelse return false;
    if (!std.mem.eql(u8, tree.tokenSlice(var_decl.ast.mut_token), "const")) return false;
    const init = var_decl.ast.init_node.unwrap() orelse return false;
    const tag = tree.nodeTag(init);
    if (tag != .builtin_call_two and tag != .builtin_call_two_comma) return false;
    return std.mem.eql(u8, tree.tokenSlice(tree.nodeMainToken(init)), "@This");
}

fn resolveExpr(
    arena: Allocator,
    tree: *const Ast,
    node: Ast.Node.Index,
    roots: *const std.StringHashMapUnmanaged(RootInfo),
    self_node: Ast.Node.Index,
    fallback_member: ?[]const u8,
) !?Resolved {
    switch (tree.nodeTag(node)) {
        .builtin_call_two, .builtin_call_two_comma => {
            const path = importPath(tree, node) orelse return null;
            return .{ .path = path, .full_path = path, .is_alias = false, .root = self_node };
        },
        .field_access => {
            const data = tree.nodeData(node).node_and_token;
            const field = tree.tokenSlice(data[1]);
            const base = (try resolveExpr(
                arena,
                tree,
                data[0],
                roots,
                self_node,
                null,
            )) orelse return null;
            const full = try std.mem.concat(arena, u8, &.{ base.full_path, ".", field });
            return .{
                .path = base.path,
                .full_path = full,
                .is_alias = base.is_alias,
                .root = if (base.is_alias) base.root else self_node,
            };
        },
        .identifier => {
            const name = tree.tokenSlice(tree.nodeMainToken(node));
            const root = roots.get(name) orelse return null;
            if (fallback_member) |member| {
                const full = try std.mem.concat(arena, u8, &.{ root.full_path, ".", member });
                return .{
                    .path = root.path,
                    .full_path = full,
                    .is_alias = true,
                    .root = root.root,
                };
            }
            return .{
                .path = root.path,
                .full_path = root.full_path,
                .is_alias = true,
                .root = root.root,
            };
        },
        // A call result is a value, not an import. `const log =
        // @import("log.zig").scoped(.x);` stays where it is; Z028 owns it.
        else => return null,
    }
}

fn importPath(tree: *const Ast, node: Ast.Node.Index) ?[]const u8 {
    const tag = tree.nodeTag(node);
    if (tag != .builtin_call_two and tag != .builtin_call_two_comma) return null;
    const main_token = tree.nodeMainToken(node);
    if (!std.mem.eql(u8, tree.tokenSlice(main_token), "@import")) return null;

    var buf: [2]Ast.Node.Index = undefined;
    const params = tree.builtinCallParams(&buf, node) orelse return null;
    if (params.len != 1) return null;
    const param = params[0];
    if (tree.nodeTag(param) != .string_literal) return null;

    const literal = tree.tokenSlice(tree.nodeMainToken(param));
    if (literal.len < 2 or literal[0] != '"' or literal[literal.len - 1] != '"') return null;
    return literal[1 .. literal.len - 1];
}

fn makeEntry(
    tree: *const Ast,
    source: [:0]const u8,
    candidate: *const Candidate,
    resolved: Resolved,
) Entry {
    const first = tree.firstToken(candidate.node);
    const is_public = tree.tokenTag(first) == .keyword_pub;
    var doc_start: usize = tree.tokenStart(first);
    var token = first;
    while (token > 0 and tree.tokenTag(token - 1) == .doc_comment) {
        token -= 1;
        doc_start = tree.tokenStart(token);
    }
    const plain_start = plainCommentStart(source, doc_start);
    const plain_blank_before = plain_start < doc_start and previousLineBlank(source, plain_start);
    const start = lineStartOf(source, plain_start);
    const line_start = start;

    const last = tree.lastToken(candidate.node);
    var end_token = last;
    if (end_token + 1 < tree.tokens.len and tree.tokenTag(end_token + 1) == .semicolon) {
        end_token += 1;
    }
    const decl_end = tree.tokenStart(end_token) + tree.tokenSlice(end_token).len;

    var source_end: usize = decl_end;
    var unsafe = false;

    // Code before the declaration (or its comments) on the first line.
    var before = line_start;
    while (before < plain_start) : (before += 1) {
        if (source[before] != ' ' and source[before] != '\t') {
            unsafe = true;
            break;
        }
    }

    // A trailing `//` comment belongs to the line. Anything else after the
    // semicolon means the declaration shares a line with other code.
    var after = decl_end;
    while (after < source.len and isBlankOrCr(source[after])) after += 1;
    if (std.mem.startsWith(u8, source[after..], "//")) {
        while (after < source.len and source[after] != '\n') after += 1;
        source_end = after;
    } else if (after < source.len and source[after] != '\n') {
        unsafe = true;
    }

    var line_end = source_end;
    while (line_end < source.len and source[line_end] != '\n') line_end += 1;
    if (line_end < source.len) line_end += 1;

    return .{
        .node = candidate.node,
        .order = candidate.order,
        .name_token = candidate.name_token,
        .binding = candidate.binding,
        .path = resolved.path,
        .full_path = resolved.full_path,
        .is_alias = resolved.is_alias,
        .is_public = is_public,
        .root = resolved.root,
        .section = sectionFor(resolved.path),
        .source_start = start,
        .source_end = source_end,
        .line_start = line_start,
        .line_end = line_end,
        .unsafe = unsafe,
        .plain_blank_before = plain_blank_before,
    };
}

fn sectionFor(path: []const u8) Section {
    if (std.mem.eql(u8, path, "std") or
        std.mem.eql(u8, path, "builtin") or
        std.mem.eql(u8, path, "build_options") or
        std.mem.eql(u8, path, "root")) return .compiler;
    if (std.mem.endsWith(u8, path, ".zig")) return .file;
    return .module;
}

fn compilerRank(path: []const u8) u8 {
    if (std.mem.eql(u8, path, "std")) return 0;
    if (std.mem.eql(u8, path, "builtin")) return 1;
    if (std.mem.eql(u8, path, "build_options")) return 2;
    if (std.mem.eql(u8, path, "root")) return 3;
    return 4;
}

const Group = struct {
    head: Entry,
    aliases: []const Entry,
};

fn buildOrdered(arena: Allocator, entries: []const Entry, public: bool) ![]Entry {
    var groups: std.ArrayList(Group) = .empty;
    var parent_nodes: std.AutoHashMapUnmanaged(Ast.Node.Index, void) = .empty;

    for (entries) |entry| {
        if (entry.is_public != public or entry.is_alias) continue;
        try parent_nodes.put(arena, entry.node, {});
        try groups.append(arena, .{ .head = entry, .aliases = &.{} });
    }

    for (groups.items) |*group| {
        var aliases: std.ArrayList(Entry) = .empty;
        for (entries) |entry| {
            if (entry.is_public != public or !entry.is_alias) continue;
            if (entry.root != group.head.node) continue;
            try aliases.append(arena, entry);
        }
        std.mem.sort(Entry, aliases.items, {}, aliasLessThan);
        group.aliases = aliases.items;
    }

    // An alias whose parent has the other visibility has no group here. It is
    // its own group, so it still sorts and stays in its visibility block.
    for (entries) |entry| {
        if (entry.is_public != public or !entry.is_alias) continue;
        if (parent_nodes.contains(entry.root)) continue;
        try groups.append(arena, .{ .head = entry, .aliases = &.{} });
    }

    std.mem.sort(Group, groups.items, {}, groupLessThan);

    var ordered: std.ArrayList(Entry) = .empty;
    for (groups.items) |group| {
        try ordered.append(arena, group.head);
        try ordered.appendSlice(arena, group.aliases);
    }
    return ordered.toOwnedSlice(arena);
}

fn groupLessThan(_: void, lhs: Group, rhs: Group) bool {
    return headLessThan(lhs.head, rhs.head);
}

fn headLessThan(lhs: Entry, rhs: Entry) bool {
    if (lhs.section != rhs.section) return @backingInt(lhs.section) < @backingInt(rhs.section);
    if (lhs.section == .compiler) {
        const l = compilerRank(lhs.path);
        const r = compilerRank(rhs.path);
        if (l != r) return l < r;
    }
    if (!std.mem.eql(u8, lhs.path, rhs.path)) return keyLess(lhs.path, rhs.path);
    if (!std.mem.eql(u8, lhs.full_path, rhs.full_path)) return keyLess(
        lhs.full_path,
        rhs.full_path,
    );
    if (!std.mem.eql(u8, lhs.binding, rhs.binding)) return keyLess(lhs.binding, rhs.binding);
    return lhs.order < rhs.order;
}

fn blankBetween(previous: Entry, next: Entry) bool {
    if (previous.is_public != next.is_public) return true;
    return previous.section != next.section;
}

fn aliasLessThan(_: void, lhs: Entry, rhs: Entry) bool {
    if (!std.mem.eql(u8, lhs.full_path, rhs.full_path)) return keyLess(
        lhs.full_path,
        rhs.full_path,
    );
    if (!std.mem.eql(u8, lhs.binding, rhs.binding)) return keyLess(lhs.binding, rhs.binding);
    return lhs.order < rhs.order;
}

fn orderLessThan(_: void, lhs: Entry, rhs: Entry) bool {
    return lhs.order < rhs.order;
}

/// Case-insensitive natural order, case-sensitive bytes as the tiebreak.
fn keyLess(a: []const u8, b: []const u8) bool {
    if (std.mem.eql(u8, a, b)) return false;
    var i: usize = 0;
    var j: usize = 0;
    while (i < a.len and j < b.len) {
        if (std.ascii.isDigit(a[i]) and std.ascii.isDigit(b[j])) {
            var ai = i;
            while (ai < a.len and std.ascii.isDigit(a[ai])) ai += 1;
            var bj = j;
            while (bj < b.len and std.ascii.isDigit(b[bj])) bj += 1;

            var as = i;
            while (as < ai and a[as] == '0') as += 1;
            var bs = j;
            while (bs < bj and b[bs] == '0') bs += 1;

            const alen = ai - as;
            const blen = bj - bs;
            if (alen != blen) return alen < blen;
            const digits = std.mem.order(u8, a[as..ai], b[bs..bj]);
            if (digits != .eq) return digits == .lt;
            i = ai;
            j = bj;
            continue;
        }
        const la = std.ascii.toLower(a[i]);
        const lb = std.ascii.toLower(b[j]);
        if (la != lb) return la < lb;
        i += 1;
        j += 1;
    }
    if (i != a.len or j != b.len) return i == a.len;
    return std.mem.order(u8, a, b) == .lt;
}

/// Start of the declaration including attached `///`, `//!`-less `//`, and
/// plain comment lines. `//!` is the file header, never attached.
fn attachedStart(tree: *const Ast, source: []const u8, node: Ast.Node.Index) u32 {
    const first = tree.firstToken(node);
    var start: usize = tree.tokenStart(first);
    var token = first;
    while (token > 0 and tree.tokenTag(token - 1) == .doc_comment) {
        token -= 1;
        start = tree.tokenStart(token);
    }
    start = plainCommentStart(source, start);
    return @intCast(lineStartOf(source, start));
}

fn plainCommentStart(source: []const u8, start: usize) usize {
    var pos = start;
    while (pos > 0) {
        const previous_end = pos - 1; // the newline before `pos`
        if (source[previous_end] != '\n') break;
        const previous_start = lineStartOf(source, previous_end);
        var text = previous_start;
        while (text < previous_end and (source[text] == ' ' or source[text] == '\t')) text += 1;
        if (text == previous_end) break; // blank line
        if (text + 1 >= previous_end or source[text] != '/' or source[text + 1] != '/') break;
        if (text + 2 < previous_end and source[text + 2] == '!') break;
        pos = previous_start;
    }
    return pos;
}

fn isBlankOrCr(byte: u8) bool {
    return byte == ' ' or byte == '\t' or byte == '\r';
}

fn headerEnd(tree: *const Ast, source: []const u8) ?u32 {
    var end: ?u32 = null;
    var token: Ast.TokenIndex = 0;
    while (token < tree.tokens.len and
        tree.tokenTag(token) == .container_doc_comment) : (token += 1)
    {
        end = tree.tokenStart(token) + @as(u32, @intCast(tree.tokenSlice(token).len));
    }
    if (end != null) return end;

    // A plain `//` block at the very top followed by a blank line is a license
    // header, not an attached comment.
    var pos: usize = 0;
    var last_comment_end: ?usize = null;
    while (pos < source.len) {
        const line_end = std.mem.findScalarPos(u8, source, pos, '\n') orelse source.len;
        var text = pos;
        while (text < line_end and (source[text] == ' ' or source[text] == '\t')) text += 1;
        if (text + 1 < line_end and source[text] == '/' and source[text + 1] == '/') {
            if (text + 2 < line_end and source[text + 2] == '!') return null;
            last_comment_end = line_end;
        } else if (text == line_end) {
            if (last_comment_end != null) return @intCast(last_comment_end.?);
            return null;
        } else {
            return null;
        }
        if (line_end == source.len) break;
        pos = line_end + 1;
    }
    return null;
}

fn previousLineBlank(source: []const u8, position: usize) bool {
    if (position == 0 or source[position - 1] != '\n') return false;
    const previous_end = position - 1;
    const previous_start = lineStartOf(source, previous_end);
    var i = previous_start;
    while (i < previous_end and (source[i] == ' ' or source[i] == '\t')) i += 1;
    return i == previous_end;
}

fn lineStartOf(source: []const u8, position: usize) usize {
    var start = position;
    while (start > 0 and source[start - 1] != '\n') start -= 1;
    return start;
}

fn gapNewlines(source: []const u8, start: usize, end: usize) ?usize {
    if (start > end or end > source.len) return null;
    var newlines: usize = 0;
    for (source[start..end]) |byte| {
        switch (byte) {
            '\n' => newlines += 1,
            ' ', '\t', '\r' => {},
            else => return null,
        }
    }
    return newlines;
}

fn deletionStart(source: []const u8, start: usize, floor: usize) usize {
    var result = start;
    while (result > floor) {
        const previous_end = result - 1;
        if (source[previous_end] != '\n') break;
        const previous_start = lineStartOf(source, previous_end);
        if (previous_start < floor) break;
        var text = previous_start;
        while (text < previous_end and (source[text] == ' ' or source[text] == '\t')) text += 1;
        if (text != previous_end) break; // not a blank line
        result = previous_start;
    }
    return result;
}

fn overlapsFmtOff(arena: Allocator, source: []const u8, entries: []const Entry) !bool {
    var ranges: std.ArrayList(Deletion) = .empty;
    var off: ?usize = null;
    var pos: usize = 0;
    while (pos < source.len) {
        const line_end = std.mem.findScalarPos(u8, source, pos, '\n') orelse source.len;
        var text = pos;
        while (text < line_end and (source[text] == ' ' or source[text] == '\t')) text += 1;
        const rest = source[text..line_end];
        if (std.mem.startsWith(u8, rest, "// zig fmt: off")) {
            if (off == null) off = pos;
        } else if (std.mem.startsWith(u8, rest, "// zig fmt: on")) {
            if (off) |begin| {
                try ranges.append(arena, .{ .start = @intCast(begin), .end = @intCast(line_end) });
                off = null;
            }
        }
        if (line_end == source.len) break;
        pos = line_end + 1;
    }
    if (off) |begin| try ranges.append(
        arena,
        .{ .start = @intCast(begin), .end = @intCast(source.len) },
    );
    if (ranges.items.len == 0) return false;

    for (entries) |entry| {
        for (ranges.items) |range| {
            if (entry.source_start < range.end and entry.source_end > range.start) return true;
        }
    }
    return false;
}

fn parse(allocator: Allocator, source: [:0]const u8) !Ast {
    return Ast.parse(allocator, source, .{});
}

test "keyLess: case-insensitive natural" {
    try testing.expect(keyLess("Config.zig", "connection.zig"));
    try testing.expect(keyLess("x2.zig", "x10.zig"));
    try testing.expect(!keyLess("x10.zig", "x2.zig"));
    try testing.expect(keyLess("apple", "Banana"));
    try testing.expect(!keyLess("apple", "Apple"));
}

test "sorted block has no plan" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tree = try parse(arena,
        \\const std = @import("std");
        \\
        \\const zzz = @import("zzz.zig");
    );
    defer tree.deinit(arena);

    try testing.expect((try analyze(arena, &tree, tree.source)) == null);
}

test "unsorted block builds a replacement" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tree = try parse(arena,
        \\const zzz = @import("zzz.zig");
        \\const std = @import("std");
    );
    defer tree.deinit(arena);

    const plan = (try analyze(arena, &tree, tree.source)).?;
    try testing.expect(plan.fixable);
    try testing.expectEqualStrings(
        \\const std = @import("std");
        \\
        \\const zzz = @import("zzz.zig");
        \\
    , plan.block_text);
}

fn analyzeSource(arena: Allocator, source: [:0]const u8) !?Plan {
    var tree = try parse(arena, source);
    defer tree.deinit(arena);
    return analyze(arena, &tree, source);
}

test "compiler section has a fixed order" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const plan = (try analyzeSource(arena,
        \\const root = @import("root");
        \\const build_options = @import("build_options");
        \\const builtin = @import("builtin");
        \\const std = @import("std");
        \\
        \\const zzz = @import("zzz.zig");
    )).?;

    try testing.expectEqualStrings(
        "const std = @import(\"std\");\n" ++
            "const builtin = @import(\"builtin\");\n" ++
            "const build_options = @import(\"build_options\");\n" ++
            "const root = @import(\"root\");\n\n" ++
            "const zzz = @import(\"zzz.zig\");\n",
        plan.block_text,
    );
}

test "aliases sort by member after direct imports" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const plan = (try analyzeSource(arena,
        \\const std = @import("std");
        \\const Allocator = std.mem.Allocator;
        \\const print = std.debug.print;
    )).?;

    try testing.expectEqualStrings(
        "const std = @import(\"std\");\n" ++
            "const print = std.debug.print;\n" ++
            "const Allocator = std.mem.Allocator;\n",
        plan.block_text,
    );
}

test "parents sort by path" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const plan = (try analyzeSource(arena,
        \\const mux = @import("mux.zig");
        \\pub const Client = @import("client.zig").Client;
        \\const connection = @import("connection.zig");
    )).?;

    try testing.expectEqualStrings(
        "const connection = @import(\"connection.zig\");\n" ++
            "const mux = @import(\"mux.zig\");\n\n" ++
            "pub const Client = @import(\"client.zig\").Client;\n",
        plan.block_text,
    );
}

test "an alias stays with its parent import" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const plan = (try analyzeSource(arena,
        \\const Driver = @import("driver.zig").Driver;
        \\const Close = connection.Close;
        \\const Client = @import("client.zig").Client;
        \\const connection = @import("connection.zig");
    )).?;

    try testing.expectEqualStrings(
        "const Client = @import(\"client.zig\").Client;\n" ++
            "const connection = @import(\"connection.zig\");\n" ++
            "const Close = connection.Close;\n" ++
            "const Driver = @import(\"driver.zig\").Driver;\n",
        plan.block_text,
    );
}

test "aliases stay with their parent" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const plan = (try analyzeSource(arena,
        \\const stdx = @import("stdx");
        \\const testingx = @import("testingx");
        \\const net = stdx.net;
    )).?;

    try testing.expectEqualStrings(
        "const stdx = @import(\"stdx\");\n" ++
            "const net = stdx.net;\n" ++
            "const testingx = @import(\"testingx\");\n",
        plan.block_text,
    );
}

test "aliases sort by fully resolved path" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const plan = (try analyzeSource(arena,
        \\const std = @import("std");
        \\const Allocator = mem.Allocator;
        \\const math = std.math;
        \\const mem = std.mem;
        \\const testing = std.testing;
    )).?;

    try testing.expectEqualStrings(
        "const std = @import(\"std\");\n" ++
            "const math = std.math;\n" ++
            "const mem = std.mem;\n" ++
            "const Allocator = mem.Allocator;\n" ++
            "const testing = std.testing;\n",
        plan.block_text,
    );
}

test "a top-level @This alias does not split import aliases" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const plan = (try analyzeSource(arena,
        \\
        \\const Thing = @This();
        \\const std = @import("std");
        \\const math = std.math;
        \\const testing = std.testing;
    )).?;

    try testing.expectEqualStrings(
        "const std = @import(\"std\");\n" ++
            "const math = std.math;\n" ++
            "const testing = std.testing;\n\n",
        plan.block_text,
    );
    try testing.expectEqual(@as(usize, 3), plan.deletions.len);
}

test "a top-level @This alias after imports is transparent" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const plan = (try analyzeSource(arena,
        \\
        \\const std = @import("std");
        \\const Thing = @This();
        \\const math = std.math;
    )).?;

    try testing.expectEqualStrings(
        "const std = @import(\"std\");\n" ++
            "const math = std.math;\n\n",
        plan.block_text,
    );
    try testing.expectEqual(@as(usize, 1), plan.deletions.len);
}

test "a declaration before the import block stays below it" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const plan = (try analyzeSource(arena,
        \\
        \\const Thing = 1;
        \\const std = @import("std");
        \\const math = std.math;
    )).?;

    try testing.expectEqualStrings(
        "const std = @import(\"std\");\n" ++
            "const math = std.math;\n\n",
        plan.block_text,
    );
    try testing.expectEqual(@as(usize, 2), plan.deletions.len);
}

test "aliases below code stay put" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const plan = try analyzeSource(arena,
        \\const std = @import("std");
        \\const Io = std.Io;
        \\
        \\pub fn main() void {}
        \\
        \\const net = Io.net;
    );
    try testing.expectEqual(null, plan);
}

test "public re-exports form a second block" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const plan = (try analyzeSource(arena,
        \\pub const mux = @import("mux.zig");
        \\const std = @import("std");
        \\pub const Config = @import("Config.zig");
    )).?;

    try testing.expectEqualStrings(
        "const std = @import(\"std\");\n\n" ++
            "pub const Config = @import(\"Config.zig\");\n" ++
            "pub const mux = @import(\"mux.zig\");\n",
        plan.block_text,
    );
}

test "public aliases of private imports form a public group" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const plan = (try analyzeSource(arena,
        \\const build_options = @import("build_options");
        \\const std = @import("std");
        \\pub const version = build_options.version;
    )).?;

    try testing.expectEqualStrings(
        "const std = @import(\"std\");\n" ++
            "const build_options = @import(\"build_options\");\n\n" ++
            "pub const version = build_options.version;\n",
        plan.block_text,
    );
}

test "public sections stay inside the public block" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const plan = (try analyzeSource(arena,
        \\pub const Config = @import("Config.zig");
        \\const std = @import("std");
        \\pub const cli = @import("cli");
        \\const Linter = @import("Linter.zig");
    )).?;

    try testing.expectEqualStrings(
        "const std = @import(\"std\");\n\n" ++
            "const Linter = @import(\"Linter.zig\");\n\n" ++
            "pub const cli = @import(\"cli\");\n\n" ++
            "pub const Config = @import(\"Config.zig\");\n",
        plan.block_text,
    );
}

test "computed public consts stay below the public block" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const plan = (try analyzeSource(arena,
        \\const std = @import("std");
        \\pub const Duration = @import("Duration.zig");
        \\pub const computed = Duration.some();
    )).?;

    try testing.expectEqualStrings(
        "const std = @import(\"std\");\n\n" ++
            "pub const Duration = @import(\"Duration.zig\");\n\n",
        plan.block_text,
    );
}

test "a group comment preserves the group" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const plan = (try analyzeSource(arena,
        \\const std = @import("std");
        \\const zzz = @import("zzz.zig");
        \\
        \\// The platform modules.
        \\const log = @import("log.zig");
        \\const pages = @import("pages.zig");
        \\const sort = @import("sort.zig");
        \\
        \\pub fn main() void {}
    )).?;

    try testing.expect(plan.fixable);
    try testing.expectEqual(@as(usize, 0), plan.deletions.len);
    try testing.expectEqualStrings(
        "const std = @import(\"std\");\n\nconst zzz = @import(\"zzz.zig\");\n\n",
        plan.block_text,
    );
}

test "bottom import is hoisted with a deletion" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const plan = (try analyzeSource(arena,
        \\pub fn main() void {}
        \\
        \\const mux = @import("mux.zig");
    )).?;

    try testing.expect(plan.fixable);
    try testing.expectEqual(@as(usize, 1), plan.deletions.len);
    try testing.expectEqual(@as(u32, 0), plan.block_start);
    try testing.expectEqual(@as(u32, 0), plan.block_end);
    try testing.expectEqualStrings("const mux = @import(\"mux.zig\");\n\n", plan.block_text);
}

test "attached comments move with the declaration" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const plan = (try analyzeSource(arena,
        \\// zzz first
        \\const zzz = @import("zzz.zig");
        \\const std = @import("std");
    )).?;

    try testing.expectEqualStrings(
        "const std = @import(\"std\");\n\n" ++
            "// zzz first\n" ++
            "const zzz = @import(\"zzz.zig\");\n",
        plan.block_text,
    );
}

test "trailing comments stay on the line" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const plan = (try analyzeSource(arena,
        \\const std = @import("std"); // the std
        \\const zzz = @import("zzz.zig"); // zzz
    )).?;

    try testing.expectEqualStrings(
        "const std = @import(\"std\"); // the std\n\n" ++
            "const zzz = @import(\"zzz.zig\"); // zzz\n",
        plan.block_text,
    );
}

test "a freestanding comment skips the file" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const plan = try analyzeSource(arena,
        \\const zzz = @import("zzz.zig");
        \\
        \\// a section comment
        \\
        \\const std = @import("std");
    );
    try testing.expectEqual(null, plan);
}

test "zig fmt off skips the file" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const plan = try analyzeSource(arena,
        \\// zig fmt: off
        \\const zzz = @import("zzz.zig");
        \\const std = @import("std");
        \\// zig fmt: on
    );
    try testing.expectEqual(null, plan);
}

test "a shared line reports without a fix" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const plan = (try analyzeSource(
        arena,
        "const b = @import(\"b.zig\"); const a = @import(\"a.zig\");\n",
    )).?;
    try testing.expect(!plan.fixable);
}

test "a doc header keeps its blank line" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const plan = (try analyzeSource(arena,
        \\//! A module.
        \\
        \\const zzz = @import("zzz.zig");
        \\const std = @import("std");
    )).?;

    try testing.expect(plan.block_start > 0);
    try testing.expectStringStartsWith(plan.block_text, "\n\nconst std = @import(\"std\");");
}

test "a license header stays put" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const plan = (try analyzeSource(arena,
        \\// Copyright 2026
        \\// Licensed under MIT
        \\
        \\const zzz = @import("zzz.zig");
        \\const std = @import("std");
    )).?;

    try testing.expect(plan.block_start > 0);
    try testing.expectStringStartsWith(plan.block_text, "\n\nconst std = @import(\"std\");");
}

test "relative files sort in the file section" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const plan = (try analyzeSource(arena,
        \\const Config = @import("Config.zig");
        \\const Shared = @import("../shared/shared.zig");
    )).?;

    try testing.expectEqualStrings(
        "const Shared = @import(\"../shared/shared.zig\");\n" ++
            "const Config = @import(\"Config.zig\");\n",
        plan.block_text,
    );
}
