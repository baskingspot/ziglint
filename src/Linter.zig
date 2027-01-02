//! Core linter that parses Zig source and runs lint rules.

const std = @import("std");
const ascii = std.ascii;
const assert = std.debug.assert;
const print = std.debug.print;
const Io = std.Io;
const mem = std.mem;
const Allocator = mem.Allocator;
const testing = std.testing;
const Ast = std.zig.Ast;

const stdx = @import("stdx");

const Config = @import("Config.zig");
const doc_comments = @import("doc_comments.zig");
const import_order = @import("import_order.zig");
const ModuleGraph = @import("ModuleGraph.zig");
const rules = @import("rules.zig");
const token_text = @import("token_text.zig");
const TypeResolver = @import("TypeResolver.zig");
const zig_env = @import("zig_env.zig");

pub const DeprecationKey = struct {
    module_path_hash: u64,
    node: Ast.Node.Index,

    pub fn init(module_path: []const u8, node: Ast.Node.Index) DeprecationKey {
        return .{
            .module_path_hash = std.hash.Wyhash.hash(0, module_path),
            .node = node,
        };
    }
};

const Linter = @This();

allocator: Allocator,
source: [:0]const u8,
path: []const u8,
tree: Ast,
/// False when the tree belongs to a ModuleGraph module and is borrowed.
owns_tree: bool,
diagnostics: std.ArrayList(Diagnostic),
seen_imports: std.StringHashMapUnmanaged(Ast.TokenIndex),
type_resolver: ?*TypeResolver,
module_path: ?[]const u8,
/// The current tree's declaration index, looked up once per lint.
module_decl_index: ?*const ModuleGraph.DeclIndex,
/// Resolved types of function parameter type nodes, keyed by node index.
param_type_cache: std.AutoHashMapUnmanaged(u32, TypeResolver.TypeInfo),
config: *const Config,
allocated_contexts: std.ArrayList([]const u8),
/// Backing storage for `Diagnostic.fixes` slices, freed at deinit.
allocated_fixes: std.ArrayList([]Fix),
/// `ziglint-ignore-start` / `ziglint-ignore-end` regions, built once per lint.
ignore_ranges: std.ArrayList(IgnoreRange),
/// Single-line `ziglint-ignore:` directives, built once per lint.
line_ignores: std.ArrayList(LineIgnore),
/// Byte offset of the start of each source line, built when line ignores exist.
line_starts: std.ArrayList(usize),
/// Over-long lines found during the ignore scan, reported by Z024.
long_lines: std.ArrayList(LongLine),
public_types: std.StringHashMapUnmanaged(void),
imported_types: std.StringHashMapUnmanaged(void),
import_bindings: std.StringHashMapUnmanaged(ImportInfo),
container_decls: std.ArrayList(ContainerDecl),
used_identifiers: std.StringHashMapUnmanaged(void),
current_fn_return_type: Ast.Node.OptionalIndex,
parent_map: []Ast.Node.OptionalIndex,
/// Cache of (module_path, node) -> is_deprecated to avoid re-parsing doc comments
deprecation_cache: std.AutoHashMapUnmanaged(DeprecationKey, bool),
verbose: bool,
use_color: bool,
io: ?Io,
/// Track time spent checking each rule type (nanoseconds)
rule_timings: std.AutoHashMapUnmanaged(rules.Rule, u64),
rule_timer: ?Io.Clock.Timestamp,

const default_config: Config = .{};

const LongLine = struct {
    line: u32,
    start: usize,
    end: usize,
};

const ImportInfo = struct {
    name_token: Ast.TokenIndex,
    /// Declaration node, so Z013 can delete the whole binding.
    node: Ast.Node.Index,
    is_pub: bool,
    is_discard: bool,
};

const ContainerDecl = struct {
    node: Ast.Node.Index,
    name_token: Ast.TokenIndex,
    is_import: bool,
};

/// Rule codes are used as bit positions in ignore masks.
const max_rule_mask_bits = 64;

/// Every rule's bit, for `ziglint-ignore: all`.
const all_rules_mask: u64 = blk: {
    var mask: u64 = 0;
    const info = @typeInfo(rules.Rule).@"enum";
    for (info.field_values) |value| {
        if (value >= max_rule_mask_bits) {
            @compileError("rule code does not fit in an ignore mask");
        }
        mask |= @as(u64, 1) << @intCast(value);
    }
    break :blk mask;
};

fn ruleMask(rule: rules.Rule) u64 {
    return @as(u64, 1) << @intCast(@backingInt(rule));
}

/// One `ziglint-ignore-start` ... `ziglint-ignore-end` region. `end` is
/// exclusive; a block with no end marker runs to the end of the file.
const IgnoreRange = struct {
    start: u32,
    end: u32,
    mask: u64,
};

/// A single-line `ziglint-ignore:` directive and the rules it names.
const LineIgnore = struct {
    line: u32,
    mask: u64,
};

const IgnoreKind = enum { line, start, end };

const IgnoreDirective = struct {
    kind: IgnoreKind,
    mask: u64,
};

/// A source edit that resolves a diagnostic. `start` and `end` are byte
/// offsets into the linter's source, and `start == end` is a pure insertion.
/// Replacement text is a static literal or owned by the linter, so it stays
/// valid until `deinit`.
pub const Fix = struct {
    start: u32,
    end: u32,
    replacement: []const u8,
};

// ast-grep-ignore: public-struct-field-default -- the reporter's record; omitted parts are empty
pub const Diagnostic = struct {
    path: []const u8,
    line: u32,
    column: u32,
    rule: rules.Rule,
    context: []const u8 = "",
    /// Edits that resolve this diagnostic, applied as a group. Empty when the
    /// rule has no mechanical fix. Ignored by the reporter; only `--fix` uses it.
    fixes: []const Fix = &.{},

    // ANSI escape codes
    const dim = "\x1b[2m";
    const cyan = "\x1b[36m";
    const yellow = "\x1b[33m";
    const reset = "\x1b[0m";

    pub fn write(
        self: Diagnostic,
        writer: *Io.Writer,
        use_color: bool,
        display_path: []const u8,
    ) !void {
        if (use_color) {
            try writer.print("{s}{s}{s}{s}:{s} {s}{s}{s}:{s}{s}{}{s}{s}:{s} ", .{
                yellow,
                self.rule.code(),
                reset,
                dim,
                reset,
                dim,
                display_path,
                reset,
                dim,
                cyan,
                self.line,
                reset,
                dim,
                reset,
            });
        } else {
            try writer.print("{s}: {s}:{}: ", .{
                self.rule.code(),
                display_path,
                self.line,
            });
        }
        try self.rule.writeMessage(writer, self.context, use_color);
        try writer.writeByte('\n');
    }
};

pub fn init(
    allocator: Allocator,
    source: [:0]const u8,
    path: []const u8,
    config: ?*const Config,
) Linter {
    return initLinter(allocator, source, path, null, null, config);
}

pub fn initWithSemantics(
    allocator: Allocator,
    source: [:0]const u8,
    path: []const u8,
    type_resolver: *TypeResolver,
    module_path: []const u8,
    config: ?*const Config,
) Linter {
    return initLinter(allocator, source, path, type_resolver, module_path, config);
}

/// A linter over a syntax tree the caller owns, such as a loaded module's.
/// `deinit` does not free the tree.
pub fn initWithBorrowedTree(
    allocator: Allocator,
    source: [:0]const u8,
    path: []const u8,
    tree: Ast,
    type_resolver: *TypeResolver,
    module_path: []const u8,
    config: ?*const Config,
) Linter {
    return initLinterWithTree(
        allocator,
        source,
        path,
        tree,
        false,
        type_resolver,
        module_path,
        config,
    );
}

/// Every field is written here and none carry a default, so a new field is a
/// decision at the constructor instead of a value that appears from nowhere
/// (house rule: a public struct names its constructor and requires its fields).
fn initLinter(
    allocator: Allocator,
    source: [:0]const u8,
    path: []const u8,
    type_resolver: ?*TypeResolver,
    module_path: ?[]const u8,
    config: ?*const Config,
) Linter {
    const tree: Ast = Ast.parse(allocator, source, .{
        .mode = if (isZonFile(path)) .zon else .zig,
    }) catch unreachable;
    return initLinterWithTree(
        allocator,
        source,
        path,
        tree,
        true,
        type_resolver,
        module_path,
        config,
    );
}

fn initLinterWithTree(
    allocator: Allocator,
    source: [:0]const u8,
    path: []const u8,
    tree: Ast,
    owns_tree: bool,
    type_resolver: ?*TypeResolver,
    module_path: ?[]const u8,
    config: ?*const Config,
) Linter {
    return .{
        .allocator = allocator,
        .source = source,
        .path = path,
        .tree = tree,
        .owns_tree = owns_tree,
        .diagnostics = .empty,
        .seen_imports = .empty,
        .type_resolver = type_resolver,
        .module_path = module_path,
        .module_decl_index = null,
        .param_type_cache = .empty,
        .config = config orelse &default_config,
        .allocated_contexts = .empty,
        .allocated_fixes = .empty,
        .ignore_ranges = .empty,
        .line_ignores = .empty,
        .line_starts = .empty,
        .long_lines = .empty,
        .public_types = .empty,
        .imported_types = .empty,
        .import_bindings = .empty,
        .container_decls = .empty,
        .used_identifiers = .empty,
        .current_fn_return_type = .none,
        .parent_map = &.{},
        .deprecation_cache = .empty,
        .verbose = false,
        .use_color = false,
        .io = null,
        .rule_timings = .empty,
        .rule_timer = null,
    };
}

pub fn deinit(self: *Linter) void {
    for (self.allocated_contexts.items) |ctx| {
        self.allocator.free(ctx);
    }
    self.allocated_contexts.deinit(self.allocator);
    for (self.allocated_fixes.items) |fixes| self.allocator.free(fixes);
    self.allocated_fixes.deinit(self.allocator);
    self.ignore_ranges.deinit(self.allocator);
    self.line_ignores.deinit(self.allocator);
    self.line_starts.deinit(self.allocator);
    self.long_lines.deinit(self.allocator);
    if (self.owns_tree) self.tree.deinit(self.allocator);
    self.diagnostics.deinit(self.allocator);
    self.seen_imports.deinit(self.allocator);
    self.public_types.deinit(self.allocator);
    self.imported_types.deinit(self.allocator);
    self.import_bindings.deinit(self.allocator);
    self.container_decls.deinit(self.allocator);
    self.used_identifiers.deinit(self.allocator);
    self.deprecation_cache.deinit(self.allocator);
    self.rule_timings.deinit(self.allocator);
    self.param_type_cache.deinit(self.allocator);
    if (self.parent_map.len > 0) {
        self.allocator.free(self.parent_map);
    }
    self.* = undefined;
}

pub fn lint(self: *Linter) void {
    var timer: ?Io.Clock.Timestamp = null;
    if (self.verbose and self.io != null) {
        timer = .now(self.io.?, .awake);
        self.rule_timer = .now(self.io.?, .awake);
    } else {
        self.rule_timer = null;
    }

    const dim = if (self.use_color) "\x1b[2m" else "";
    const cyan = if (self.use_color) "\x1b[36m" else "";
    const yellow = if (self.use_color) "\x1b[33m" else "";
    const reset = if (self.use_color) "\x1b[0m" else "";

    self.buildIgnores();

    self.checkParseErrors();
    if (self.tree.errors.len > 0) return;

    // ZON has no Zig declarations or types. Only parse errors and the
    // optimize-mode rule apply there; the other rules expect Zig code.
    if (isZonFile(self.path)) {
        self.buildParentMap();
        self.checkLegacyOptimizeModes();
        return;
    }

    self.checkLineLength();
    self.checkFileAsStruct();

    const setup_start = if (timer) |t| timerRead(self.io.?, t) else 0;
    self.module_decl_index = if (self.type_resolver) |resolver|
        resolver.graph.declIndexForTree(&self.tree)
    else
        null;
    self.buildPublicTypesMap();
    self.collectAllIdentifiers();
    self.buildParentMap();

    if (self.verbose and timer != null) {
        const elapsed = timerRead(self.io.?, timer.?) - setup_start;
        print(
            "{s}│   setup:       {s}{d:>7.2}ms{s}\n",
            .{ dim, cyan, @as(f64, @floatFromInt(elapsed)) / 1_000_000.0, reset },
        );
    }

    const visit_start = if (timer) |t| timerRead(self.io.?, t) else 0;
    for (self.tree.rootDecls()) |node| {
        self.visitNode(node);
    }

    if (self.verbose and timer != null) {
        const elapsed = timerRead(self.io.?, timer.?) - visit_start;
        print(
            "{s}│   visit:       {s}{d:>7.2}ms{s} ({d} nodes)\n",
            .{
                dim,
                cyan,
                @as(f64, @floatFromInt(elapsed)) / 1_000_000.0,
                reset,
                self.tree.nodes.len,
            },
        );
    }

    const checks_start = if (timer) |t| timerRead(self.io.?, t) else 0;
    self.checkDeprecations();
    self.checkLegacyOptimizeModes();
    self.checkUnusedImports();
    self.checkUnusedDecls();
    self.checkAliasUsage();
    self.checkImportAliases();
    self.checkRedundantComptimeAll();
    self.checkThisBuiltin();
    self.checkInlineImports();
    self.checkCatchReturnAll();
    self.checkEmptyCatchAll();
    self.checkAnonymousMethodCalls();
    self.checkInstanceDeclAccess();
    self.checkPrintLiteralArgs();
    self.checkTestingExpect();
    self.checkImportOrder();

    if (self.verbose and timer != null) {
        const elapsed = timerRead(self.io.?, timer.?) - checks_start;
        print(
            "{s}│   checks:      {s}{d:>7.2}ms{s}\n",
            .{ dim, cyan, @as(f64, @floatFromInt(elapsed)) / 1_000_000.0, reset },
        );
    }

    // Print per-rule timing breakdown if verbose
    if (self.verbose and self.rule_timings.count() > 0) {
        print("{s}│   rules:{s}\n", .{ dim, reset });

        // Sort rules by time spent (descending)
        const Entry = struct { rule: rules.Rule, time_ns: u64 };
        var entries: std.ArrayList(Entry) = .empty;
        defer entries.deinit(self.allocator);

        var iter = self.rule_timings.iterator();
        while (iter.next()) |entry| {
            entries.append(
                self.allocator,
                .{ .rule = entry.key_ptr.*, .time_ns = entry.value_ptr.* },
            ) catch continue;
        }

        // Simple bubble sort by time (descending)
        for (0..entries.items.len) |i| {
            for (i + 1..entries.items.len) |j| {
                if (entries.items[j].time_ns > entries.items[i].time_ns) {
                    const tmp = entries.items[i];
                    entries.items[i] = entries.items[j];
                    entries.items[j] = tmp;
                }
            }
        }

        for (entries.items) |entry| {
            const time_ms = @as(f64, @floatFromInt(entry.time_ns)) / 1_000_000.0;
            print(
                "{s}│     {s}{s}{s}: {s}{d:>7.2}ms{s}\n",
                .{ dim, yellow, entry.rule.code(), reset, cyan, time_ms, reset },
            );
        }
    }
}

const tokenIs = token_text.is;
const tokenText = token_text.text;
const tokenTextEql = token_text.eql;

fn timerRead(io: Io, timer: Io.Clock.Timestamp) u64 {
    const elapsed_ns = timer.untilNow(io).raw.toNanoseconds();
    return @intCast(@max(elapsed_ns, 0));
}

fn trackRuleTime(self: *Linter, rule: rules.Rule, time_ns: u64) void {
    if (!self.verbose) return;

    const entry = self.rule_timings.getOrPut(self.allocator, rule) catch return;
    if (!entry.found_existing) {
        entry.value_ptr.* = 0;
    }
    entry.value_ptr.* += time_ns;
}

fn collectAllIdentifiers(self: *Linter) void {
    for (0..self.tree.nodes.len) |i| {
        const node: Ast.Node.Index = @fromBackingInt(@intCast(i));
        const tag = self.tree.nodeTag(node);
        switch (tag) {
            .identifier, .enum_literal => {
                // `.init()` can reference a container declaration when the
                // result type is known, so its name counts just like `Type.init`.
                const name = self.tree.tokenSlice(self.tree.nodeMainToken(node));
                self.track(&self.used_identifiers, name);
            },
            .field_access => {
                // Walk field_access chain, tracking all field names and root identifier
                var current = node;
                while (self.tree.nodeTag(current) == .field_access) {
                    const data = self.tree.nodeData(current).node_and_token;
                    const field_name = self.tree.tokenSlice(data[1]);
                    self.track(&self.used_identifiers, field_name);
                    current = data[0];
                }
                if (self.tree.nodeTag(current) == .identifier) {
                    const name = self.tree.tokenSlice(self.tree.nodeMainToken(current));
                    self.track(&self.used_identifiers, name);
                }
            },
            else => {},
        }
    }
}

fn checkParseErrors(self: *Linter) void {
    for (self.tree.errors) |err| {
        var message: Io.Writer.Allocating = .init(self.allocator);
        defer message.deinit();
        self.tree.renderError(err, &message.writer) catch continue;

        const context = message.toOwnedSlice() catch continue;
        self.allocated_contexts.append(self.allocator, context) catch {
            self.allocator.free(context);
            continue;
        };

        var loc = self.tokenLocation(err.token);
        loc.column += self.tree.errorOffset(err);
        self.report(loc, .Z003, context);
    }
}

fn checkUnusedImports(self: *Linter) void {
    var it = self.import_bindings.iterator();
    while (it.next()) |entry| {
        const name = entry.key_ptr.*;
        const info = entry.value_ptr.*;

        // Skip pub re-exports - they're intentionally exposed
        if (info.is_pub) continue;

        // Discarded imports `_ = @import(...)` are always unused
        if (info.is_discard) {
            const loc = self.tokenLocation(info.name_token);
            self.reportWithFixes(loc, .Z013, name, self.declarationDeletionFixes(info.node));
            continue;
        }

        // Check if the bound name is used elsewhere
        if (!self.used_identifiers.contains(name)) {
            const loc = self.tokenLocation(info.name_token);
            self.reportWithFixes(loc, .Z013, name, self.declarationDeletionFixes(info.node));
        }
    }
}

/// Z039: private and public import blocks at the top, three sections each,
/// parent imports with their aliases attached, case-insensitive natural order.
/// The analysis and the fix live in `import_order.zig`; this function only
/// reports and owns the edits.
fn checkImportOrder(self: *Linter) void {
    if (!self.config.isRuleEnabled(.Z039)) return;

    var arena_state: std.heap.ArenaAllocator = .init(self.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const plan = (import_order.analyze(arena, &self.tree, self.source) catch return) orelse return;

    if (!plan.fixable) {
        self.report(plan.location, .Z039, "");
        return;
    }

    const text = self.allocator.dupe(u8, plan.block_text) catch return;
    self.trackContext(text);

    const fixes = self.allocator.alloc(Fix, 1 + plan.deletions.len) catch {
        self.allocator.free(text);
        return;
    };
    fixes[0] = .{ .start = plan.block_start, .end = plan.block_end, .replacement = text };
    for (plan.deletions, 1..) |deletion, i| {
        fixes[i] = .{ .start = deletion.start, .end = deletion.end, .replacement = "" };
    }
    self.allocated_fixes.append(self.allocator, fixes) catch {
        self.allocator.free(fixes);
        return;
    };

    self.reportWithFixes(plan.location, .Z039, "", fixes);
}

fn checkUnusedDecls(self: *Linter) void {
    if (!self.config.isRuleEnabled(.Z037)) return;

    for (self.container_decls.items) |decl| {
        if (decl.is_import) continue;
        if (self.isPublicDecl(decl.node) or self.isExportedDecl(decl.node)) continue;
        const name = self.tree.tokenSlice(decl.name_token);
        if (mem.eql(u8, name, "_")) continue;
        if (self.used_identifiers.contains(name)) continue;

        const loc = self.tokenLocation(decl.name_token);
        self.report(loc, .Z037, name);
    }
}

fn isAssignmentTag(tag: Ast.Node.Tag) bool {
    return switch (tag) {
        .assign,
        .assign_mul,
        .assign_div,
        .assign_mod,
        .assign_add,
        .assign_sub,
        .assign_shl,
        .assign_shl_sat,
        .assign_shr,
        .assign_bit_and,
        .assign_bit_xor,
        .assign_bit_or,
        .assign_mul_wrap,
        .assign_add_wrap,
        .assign_sub_wrap,
        .assign_mul_sat,
        .assign_add_sat,
        .assign_sub_sat,
        => true,
        else => false,
    };
}

/// True when `node` is on the left side of an assignment.
fn isAssignmentTarget(self: *Linter, node: Ast.Node.Index) bool {
    var child = node;
    while (self.parent_map[@backingInt(child)].unwrap()) |parent| {
        const tag = self.tree.nodeTag(parent);
        if (isAssignmentTag(tag)) {
            const data = self.tree.nodeData(parent).node_and_node;
            return data[0] == child;
        }
        if (tag == .assign_destructure) {
            const destructure = self.tree.assignDestructure(parent);
            for (destructure.ast.variables) |target| {
                if (target == child) return true;
            }
            return false;
        }
        child = parent;
    }
    return false;
}

const Alias = struct {
    name: []const u8,
    rhs_node: Ast.Node.Index,
};

/// Reports qualified paths that have an alias in scope, such as
/// `std.testing.expect(...)` when `const testing = std.testing;` exists.
/// The alias declaration itself is never reported; the qualified use is.
fn checkAliasUsage(self: *Linter) void {
    if (!self.config.isRuleEnabled(.Z035)) return;

    var aliases: std.ArrayList(Alias) = .empty;
    defer aliases.deinit(self.allocator);
    self.collectAliases(&aliases);
    if (aliases.items.len == 0) return;

    for (0..self.tree.nodes.len) |i| {
        const node: Ast.Node.Index = @fromBackingInt(@intCast(i));
        if (self.tree.nodeTag(node) != .field_access) continue;
        if (!isIdentifierPath(&self.tree, node)) continue;

        const alias = self.findMatchingAlias(aliases.items, node) orelse continue;
        if (node == alias.rhs_node) continue;

        // The left side of an assignment is written, not read. Replacing it
        // with an alias of the old value would change the program.
        if (self.isAssignmentTarget(node)) continue;

        // Tests often compare an alias to its source, e.g.
        // `expectEqual(alias, path)`. Replacing the path there would make the
        // comparison vacuous, so skip when the alias is another argument.
        if (self.isAliasComparison(node, alias.name)) continue;

        // A longer path can match a more specific alias. Report the outermost
        // match so one expression does not produce two diagnostics.
        if (self.parent_map[@backingInt(node)].unwrap()) |parent| {
            if (self.tree.nodeTag(parent) == .field_access and
                self.findMatchingAlias(aliases.items, parent) != null)
            {
                continue;
            }
        }

        const root = identifierPathRoot(&self.tree, node);
        const loc = self.tokenLocation(self.tree.nodeMainToken(root));
        const path = self.getNodeSource(node);
        const context = self.allocator.print("{s}\x00{s}", .{ alias.name, path }) catch continue;
        self.trackContext(context);
        self.report(loc, .Z035, context);
    }
}

const AliasCandidate = struct {
    root: []const u8,
    child: []const u8,
    uses: u32,
    first_token: Ast.TokenIndex,
};

pub const CandidateKey = struct {
    root: []const u8,
    child: []const u8,
};

const CandidateKeyContext = struct {
    pub fn hash(_: CandidateKeyContext, key: CandidateKey) u64 {
        var h: std.hash.Wyhash = .init(0);
        h.update(key.root);
        h.update(".");
        h.update(key.child);
        return h.final();
    }

    pub fn eql(_: CandidateKeyContext, a: CandidateKey, b: CandidateKey) bool {
        return mem.eql(u8, a.root, b.root) and mem.eql(u8, a.child, b.child);
    }
};

const PathParts = struct {
    root_token: Ast.TokenIndex,
    fields: [16]Ast.TokenIndex,
    count: usize,

    fn firstField(self: *const PathParts) Ast.TokenIndex {
        return self.fields[self.count - 1];
    }
};

fn identifierPathParts(tree: *const Ast, node: Ast.Node.Index) ?PathParts {
    var parts: PathParts = .{ .root_token = 0, .fields = undefined, .count = 0 };
    var current = node;
    while (tree.nodeTag(current) == .field_access) {
        if (parts.count == parts.fields.len) return null;
        const data = tree.nodeData(current).node_and_token;
        parts.fields[parts.count] = data[1];
        parts.count += 1;
        current = data[0];
    }
    if (parts.count == 0) return null;
    if (tree.nodeTag(current) != .identifier) return null;
    parts.root_token = tree.nodeMainToken(current);
    return parts;
}

fn isRootScopedDecl(self: *Linter, node: Ast.Node.Index) bool {
    return self.parent_map[@backingInt(node)].unwrap() == null;
}

fn markShadowedRoot(
    self: *Linter,
    name: []const u8,
    node: Ast.Node.Index,
    shadowed_roots: *std.StringHashMapUnmanaged(void),
) void {
    const binding = self.import_bindings.get(name) orelse return;
    if (binding.node == node) return;
    // ziglint-ignore: Z026 -- the shadow set is an optimization
    shadowed_roots.put(self.allocator, name, {}) catch {};
}

fn importPathForBinding(self: *Linter, node: Ast.Node.Index) ?[]const u8 {
    const var_decl = self.tree.fullVarDecl(node) orelse return null;
    const init_node = var_decl.ast.init_node.unwrap() orelse return null;
    if (self.tree.nodeTag(init_node) != .builtin_call_two and
        self.tree.nodeTag(init_node) != .builtin_call_two_comma) return null;
    if (!tokenIs(&self.tree, self.tree.nodeMainToken(init_node), "@import")) return null;
    var buf: [2]Ast.Node.Index = undefined;
    const params = self.tree.builtinCallParams(&buf, init_node) orelse return null;
    if (params.len != 1) return null;
    const arg_token = self.tree.nodeMainToken(params[0]);
    const raw = self.tree.tokenSlice(arg_token);
    if (raw.len < 2 or raw[0] != '"') return null;
    return raw[1 .. raw.len - 1];
}

fn isConfiguredModuleRoot(self: *Linter, root_name: []const u8, binding_node: Ast.Node.Index) bool {
    const modules = self.config.rules.Z044.modules;
    if (modules.len == 0) return false;
    const import_path = self.importPathForBinding(binding_node);
    for (modules) |module| {
        if (mem.eql(u8, module, root_name)) return true;
        if (import_path) |path| {
            if (mem.eql(u8, module, path)) return true;
        }
    }
    return false;
}

fn isPlainAliasName(name: []const u8) bool {
    if (name.len == 0) return false;
    if (!(ascii.isAlphabetic(name[0]) or name[0] == '_')) return false;
    for (name[1..]) |c| {
        if (!(ascii.isAlphanumeric(c) or c == '_' or c >= 0x80)) return false;
    }
    return true;
}

fn collectPipeCaptureNames(
    self: *Linter,
    start_token: Ast.TokenIndex,
    declared: *std.StringHashMapUnmanaged(void),
    shadowed_roots: *std.StringHashMapUnmanaged(void),
) void {
    var token = start_token;
    if (self.tree.tokenTag(token) == .asterisk) token += 1;
    var limit: u8 = 0;
    while (limit < 16 and token < self.tree.tokens.len) : ({
        token += 1;
        limit += 1;
    }) {
        const tag = self.tree.tokenTag(token);
        if (tag == .pipe) break;
        if (tag == .identifier) {
            const name = tokenText(&self.tree, token);
            // ziglint-ignore: Z026 -- the name set is an optimization
            declared.put(self.allocator, name, {}) catch {};
            if (self.import_bindings.contains(name)) {
                // ziglint-ignore: Z026 -- the shadow set is an optimization
                shadowed_roots.put(self.allocator, name, {}) catch {};
            }
        } else if (tag != .comma and tag != .asterisk) {
            break;
        }
    }
}

/// Z044: suggest a one-level namespace alias for an import binding path when
/// repeated qualified uses pay for the declaration. Deeper paths are never
/// candidates: `std.mem` can become `const mem = std.mem;`, while
/// `std.std.mem.eql` cannot become `const eql = std.std.mem.eql;`.
fn checkImportAliases(self: *Linter) void {
    if (!self.config.isRuleEnabled(.Z044)) return;

    var candidates: std.HashMapUnmanaged(
        CandidateKey,
        AliasCandidate,
        CandidateKeyContext,
        80,
    ) = .empty;
    defer candidates.deinit(self.allocator);
    var declared: std.StringHashMapUnmanaged(void) = .empty;
    defer declared.deinit(self.allocator);
    var aliased: std.HashMapUnmanaged(CandidateKey, void, CandidateKeyContext, 80) = .empty;
    defer aliased.deinit(self.allocator);
    var shadowed_roots: std.StringHashMapUnmanaged(void) = .empty;
    defer shadowed_roots.deinit(self.allocator);

    // An existing namespace alias, under any name, suppresses a new one.
    for (self.tree.rootDecls()) |decl| {
        const var_decl = self.tree.fullVarDecl(decl) orelse continue;
        const init_node = var_decl.ast.init_node.unwrap() orelse continue;
        const parts = identifierPathParts(&self.tree, init_node) orelse continue;
        if (parts.count != 1) continue;
        const root_name = tokenText(&self.tree, parts.root_token);
        const binding = self.import_bindings.get(root_name) orelse continue;
        if (!self.isRootScopedDecl(binding.node)) continue;
        if (!self.isConfiguredModuleRoot(root_name, binding.node)) continue;
        const child_name = tokenText(&self.tree, parts.firstField());
        // ziglint-ignore: Z026 -- the alias set is an optimization
        aliased.put(self.allocator, .{ .root = root_name, .child = child_name }, {}) catch {};
    }

    for (0..self.tree.nodes.len) |i| {
        const node: Ast.Node.Index = @fromBackingInt(@intCast(i));
        switch (self.tree.nodeTag(node)) {
            .simple_var_decl, .aligned_var_decl, .local_var_decl, .global_var_decl => {
                const var_decl = self.tree.fullVarDecl(node) orelse continue;
                const name = tokenText(&self.tree, var_decl.ast.mut_token + 1);
                // ziglint-ignore: Z026 -- the declaration set is an optimization
                declared.put(self.allocator, name, {}) catch {};
                self.markShadowedRoot(name, node, &shadowed_roots);
            },
            .for_simple, .@"for" => {
                const full = self.tree.fullFor(node) orelse continue;
                self.collectPipeCaptureNames(full.payload_token, &declared, &shadowed_roots);
            },
            .while_simple, .while_cont, .@"while" => {
                const full = self.tree.fullWhile(node) orelse continue;
                if (full.payload_token) |token| {
                    self.collectPipeCaptureNames(token, &declared, &shadowed_roots);
                }
                if (full.error_token) |token| {
                    self.collectPipeCaptureNames(token, &declared, &shadowed_roots);
                }
            },
            .if_simple, .@"if" => {
                const full = self.tree.fullIf(node) orelse continue;
                if (full.payload_token) |token| {
                    self.collectPipeCaptureNames(token, &declared, &shadowed_roots);
                }
                if (full.error_token) |token| {
                    self.collectPipeCaptureNames(token, &declared, &shadowed_roots);
                }
            },
            .switch_case_one,
            .switch_case_inline_one,
            .switch_case,
            .switch_case_inline,
            => {
                const case = self.tree.fullSwitchCase(node) orelse continue;
                if (case.payload_token) |token| {
                    self.collectPipeCaptureNames(token, &declared, &shadowed_roots);
                }
            },
            .@"catch" => {
                const pipe = self.tree.nodeMainToken(node) + 1;
                if (self.tree.tokenTag(pipe) == .pipe) {
                    self.collectPipeCaptureNames(pipe + 1, &declared, &shadowed_roots);
                }
            },
            .container_field_init, .container_field_align, .container_field => {
                const field = self.tree.fullContainerField(node) orelse continue;
                if (field.ast.tuple_like) continue;
                const name = tokenText(&self.tree, field.ast.main_token);
                // ziglint-ignore: Z026 -- the declaration set is an optimization
                declared.put(self.allocator, name, {}) catch {};
                self.markShadowedRoot(name, node, &shadowed_roots);
            },
            .fn_decl => {
                var proto_buf: [1]Ast.Node.Index = undefined;
                const proto = self.tree.fullFnProto(&proto_buf, node) orelse continue;
                if (proto.name_token) |token| {
                    const name = tokenText(&self.tree, token);
                    // ziglint-ignore: Z026 -- the declaration set is an optimization
                    declared.put(self.allocator, name, {}) catch {};
                    self.markShadowedRoot(name, node, &shadowed_roots);
                }
                var params = proto.iterate(&self.tree);
                while (params.next()) |param| {
                    if (param.name_token) |token| {
                        const param_name = tokenText(&self.tree, token);
                        // ziglint-ignore: Z026 -- the declaration set is an optimization
                        declared.put(self.allocator, param_name, {}) catch {};
                        if (self.import_bindings.contains(param_name)) {
                            // ziglint-ignore: Z026 -- the shadow set is an optimization
                            shadowed_roots.put(self.allocator, param_name, {}) catch {};
                        }
                    }
                }
            },
            .field_access => {
                if (self.parent_map[@backingInt(node)].unwrap()) |parent| {
                    if (self.tree.nodeTag(parent) == .field_access) continue;
                }
                const parts = identifierPathParts(&self.tree, node) orelse continue;
                const root_name = tokenText(&self.tree, parts.root_token);
                const binding = self.import_bindings.get(root_name) orelse continue;
                if (!self.isRootScopedDecl(binding.node)) continue;
                if (!self.isConfiguredModuleRoot(root_name, binding.node)) continue;
                if (shadowed_roots.contains(root_name)) continue;

                const child_token = parts.firstField();
                const child_name = tokenText(&self.tree, child_token);
                if (!isPlainAliasName(child_name)) continue;
                // A bare `root.child` path counts for a type-like name (Io,
                // Rule, Build); a lowercase leaf such as `math.sin` is a
                // function call, not a namespace use. A direct call to a
                // PascalCase type function (`std.ArrayList(...)`) is also a
                // call, not a namespace use.
                if (parts.count == 1) {
                    if (!isPascalCase(child_name)) continue;
                    if (self.parent_map[@backingInt(node)].unwrap()) |parent| {
                        switch (self.tree.nodeTag(parent)) {
                            .call_one,
                            .call_one_comma,
                            .call,
                            .call_comma,
                            => {
                                var call_buf: [1]Ast.Node.Index = undefined;
                                const call = self.tree.fullCall(&call_buf, parent) orelse break;
                                if (call.ast.fn_expr == node) continue;
                            },
                            else => {},
                        }
                    }
                }

                const key: CandidateKey = .{ .root = root_name, .child = child_name };
                const entry = candidates.getOrPut(self.allocator, key) catch continue;
                if (!entry.found_existing) {
                    entry.value_ptr.* = .{
                        .root = root_name,
                        .child = child_name,
                        .uses = 0,
                        .first_token = parts.root_token,
                    };
                }
                entry.value_ptr.uses += 1;
            },
            else => {},
        }
    }

    var list: std.ArrayList(AliasCandidate) = .empty;
    defer list.deinit(self.allocator);
    var it = candidates.valueIterator();
    while (it.next()) |candidate| {
        if (candidate.uses < 5) continue;
        if (shadowed_roots.contains(candidate.root)) continue;
        if (aliased.contains(.{ .root = candidate.root, .child = candidate.child })) continue;
        if (declared.contains(candidate.child)) continue;
        list.append(self.allocator, candidate.*) catch continue;
    }
    mem.sort(AliasCandidate, list.items, {}, aliasCandidateLessThan);

    // One alias name can only bind one path. Keep the best candidate for each
    // name and drop the rest.
    var taken: std.StringHashMapUnmanaged(void) = .empty;
    defer taken.deinit(self.allocator);
    for (list.items) |candidate| {
        if (taken.contains(candidate.child)) continue;
        // ziglint-ignore: Z026 -- the name set is an optimization
        taken.put(self.allocator, candidate.child, {}) catch {};
        const context = self.allocator.print(
            "{s}.{s}\x00{s}\x00{d}",
            .{ candidate.root, candidate.child, candidate.child, candidate.uses },
        ) catch continue;
        self.trackContext(context);
        const loc = self.tokenLocation(candidate.first_token);
        self.report(loc, .Z044, context);
    }
}

fn aliasCandidateLessThan(_: void, lhs: AliasCandidate, rhs: AliasCandidate) bool {
    if (lhs.uses != rhs.uses) return lhs.uses > rhs.uses;
    const order = mem.order(u8, lhs.root, rhs.root);
    if (order != .eq) return order == .lt;
    return mem.order(u8, lhs.child, rhs.child) == .lt;
}

const TokenRange = struct {
    first: Ast.TokenIndex,
    last: Ast.TokenIndex,
};

/// Returns the token range holding a call's arguments, excluding the callee.
fn callArgsRange(self: *Linter, call: Ast.Node.Index) ?TokenRange {
    switch (self.tree.nodeTag(call)) {
        .call_one, .call_one_comma => {
            const data = self.tree.nodeData(call).node_and_opt_node;
            const arg = data[1].unwrap() orelse return null;
            return .{ .first = self.tree.firstToken(arg), .last = self.tree.lastToken(arg) };
        },
        .call, .call_comma => {
            var buf: [1]Ast.Node.Index = undefined;
            const full_call = self.tree.fullCall(&buf, call) orelse return null;
            if (full_call.ast.params.len == 0) return null;
            return .{
                .first = self.tree.firstToken(full_call.ast.params[0]),
                .last = self.tree.lastToken(full_call.ast.params[full_call.ast.params.len - 1]),
            };
        },
        else => return null,
    }
}

/// True when the candidate appears in a call argument or equality that also
/// mentions the alias by name outside the candidate. Replacing the path then
/// would make a test such as `expectEqual(alias, path)` compare the alias to
/// itself.
fn isAliasComparison(self: *Linter, candidate: Ast.Node.Index, alias_name: []const u8) bool {
    const candidate_first = self.tree.firstToken(candidate);
    const candidate_last = self.tree.lastToken(candidate);

    // A call or equality can mention the alias only if it encloses the
    // candidate, so walk the parent chain instead of the whole node table.
    var current = candidate;
    while (self.parent_map[@backingInt(current)].unwrap()) |parent| {
        switch (self.tree.nodeTag(parent)) {
            .call_one, .call_one_comma, .call, .call_comma => {
                if (self.callArgsRange(parent)) |args| {
                    if (candidate_first >= args.first and candidate_last <= args.last) {
                        if (self.rangeMentionsAlias(
                            args.first,
                            args.last,
                            candidate,
                            alias_name,
                        )) return true;
                    }
                }
            },
            .equal_equal, .bang_equal => {
                const first = self.tree.firstToken(parent);
                const last = self.tree.lastToken(parent);
                if (candidate_first >= first and candidate_last <= last) {
                    if (self.rangeMentionsAlias(first, last, candidate, alias_name)) return true;
                }
            },
            else => {},
        }
        current = parent;
    }
    return false;
}

fn rangeMentionsAlias(
    self: *Linter,
    first: Ast.TokenIndex,
    last: Ast.TokenIndex,
    candidate: Ast.Node.Index,
    alias_name: []const u8,
) bool {
    const candidate_first = self.tree.firstToken(candidate);
    const candidate_last = self.tree.lastToken(candidate);

    var token = first;
    while (token <= last) : (token += 1) {
        if (self.tree.tokenTag(token) != .identifier) continue;
        if (token >= candidate_first and token <= candidate_last) continue;
        if (tokenIs(&self.tree, token, alias_name)) return true;
    }
    return false;
}

const max_alias_path_segments = 32;

const PathStack = struct {
    items: [max_alias_path_segments][]const u8 = undefined,
    len: usize = 0,

    fn push(self: *PathStack, segment: []const u8) bool {
        if (self.len == self.items.len) return false;
        self.items[self.len] = segment;
        self.len += 1;
        return true;
    }

    fn pop(self: *PathStack) ?[]const u8 {
        if (self.len == 0) return null;
        self.len -= 1;
        return self.items[self.len];
    }
};

const PathContext = union(enum) {
    module: struct {
        module_path: []const u8,
        /// Where to resolve local names in this file. Null at module root or
        /// after crossing an import: another tree's node index is invalid here.
        scope_site: ?Ast.Node.Index = null,
        /// Container scope for an initializer inside a namespace.
        container: ?Ast.Node.Index = null,
    },
    container: struct {
        module_path: []const u8,
        node: Ast.Node.Index,
    },
};

const ResolvedPathDecl = struct {
    tree: *const Ast,
    module_path: []const u8,
    node: Ast.Node.Index,
    scope_container: ?Ast.Node.Index,
};

/// True when any prefix of the aliased path resolves to a `var`; false when
/// the path is immutable; null when an import cannot be resolved.
fn pathHasVarPrefix(self: *Linter, path_node: Ast.Node.Index) ?bool {
    const resolver = self.type_resolver orelse return null;
    const module_path = self.module_path orelse return null;

    var stack: PathStack = .{};
    if (!appendPathSegmentsReversed(&self.tree, path_node, &stack)) return false;
    var context: PathContext = .{ .module = .{
        .module_path = module_path,
        .scope_site = path_node,
    } };

    var steps: usize = 0;
    while (stack.pop()) |name| {
        steps += 1;
        if (steps > max_alias_path_segments) return null;
        const decl = self.resolvePathDecl(resolver, context, name) orelse return null;
        const var_decl = decl.tree.fullVarDecl(decl.node) orelse return null;
        if (decl.tree.tokenTag(var_decl.ast.mut_token) == .keyword_var) return true;
        const init_node = var_decl.ast.init_node.unwrap() orelse return null;
        context = self.followConstInit(resolver, decl, init_node, &stack) orelse return null;
    }
    return false;
}

fn appendPathSegmentsReversed(
    tree: *const Ast,
    node: Ast.Node.Index,
    stack: *PathStack,
) bool {
    if (identifierPathParts(tree, node)) |parts| {
        for (parts.fields[0..parts.count]) |token| {
            if (!stack.push(tokenText(tree, token))) return false;
        }
        return stack.push(tokenText(tree, parts.root_token));
    }
    if (tree.nodeTag(node) != .identifier) return false;
    return stack.push(tokenText(tree, tree.nodeMainToken(node)));
}

fn rootBindingNode(
    self: *Linter,
    root_node: Ast.Node.Index,
    use_site: Ast.Node.Index,
) ?Ast.Node.Index {
    const name = tokenText(&self.tree, self.tree.nodeMainToken(root_node));
    return self.findScopedVarDeclNode(name, use_site);
}

/// File-wide fallback when an import cannot be resolved: a write to the
/// aliased path or a prefix of it makes the alias a stale snapshot.
fn aliasPathIsWritten(
    self: *Linter,
    path_node: Ast.Node.Index,
    write_targets: []const Ast.Node.Index,
) bool {
    const candidate = identifierPathParts(&self.tree, path_node) orelse return false;
    const candidate_root = identifierPathRoot(&self.tree, path_node);
    const candidate_binding = self.rootBindingNode(
        candidate_root,
        path_node,
    ) orelse return false;
    for (write_targets) |target| {
        if (writeTargetAffectsAlias(self, target, candidate, candidate_binding)) return true;
    }
    return false;
}

fn writeTargetAffectsAlias(
    self: *Linter,
    target: Ast.Node.Index,
    candidate: PathParts,
    candidate_binding: Ast.Node.Index,
) bool {
    const write_root = identifierPathRoot(&self.tree, target);
    if (self.tree.nodeTag(write_root) != .identifier) return false;
    if (!tokenTextEql(
        &self.tree,
        self.tree.nodeMainToken(write_root),
        candidate.root_token,
    )) return false;
    const write_parts = identifierPathParts(&self.tree, target);
    const write_count = if (write_parts) |parts| parts.count else 0;
    if (write_count > candidate.count) return false;
    var depth: usize = 0;
    while (depth < write_count) : (depth += 1) {
        const write_token = write_parts.?.fields[write_count - 1 - depth];
        const candidate_token = candidate.fields[candidate.count - 1 - depth];
        if (!tokenTextEql(&self.tree, write_token, candidate_token)) return false;
    }
    const write_binding = self.rootBindingNode(write_root, target) orelse return false;
    return write_binding == candidate_binding;
}

fn resolvePathDecl(
    self: *Linter,
    resolver: *TypeResolver,
    context: PathContext,
    name: []const u8,
) ?ResolvedPathDecl {
    switch (context) {
        .module => |m| {
            if (m.scope_site) |scope_site| {
                if (self.module_path) |self_path| {
                    if (mem.eql(u8, m.module_path, self_path)) {
                        if (self.findScopedVarDeclNode(name, scope_site)) |node| {
                            return .{
                                .tree = &self.tree,
                                .module_path = m.module_path,
                                .node = node,
                                .scope_container = null,
                            };
                        }
                    }
                }
            }
            if (m.container) |container| {
                if (resolver.findContainerDecl(m.module_path, container, name)) |def| {
                    return resolvedFromDef(resolver, def, container);
                }
            }
            const def = resolver.findModuleDecl(m.module_path, name) orelse return null;
            return resolvedFromDef(resolver, def, null);
        },
        .container => |c| {
            const def = resolver.findContainerDecl(c.module_path, c.node, name) orelse return null;
            return resolvedFromDef(resolver, def, c.node);
        },
    }
}

fn resolvedFromDef(
    resolver: *TypeResolver,
    def: TypeResolver.MethodDef,
    scope_container: ?Ast.Node.Index,
) ?ResolvedPathDecl {
    const mod = resolver.graph.getModule(def.module_path) orelse return null;
    return .{
        .tree = &mod.tree,
        .module_path = mod.path,
        .node = def.node,
        .scope_container = scope_container,
    };
}

fn findScopedVarDeclNode(
    self: *Linter,
    name: []const u8,
    use_site: Ast.Node.Index,
) ?Ast.Node.Index {
    if (self.parent_map.len == 0) return null;
    const init_node = self.findTypeAliasInit(
        name,
        use_site,
        self.findEnclosingContainer(use_site),
    ) orelse return null;
    const parent = self.parent_map[@backingInt(init_node)].unwrap() orelse return null;
    return switch (self.tree.nodeTag(parent)) {
        .simple_var_decl,
        .aligned_var_decl,
        .local_var_decl,
        .global_var_decl,
        => parent,
        else => null,
    };
}

fn followConstInit(
    self: *Linter,
    resolver: *TypeResolver,
    decl: ResolvedPathDecl,
    init_node: Ast.Node.Index,
    stack: *PathStack,
) ?PathContext {
    const tree = decl.tree;
    switch (tree.nodeTag(init_node)) {
        .container_decl,
        .container_decl_trailing,
        .container_decl_two,
        .container_decl_two_trailing,
        .container_decl_arg,
        .container_decl_arg_trailing,
        .tagged_union,
        .tagged_union_trailing,
        .tagged_union_two,
        .tagged_union_two_trailing,
        .tagged_union_enum_tag,
        .tagged_union_enum_tag_trailing,
        => return .{ .container = .{
            .module_path = decl.module_path,
            .node = init_node,
        } },
        .identifier, .field_access => {
            if (!appendPathSegmentsReversed(tree, init_node, stack)) return null;
            return .{ .module = .{
                .module_path = decl.module_path,
                .scope_site = if (decl.tree == @as(*const Ast, &self.tree)) init_node else null,
                .container = decl.scope_container,
            } };
        },
        .builtin_call_two,
        .builtin_call_two_comma,
        .builtin_call,
        .builtin_call_comma,
        => {
            const canonical = resolver.resolveImportNodeModule(
                tree,
                init_node,
                decl.module_path,
            ) orelse return null;
            return .{ .module = .{
                .module_path = canonical,
                .scope_site = null,
            } };
        },
        else => return null,
    }
}

/// True when the alias path root resolves through scoped const aliases to an
/// import binding in this file. Checks the actual binding at each declaration,
/// not only the root name.
fn aliasRootedAtImport(self: *Linter, path_node: Ast.Node.Index, depth: usize) bool {
    if (depth >= max_alias_path_segments) return false;
    const root = identifierPathRoot(&self.tree, path_node);
    const parent = self.rootBindingNode(root, path_node) orelse return false;
    if (self.importPathForBinding(parent) != null) return true;
    const var_decl = self.tree.fullVarDecl(parent) orelse return false;
    if (self.tree.tokenTag(var_decl.ast.mut_token) == .keyword_var) return false;
    const init_node = var_decl.ast.init_node.unwrap() orelse return false;
    if (!isIdentifierPath(&self.tree, init_node)) return false;
    return self.aliasRootedAtImport(init_node, depth + 1);
}

fn collectAliases(self: *Linter, aliases: *std.ArrayList(Alias)) void {
    var write_targets: std.ArrayList(Ast.Node.Index) = .empty;
    defer write_targets.deinit(self.allocator);
    for (0..self.tree.nodes.len) |i| {
        const node: Ast.Node.Index = @fromBackingInt(@intCast(i));
        const tag = self.tree.nodeTag(node);
        if (isAssignmentTag(tag)) {
            const data = self.tree.nodeData(node).node_and_node;
            write_targets.append(self.allocator, data[0]) catch return;
            continue;
        }
        if (tag == .assign_destructure) {
            const destructure = self.tree.assignDestructure(node);
            for (destructure.ast.variables) |target| {
                write_targets.append(self.allocator, target) catch return;
            }
            continue;
        }
        switch (tag) {
            .simple_var_decl,
            .aligned_var_decl,
            .local_var_decl,
            .global_var_decl,
            => {},
            else => continue,
        }
        const var_decl = self.tree.fullVarDecl(node) orelse continue;
        if (!tokenIs(&self.tree, var_decl.ast.mut_token, "const")) continue;

        const init_node = var_decl.ast.init_node.unwrap() orelse continue;
        if (identifierPathParts(&self.tree, init_node) == null) continue;

        const name = tokenText(&self.tree, var_decl.ast.mut_token + 1);
        if (mem.eql(u8, name, "_")) continue;

        aliases.append(self.allocator, .{ .name = name, .rhs_node = init_node }) catch return;
    }

    // Only aliases rooted at an import can stand in for a qualified use.
    // `const testing = std.testing;` is one; `const start_len = list.items.len;`
    // is a snapshot of a runtime value, and replacing a later `list.items.len`
    // with it would silently change the program.
    var keep: usize = 0;
    for (aliases.items) |alias| {
        if (!self.aliasRootedAtImport(alias.rhs_node, 0)) continue;
        if (self.pathHasVarPrefix(alias.rhs_node)) |mutable| {
            if (mutable) continue;
        } else if (self.aliasPathIsWritten(alias.rhs_node, write_targets.items)) {
            continue;
        }
        aliases.items[keep] = alias;
        keep += 1;
    }
    aliases.items.len = keep;
}

fn findMatchingAlias(self: *Linter, aliases: []const Alias, node: Ast.Node.Index) ?Alias {
    for (aliases) |alias| {
        if (!pathsEqual(&self.tree, node, alias.rhs_node)) continue;

        // The alias and its path root must both resolve to the declarations
        // that were in scope where the alias was declared.
        const alias_init = self.findTypeAliasInit(
            alias.name,
            node,
            self.findEnclosingContainer(node),
        ) orelse continue;
        if (alias_init != alias.rhs_node) continue;
        const root = identifierPathRoot(&self.tree, node);
        const root_name = self.tree.tokenSlice(self.tree.nodeMainToken(root));
        const use_root = self.findTypeAliasInit(
            root_name,
            node,
            self.findEnclosingContainer(node),
        ) orelse continue;
        const alias_root = self.findTypeAliasInit(
            root_name,
            alias.rhs_node,
            self.findEnclosingContainer(alias.rhs_node),
        ) orelse continue;
        if (use_root != alias_root) continue;
        return alias;
    }
    return null;
}

/// Compares two identifier paths by name, ignoring whitespace and comments.
fn pathsEqual(tree: *const Ast, a: Ast.Node.Index, b: Ast.Node.Index) bool {
    const a_tag = tree.nodeTag(a);
    if (a_tag != tree.nodeTag(b)) return false;

    return switch (a_tag) {
        .identifier => tokenTextEql(
            tree,
            tree.nodeMainToken(a),
            tree.nodeMainToken(b),
        ),
        .field_access => blk: {
            const a_data = tree.nodeData(a).node_and_token;
            const b_data = tree.nodeData(b).node_and_token;
            if (!tokenTextEql(tree, a_data[1], b_data[1])) break :blk false;
            break :blk pathsEqual(tree, a_data[0], b_data[0]);
        },
        else => false,
    };
}

fn identifierPathRoot(tree: *const Ast, node: Ast.Node.Index) Ast.Node.Index {
    var current = node;
    while (tree.nodeTag(current) == .field_access) {
        current = tree.nodeData(current).node_and_token[0];
    }
    return current;
}

/// Returns true when every node in the expression is an identifier or a field
/// access on one, i.e. the expression names an existing declaration.
fn isIdentifierPath(tree: *const Ast, node: Ast.Node.Index) bool {
    var current = node;
    while (true) {
        switch (tree.nodeTag(current)) {
            .identifier => return true,
            .field_access => current = tree.nodeData(current).node_and_token[0],
            else => return false,
        }
    }
}

fn buildParentMap(self: *Linter) void {
    self.parent_map = self.allocator.alloc(
        Ast.Node.OptionalIndex,
        self.tree.nodes.len,
    ) catch return;
    @memset(self.parent_map, .none);

    for (0..self.tree.nodes.len) |i| {
        const node: Ast.Node.Index = @fromBackingInt(@intCast(i));

        // Handle nodes with potentially many children directly
        const tag = self.tree.nodeTag(node);
        switch (tag) {
            .block, .block_semicolon => {
                var buf: [2]Ast.Node.Index = undefined;
                const stmts = self.tree.blockStatements(&buf, node) orelse continue;
                for (stmts) |stmt| {
                    self.parent_map[@backingInt(stmt)] = node.toOptional();
                }
                continue;
            },
            .container_decl,
            .container_decl_trailing,
            .container_decl_two,
            .container_decl_two_trailing,
            .container_decl_arg,
            .container_decl_arg_trailing,
            .tagged_union,
            .tagged_union_trailing,
            .tagged_union_two,
            .tagged_union_two_trailing,
            .tagged_union_enum_tag,
            .tagged_union_enum_tag_trailing,
            => {
                var buf: [2]Ast.Node.Index = undefined;
                const container = self.tree.fullContainerDecl(&buf, node) orelse continue;
                for (container.ast.members) |member| {
                    self.parent_map[@backingInt(member)] = node.toOptional();
                }
                continue;
            },
            .@"return" => {
                // Traversal does not descend into return expressions, but the
                // expression still belongs to the return. Rules ask for this
                // parent to tell a returned value from a bound one.
                if (self.tree.nodeData(node).opt_node.unwrap()) |expr| {
                    self.parent_map[@backingInt(expr)] = node.toOptional();
                }
                continue;
            },
            .@"comptime", .bool_not, .negation, .bit_not, .negation_wrap, .address_of, .deref => {
                self.parent_map[@backingInt(self.tree.nodeData(node).node)] = node.toOptional();
                continue;
            },
            .grouped_expression, .unwrap_optional => {
                const data = self.tree.nodeData(node).node_and_token;
                self.parent_map[@backingInt(data[0])] = node.toOptional();
                continue;
            },
            // A call carries one child per argument, and the count is the
            // source's, not ours. It is handled here so nothing truncates.
            .call, .call_comma => {
                var buf: [1]Ast.Node.Index = undefined;
                const call = self.tree.fullCall(&buf, node) orelse continue;
                self.parent_map[@backingInt(call.ast.fn_expr)] = node.toOptional();
                for (call.ast.params) |param| {
                    self.parent_map[@backingInt(param)] = node.toOptional();
                }
                continue;
            },
            .array_init_one,
            .array_init_one_comma,
            .array_init_dot_two,
            .array_init_dot_two_comma,
            .array_init_dot,
            .array_init_dot_comma,
            .array_init,
            .array_init_comma,
            => {
                var buf: [2]Ast.Node.Index = undefined;
                const array_init = self.tree.fullArrayInit(&buf, node) orelse continue;
                if (array_init.ast.type_expr.unwrap()) |type_expr| {
                    self.parent_map[@backingInt(type_expr)] = node.toOptional();
                }
                for (array_init.ast.elements) |element| {
                    self.parent_map[@backingInt(element)] = node.toOptional();
                }
                continue;
            },
            .struct_init_one,
            .struct_init_one_comma,
            .struct_init_dot_two,
            .struct_init_dot_two_comma,
            .struct_init_dot,
            .struct_init_dot_comma,
            .struct_init,
            .struct_init_comma,
            => {
                var buf: [2]Ast.Node.Index = undefined;
                const struct_init = self.tree.fullStructInit(&buf, node) orelse continue;
                if (struct_init.ast.type_expr.unwrap()) |type_expr| {
                    self.parent_map[@backingInt(type_expr)] = node.toOptional();
                }
                for (struct_init.ast.fields) |field| {
                    self.parent_map[@backingInt(field)] = node.toOptional();
                }
                continue;
            },
            .assign_destructure => {
                const destructure = self.tree.assignDestructure(node);
                self.parent_map[@backingInt(destructure.ast.value_expr)] = node.toOptional();
                for (destructure.ast.variables) |target| {
                    self.parent_map[@backingInt(target)] = node.toOptional();
                }
                continue;
            },
            .@"switch", .switch_comma => {
                const full_switch = self.tree.fullSwitch(node) orelse continue;
                self.parent_map[@backingInt(full_switch.ast.condition)] = node.toOptional();
                for (full_switch.ast.cases) |case| {
                    self.parent_map[@backingInt(case)] = node.toOptional();
                }
                continue;
            },
            .switch_case_one, .switch_case_inline_one, .switch_case, .switch_case_inline => {
                const case = self.tree.fullSwitchCase(node) orelse continue;
                for (case.ast.values) |value| {
                    self.parent_map[@backingInt(value)] = node.toOptional();
                }
                self.parent_map[@backingInt(case.ast.target_expr)] = node.toOptional();
                continue;
            },
            else => {},
        }

        // Use ChildList for nodes with bounded children
        const children = self.getNodeChildren(node);
        for (children.slice()) |child| {
            self.parent_map[@backingInt(child)] = node.toOptional();
        }
    }
}

/// Children of one node, for the tags whose count comes from the grammar and
/// not from the source. Every tag left in `getNodeChildren` has eight or fewer,
/// so the overflow is an assertion: a tag with an unbounded count handled here
/// would drop children without saying so, and the parent map and the walk would
/// both lose them.
const ChildList = struct {
    items: [8]Ast.Node.Index = undefined,
    len: usize = 0,

    fn append(self: *ChildList, item: Ast.Node.Index) void {
        assert(self.len < self.items.len);
        self.items[self.len] = item;
        self.len += 1;
    }

    fn slice(self: *const ChildList) []const Ast.Node.Index {
        return self.items[0..self.len];
    }
};

fn getNodeChildren(self: *Linter, node: Ast.Node.Index) ChildList {
    var children: ChildList = .{};
    const tag = self.tree.nodeTag(node);

    switch (tag) {
        // fn_decl: node_and_node = [fn_proto, body]
        .fn_decl => {
            const pair = self.tree.nodeData(node).node_and_node;
            children.append(pair[0]);
            children.append(pair[1]);
        },

        // test_decl: opt_token_and_node = [name_token, block]
        .test_decl => {
            const data = self.tree.nodeData(node).opt_token_and_node;
            children.append(data[1]);
        },

        // Var decl types - use fullVarDecl for safe access
        .simple_var_decl, .aligned_var_decl, .local_var_decl, .global_var_decl => {
            const var_decl = self.tree.fullVarDecl(node) orelse return children;
            if (var_decl.ast.type_node.unwrap()) |n| children.append(n);
            if (var_decl.ast.init_node.unwrap()) |n| children.append(n);
        },

        .container_field_init, .container_field_align, .container_field => {
            const field = self.tree.fullContainerField(node) orelse return children;
            if (field.ast.type_expr.unwrap()) |n| children.append(n);
            if (field.ast.align_expr.unwrap()) |n| children.append(n);
            if (field.ast.value_expr.unwrap()) |n| children.append(n);
        },

        .@"break", .@"continue" => {
            const data = self.tree.nodeData(node).opt_token_and_opt_node;
            if (data[1].unwrap()) |n| children.append(n);
        },

        // Builtin calls - opt_node_and_opt_node
        .builtin_call_two, .builtin_call_two_comma => {
            const data = self.tree.nodeData(node).opt_node_and_opt_node;
            if (data[0].unwrap()) |n| children.append(n);
            if (data[1].unwrap()) |n| children.append(n);
        },

        // Blocks, containers, and calls have one child per statement, member,
        // or argument, and that count is the source's. The callers below reach
        // their children directly instead of through this eight-slot list.

        .block_two, .block_two_semicolon => {
            const data = self.tree.nodeData(node).opt_node_and_opt_node;
            if (data[0].unwrap()) |n| children.append(n);
            if (data[1].unwrap()) |n| children.append(n);
        },

        // If expressions
        .if_simple, .@"if" => {
            const full_if = self.tree.fullIf(node) orelse return children;
            children.append(full_if.ast.cond_expr);
            children.append(full_if.ast.then_expr);
            if (full_if.ast.else_expr.unwrap()) |n| children.append(n);
        },

        // While loops
        .while_simple, .while_cont, .@"while" => {
            const full_while = self.tree.fullWhile(node) orelse return children;
            children.append(full_while.ast.cond_expr);
            children.append(full_while.ast.then_expr);
            if (full_while.ast.else_expr.unwrap()) |n| children.append(n);
        },

        // For loops
        .for_simple, .@"for" => {
            const full_for = self.tree.fullFor(node) orelse return children;
            children.append(full_for.ast.then_expr);
            if (full_for.ast.else_expr.unwrap()) |n| children.append(n);
        },

        .@"defer" => {
            children.append(self.tree.nodeData(node).node);
        },

        // errdefer: node = [expr]. Zig 0.17 dropped the `|err|` capture, so
        // the payload is the expression alone.
        .@"errdefer" => {
            children.append(self.tree.nodeData(node).node);
        },

        // field_access: node_and_token = [lhs, field_token]
        .field_access => {
            const data = self.tree.nodeData(node).node_and_token;
            children.append(data[0]);
        },

        // assign and compound assignment: node_and_node = [lhs, rhs]
        .assign,
        .assign_mul,
        .assign_div,
        .assign_mod,
        .assign_add,
        .assign_sub,
        .assign_shl,
        .assign_shl_sat,
        .assign_shr,
        .assign_bit_and,
        .assign_bit_xor,
        .assign_bit_or,
        .assign_mul_wrap,
        .assign_add_wrap,
        .assign_sub_wrap,
        .assign_mul_sat,
        .assign_add_sat,
        .assign_sub_sat,
        => {
            const data = self.tree.nodeData(node).node_and_node;
            children.append(data[0]);
            children.append(data[1]);
        },

        // call_one: node_and_opt_node = [callee, arg]
        .call_one, .call_one_comma => {
            const data = self.tree.nodeData(node).node_and_opt_node;
            children.append(data[0]);
            if (data[1].unwrap()) |arg| children.append(arg);
        },

        // try: node = [inner_expr]
        .@"try" => {
            children.append(self.tree.nodeData(node).node);
        },

        // catch: node_and_node = [lhs, rhs]
        .@"catch" => {
            const data = self.tree.nodeData(node).node_and_node;
            children.append(data[0]); // The expression being caught
            children.append(data[1]); // The catch body
        },

        // Binary operators: node_and_node = [lhs, rhs]. Leaving these out
        // broke the parent chain, and with it every walk from a use site to
        // its enclosing function: `b.lazyDependency(...) orelse return` lost
        // the receiver, so the deprecation check had nothing to resolve.
        .@"orelse",
        .equal_equal,
        .bang_equal,
        .less_than,
        .greater_than,
        .less_or_equal,
        .greater_or_equal,
        .bool_and,
        .bool_or,
        .bit_and,
        .bit_xor,
        .bit_or,
        .div,
        .mod,
        .mul_wrap,
        .mul_sat,
        .add,
        .sub,
        .add_wrap,
        .sub_wrap,
        .add_sat,
        .sub_sat,
        .shl,
        .shl_sat,
        .shr,
        .array_cat,
        .slice_open,
        .array_access,
        .error_union,
        => {
            const data = self.tree.nodeData(node).node_and_node;
            children.append(data[0]);
            children.append(data[1]);
        },

        else => {},
    }

    return children;
}

fn checkThisBuiltin(self: *Linter) void {
    if (!self.config.isRuleEnabled(.Z019) and !self.config.isRuleEnabled(.Z020) and
        !self.config.isRuleEnabled(.Z021) and !self.config.isRuleEnabled(.Z022)) return;
    for (0..self.tree.nodes.len) |i| {
        const node: Ast.Node.Index = @fromBackingInt(@intCast(i));
        const tag = self.tree.nodeTag(node);

        // Look for @This() calls
        if (tag != .builtin_call_two and tag != .builtin_call_two_comma) continue;
        const main_token = self.tree.nodeMainToken(node);
        if (!tokenIs(&self.tree, main_token, "@This")) continue;

        // Found @This() - check if it's valid
        const loc = self.tokenLocation(main_token);

        // Check 1: Is it in the form `const X = @This();`?
        const parent = self.parent_map[@backingInt(node)].unwrap() orelse {
            // Z020: inline @This()
            self.report(loc, .Z020, self.findEnclosingStructName(node) orelse "");
            continue;
        };

        const parent_tag = self.tree.nodeTag(parent);

        // Allow @This() as a function argument (e.g., testing.refAllDecls(@This()))
        if (parent_tag == .call_one or parent_tag == .call_one_comma or
            parent_tag == .call or parent_tag == .call_comma)
        {
            continue;
        }

        const const_decl_info: ?struct { name: []const u8 } = switch (parent_tag) {
            .simple_var_decl, .aligned_var_decl, .local_var_decl, .global_var_decl => blk: {
                const var_decl = self.tree.fullVarDecl(parent) orelse break :blk null;
                const mut_token = self.tree.tokenSlice(var_decl.ast.mut_token);
                const init_node = var_decl.ast.init_node.unwrap() orelse break :blk null;
                if (!mem.eql(u8, mut_token, "const") or init_node != node) break :blk null;
                const name_token = var_decl.ast.mut_token + 1;
                break :blk .{ .name = self.tree.tokenSlice(name_token) };
            },
            else => null,
        };

        if (const_decl_info == null) {
            // Z020: inline @This()
            self.report(loc, .Z020, self.findEnclosingStructName(node) orelse "");
            continue;
        }

        const alias_name = const_decl_info.?.name;

        // Check 2: Is the enclosing struct anonymous?
        const struct_name = self.findEnclosingStructName(node);
        if (struct_name) |name| {
            // Z019: @This() in named struct
            self.report(loc, .Z019, name);
            continue;
        }

        // Check 3: If at file level, alias should match filename or be Self
        if (self.isAtFileLevel(node)) {
            const basename = Io.Dir.path.basename(self.path);
            const expected = if (mem.endsWith(u8, basename, ".zig"))
                basename[0 .. basename.len - 4]
            else
                basename;

            // Allow "Self" or the filename (case-insensitive)
            const is_self = mem.eql(u8, alias_name, "Self");
            const matches_filename = ascii.eqlIgnoreCase(alias_name, expected);
            if (!is_self and !matches_filename) {
                // Z021: alias doesn't match filename or Self (only for file-as-struct)
                if (self.hasTopLevelFields()) {
                    const context = self.allocator.alloc(
                        u8,
                        alias_name.len + 1 + expected.len,
                    ) catch continue;
                    @memcpy(context[0..alias_name.len], alias_name);
                    context[alias_name.len] = 0;
                    @memcpy(context[alias_name.len + 1 ..], expected);
                    self.trackContext(context);
                    self.report(loc, .Z021, context);
                }
            }
        } else {
            // Check 4: In anonymous/local struct, alias must be "Self"
            if (!mem.eql(u8, alias_name, "Self")) {
                self.report(loc, .Z022, alias_name);
            }
        }
    }
}

fn checkInlineImports(self: *Linter) void {
    if (!self.config.isRuleEnabled(.Z028)) return;

    for (0..self.tree.nodes.len) |i| {
        const node: Ast.Node.Index = @fromBackingInt(@intCast(i));
        const tag = self.tree.nodeTag(node);

        // Look for @import() calls
        if (tag != .builtin_call_two and tag != .builtin_call_two_comma) continue;
        const main_token = self.tree.nodeMainToken(node);
        const builtin_name = self.tree.tokenSlice(main_token);
        if (!mem.eql(u8, builtin_name, "@import")) continue;

        // Walk up through field_access chain to find var decl
        // e.g., `const Rule = @import("rules.zig").Rule;`
        var current = node;
        while (true) {
            const parent = self.parent_map[@backingInt(current)].unwrap() orelse {
                const loc = self.tokenLocation(main_token);
                self.report(loc, .Z028, "");
                break;
            };

            const parent_tag = self.tree.nodeTag(parent);
            switch (parent_tag) {
                .field_access => {
                    // Continue walking up through field access chain
                    current = parent;
                    continue;
                },
                .call_one, .call_one_comma, .call, .call_comma => {
                    // Continue walking up only when the chain is the callee being
                    // called, e.g. `const log = @import("log.zig").scoped(.mod);`.
                    // When the import chain is an argument (`foo(@import("x").y)`)
                    // the callee is unrelated, so the import stays inline.
                    var call_buf: [1]Ast.Node.Index = undefined;
                    const call = self.tree.fullCall(&call_buf, parent) orelse {
                        const loc = self.tokenLocation(main_token);
                        self.report(loc, .Z028, "");
                        break;
                    };
                    if (call.ast.fn_expr != current) {
                        const loc = self.tokenLocation(main_token);
                        self.report(loc, .Z028, "");
                        break;
                    }
                    current = parent;
                    continue;
                },
                .simple_var_decl, .aligned_var_decl, .local_var_decl, .global_var_decl => {
                    const var_decl = self.tree.fullVarDecl(parent) orelse {
                        const loc = self.tokenLocation(main_token);
                        self.report(loc, .Z028, "");
                        break;
                    };
                    const mut_token = self.tree.tokenSlice(var_decl.ast.mut_token);
                    const init_node = var_decl.ast.init_node.unwrap() orelse {
                        const loc = self.tokenLocation(main_token);
                        self.report(loc, .Z028, "");
                        break;
                    };
                    // Must be `const` and the init must be our current node (or an ancestor)
                    if (!mem.eql(u8, mut_token, "const") or init_node != current) {
                        const loc = self.tokenLocation(main_token);
                        self.report(loc, .Z028, "");
                        break;
                    }
                    // Check that the var decl is at file level (not inside a function)
                    // Allow imports in test blocks
                    if (!self.isAtFileLevel(parent) and !self.isInTestBlock(parent)) {
                        const loc = self.tokenLocation(main_token);
                        self.report(loc, .Z028, "");
                    }
                    break;
                },
                .assign => {
                    // Allow `_ = @import(...)` pattern for pulling in tests
                    const data = self.tree.nodeData(parent).node_and_node;
                    const lhs = data[0];
                    if (self.tree.nodeTag(lhs) == .identifier) {
                        const lhs_name = self.tree.tokenSlice(self.tree.nodeMainToken(lhs));
                        if (mem.eql(u8, lhs_name, "_")) {
                            // Discard imports are only used to pull declarations
                            // into a test build.
                            if (self.isInTestBlock(parent)) break;
                        }
                    }
                    const loc = self.tokenLocation(main_token);
                    self.report(loc, .Z028, "");
                    break;
                },
                else => {
                    const loc = self.tokenLocation(main_token);
                    self.report(loc, .Z028, "");
                    break;
                },
            }
        }
    }
}

fn hasTopLevelFields(self: *Linter) bool {
    for (self.tree.rootDecls()) |node| {
        const tag = self.tree.nodeTag(node);
        switch (tag) {
            .container_field_init, .container_field_align, .container_field => return true,
            else => {},
        }
    }
    return false;
}

fn isAtFileLevel(self: *Linter, start_node: Ast.Node.Index) bool {
    var current = start_node;

    while (true) {
        const parent_opt = self.parent_map[@backingInt(current)];
        const parent = parent_opt.unwrap() orelse return true; // No parent = root level
        const parent_tag = self.tree.nodeTag(parent);

        // If we hit a container, fn, or test, we're not at file level
        switch (parent_tag) {
            .container_decl,
            .container_decl_trailing,
            .container_decl_two,
            .container_decl_two_trailing,
            .container_decl_arg,
            .container_decl_arg_trailing,
            .tagged_union,
            .tagged_union_trailing,
            .tagged_union_two,
            .tagged_union_two_trailing,
            .tagged_union_enum_tag,
            .tagged_union_enum_tag_trailing,
            .fn_decl,
            .test_decl,
            => return false,
            else => {},
        }

        current = parent;
    }
}

fn isInTestBlock(self: *Linter, start_node: Ast.Node.Index) bool {
    var current = start_node;

    while (true) {
        const parent_opt = self.parent_map[@backingInt(current)];
        const parent = parent_opt.unwrap() orelse return false;
        const parent_tag = self.tree.nodeTag(parent);

        if (parent_tag == .test_decl) return true;
        if (parent_tag == .fn_decl) return false; // Functions block test scope

        current = parent;
    }
}

fn findEnclosingStructName(self: *Linter, start_node: Ast.Node.Index) ?[]const u8 {
    var current = start_node;
    var enclosing_container: ?Ast.Node.Index = null;

    // First pass: find the enclosing container
    while (true) {
        const parent_opt = self.parent_map[@backingInt(current)];
        const parent = parent_opt.unwrap() orelse break;
        const parent_tag = self.tree.nodeTag(parent);

        const is_container = switch (parent_tag) {
            .container_decl,
            .container_decl_trailing,
            .container_decl_two,
            .container_decl_two_trailing,
            .container_decl_arg,
            .container_decl_arg_trailing,
            .tagged_union,
            .tagged_union_trailing,
            .tagged_union_two,
            .tagged_union_two_trailing,
            .tagged_union_enum_tag,
            .tagged_union_enum_tag_trailing,
            => true,
            else => false,
        };

        if (is_container) {
            enclosing_container = parent;
            break;
        }

        current = parent;
    }

    const container = enclosing_container orelse
        return self.findContainingTopLevelStructName(start_node);

    // Second pass: check if container is inside a function/test block
    // If so, the struct name isn't accessible from inside, so @This() is valid
    current = container;
    while (true) {
        const parent_opt = self.parent_map[@backingInt(current)];
        const parent = parent_opt.unwrap() orelse break;
        const parent_tag = self.tree.nodeTag(parent);

        if (parent_tag == .fn_decl or parent_tag == .test_decl) {
            return null; // Local struct - name not accessible
        }

        current = parent;
    }

    // Container is at module level - check if it's named
    const container_parent_opt = self.parent_map[@backingInt(container)];
    const container_parent = container_parent_opt.unwrap() orelse return null;
    const container_parent_tag = self.tree.nodeTag(container_parent);

    return switch (container_parent_tag) {
        .simple_var_decl, .aligned_var_decl, .local_var_decl, .global_var_decl => blk: {
            const var_decl = self.tree.fullVarDecl(container_parent) orelse break :blk null;
            const name_token = var_decl.ast.mut_token + 1;
            break :blk self.tree.tokenSlice(name_token);
        },
        else => null, // Anonymous (returned, passed as arg, etc.)
    };
}

fn findContainingTopLevelStructName(self: *Linter, node: Ast.Node.Index) ?[]const u8 {
    const node_token = self.tree.nodeMainToken(node);
    if (self.module_decl_index) |idx| {
        const scope = idx.enclosingRootScope(node_token) orelse return null;
        const var_decl = self.tree.fullVarDecl(scope.node) orelse return null;
        const init_node = var_decl.ast.init_node.unwrap() orelse return null;
        var buf: [2]Ast.Node.Index = undefined;
        _ = self.tree.fullContainerDecl(&buf, init_node) orelse return null;
        return self.tree.tokenSlice(var_decl.ast.mut_token + 1);
    }
    for (self.tree.rootDecls()) |decl| {
        const var_decl = self.tree.fullVarDecl(decl) orelse continue;
        const init_node = var_decl.ast.init_node.unwrap() orelse continue;
        var buf: [2]Ast.Node.Index = undefined;
        _ = self.tree.fullContainerDecl(&buf, init_node) orelse continue;
        if (node_token < self.tree.firstToken(init_node) or
            node_token > self.tree.lastToken(init_node)) continue;
        return self.tree.tokenSlice(var_decl.ast.mut_token + 1);
    }
    return null;
}

/// Find the enclosing container (struct/union/enum) for a given node
fn findEnclosingContainer(self: *Linter, start_node: Ast.Node.Index) Ast.Node.OptionalIndex {
    var current = start_node;

    while (true) {
        const parent_opt = self.parent_map[@backingInt(current)];
        const parent = parent_opt.unwrap() orelse return .none;
        const parent_tag = self.tree.nodeTag(parent);

        const is_container = switch (parent_tag) {
            .container_decl,
            .container_decl_trailing,
            .container_decl_two,
            .container_decl_two_trailing,
            .container_decl_arg,
            .container_decl_arg_trailing,
            .tagged_union,
            .tagged_union_trailing,
            .tagged_union_two,
            .tagged_union_two_trailing,
            .tagged_union_enum_tag,
            .tagged_union_enum_tag_trailing,
            => true,
            else => false,
        };

        if (is_container) {
            return parent.toOptional();
        }

        current = parent;
    }
}

fn checkFileAsStruct(self: *Linter) void {
    const basename = Io.Dir.path.basename(self.path);
    const name = if (mem.endsWith(u8, basename, ".zig"))
        basename[0 .. basename.len - 4]
    else
        basename;

    // A file with top-level fields is a struct type, and a struct type is
    // PascalCase. A file without fields is a namespace, so its name is
    // lowercase. The name must agree with the shape either way.
    const has_fields = self.hasTopLevelFields();
    const pascal = isPascalCase(name);
    const loc: Ast.Location = .{ .line = 0, .column = 0, .line_start = 0, .line_end = 0 };
    if (has_fields and !pascal) {
        self.report(loc, .Z009, basename);
    } else if (!has_fields and pascal) {
        self.report(loc, .Z040, basename);
    }
}

fn buildPublicTypesMap(self: *Linter) void {
    for (self.tree.rootDecls()) |node| {
        const tag = self.tree.nodeTag(node);
        switch (tag) {
            .simple_var_decl, .aligned_var_decl, .local_var_decl, .global_var_decl => {
                const var_decl = self.tree.fullVarDecl(node) orelse continue;
                const name_token = var_decl.ast.mut_token + 1;
                const name = self.tree.tokenSlice(name_token);

                // Track imported types (field access ending in PascalCase, e.g., std.mem.Allocator)
                if (self.isImportedType(var_decl)) {
                    self.track(&self.imported_types, name);
                    continue;
                }

                if (!self.isPublicDecl(node)) continue;
                if (!self.isTypeDecl(var_decl)) continue;

                self.track(&self.public_types, name);
            },
            else => {},
        }
    }
}

fn isImportedType(self: *Linter, var_decl: Ast.full.VarDecl) bool {
    const init_node = var_decl.ast.init_node.unwrap() orelse return false;

    // `Outer.Inner` rooted at a container declared in this file is a local
    // type, not an import. The resolver reports the path as a std_type and
    // the syntactic fallback sees a PascalCase field, so without this every
    // nested local type read as imported.
    if (self.fieldAccessRootsAtLocalContainer(init_node)) return false;

    // Use type resolver if available. Unresolved is not a negative answer:
    // the module graph resolves only std, builtin, and relative .zig
    // imports, so build-declared module names (@import("runtime")) and
    // unresolvable chains answer unknown — the syntactic check below must
    // still run for those.
    if (self.type_resolver) |resolver| {
        if (self.module_path) |mod_path| {
            const type_info = resolver.typeOf(mod_path, init_node);
            switch (type_info) {
                .type_type, .std_type => return true,
                // A user type is only an import when it lives in another
                // module. A local container decl resolves to a user_type
                // whose module_path is this file; calling that an import hid
                // every local alias to a private type from Z012.
                .user_type => |user| {
                    if (!mem.eql(u8, user.module_path, mod_path)) return true;
                },
                else => {},
            }
        }
    }

    // Fallback: check if it's a field access ending in PascalCase
    const tag = self.tree.nodeTag(init_node);
    return switch (tag) {
        .field_access => blk: {
            const data = self.tree.nodeData(init_node).node_and_token;
            const field_name = self.tree.tokenSlice(data[1]);
            break :blk isPascalCase(field_name);
        },
        else => false,
    };
}

fn isPublicDecl(self: *Linter, node: Ast.Node.Index) bool {
    const main_token = self.tree.nodeMainToken(node);
    if (main_token == 0) return false;
    // Modifiers can sit between `pub` and the declaration token. Walk back
    // through them so `pub inline fn` is recognized as public.
    var token = main_token - 1;
    while (true) {
        const slice = self.tree.tokenSlice(token);
        if (mem.eql(u8, slice, "pub")) return true;
        if (!isDeclModifier(slice)) return false;
        if (token == 0) return false;
        token -= 1;
    }
}

fn isDeclModifier(slice: []const u8) bool {
    return mem.eql(u8, slice, "inline") or
        mem.eql(u8, slice, "noinline") or
        mem.eql(u8, slice, "extern") or
        mem.eql(u8, slice, "export") or
        mem.eql(u8, slice, "threadlocal") or
        mem.eql(u8, slice, "comptime");
}

fn isExportedDecl(self: *Linter, node: Ast.Node.Index) bool {
    const main_token = self.tree.nodeMainToken(node);
    if (main_token == 0) return false;
    return mem.eql(u8, self.tree.tokenSlice(main_token - 1), "export");
}

fn isContainerScopedDecl(self: *Linter, node: Ast.Node.Index) bool {
    const parent = self.parent_map[@backingInt(node)].unwrap() orelse return true;
    return switch (self.tree.nodeTag(parent)) {
        .container_decl,
        .container_decl_trailing,
        .container_decl_two,
        .container_decl_two_trailing,
        .container_decl_arg,
        .container_decl_arg_trailing,
        .tagged_union,
        .tagged_union_trailing,
        .tagged_union_two,
        .tagged_union_two_trailing,
        .tagged_union_enum_tag,
        .tagged_union_enum_tag_trailing,
        => true,
        else => false,
    };
}

fn isTypeDecl(self: *Linter, var_decl: Ast.full.VarDecl) bool {
    const init_node = var_decl.ast.init_node.unwrap() orelse return false;
    return self.isTypeExpression(init_node);
}

fn isTypeExpression(self: *Linter, node: Ast.Node.Index) bool {
    const tag = self.tree.nodeTag(node);
    return switch (tag) {
        // Container types (struct, enum, union)
        .container_decl,
        .container_decl_trailing,
        .container_decl_two,
        .container_decl_two_trailing,
        .container_decl_arg,
        .container_decl_arg_trailing,
        .tagged_union,
        .tagged_union_trailing,
        .tagged_union_two,
        .tagged_union_two_trailing,
        .tagged_union_enum_tag,
        .tagged_union_enum_tag_trailing,
        => true,
        // Pointer types (e.g., *anyopaque, *T)
        .ptr_type_aligned,
        .ptr_type_sentinel,
        .ptr_type,
        .ptr_type_bit_range,
        => true,
        // Optional types (e.g., ?T)
        .optional_type => true,
        // Array types (e.g., [N]T)
        .array_type,
        .array_type_sentinel,
        => true,
        // Error union types (e.g., E!T)
        .error_union => true,
        // Error set declarations (e.g., error{A, B})
        .error_set_decl => true,
        // Error set merges (e.g., `frame.EncodeError || error{ Unexpected }`).
        // The parser emits merge_error_sets for every `||` between expressions,
        // including runtime booleans, so both operands must themselves be type
        // expressions to keep values out of public_types.
        .merge_error_sets => blk: {
            const data = self.tree.nodeData(node).node_and_node;
            break :blk self.isTypeExpression(data[0]) and self.isTypeExpression(data[1]);
        },
        // Function types
        .fn_proto,
        .fn_proto_multi,
        .fn_proto_one,
        .fn_proto_simple,
        => true,
        // Builtin type constructors
        .builtin_call_two, .builtin_call_two_comma, .builtin_call, .builtin_call_comma => blk: {
            const token = self.tree.tokenSlice(self.tree.nodeMainToken(node));
            break :blk TypeResolver.isTypeReturningBuiltin(token);
        },
        // Identifier referencing another type (type alias)
        .identifier => blk: {
            const name = self.tree.tokenSlice(self.tree.nodeMainToken(node));
            break :blk isPascalCase(name) or isBuiltinType(name);
        },
        // Labeled blocks (comptime type construction, e.g., `key: { break :key @Type(...); }`)
        .block_two, .block_two_semicolon, .block, .block_semicolon => true,
        // Switch expressions (comptime type selection, e.g.,
        // `switch (os) { .linux => T1, else => T2 }`)
        .@"switch", .switch_comma => true,
        // If expressions (comptime type selection)
        .@"if", .if_simple => true,
        // Generic type instantiation (e.g., ArrayList(T), HashMap(K, V))
        .call_one, .call_one_comma, .call, .call_comma => true,
        // Field access (e.g., std.AutoHashMapUnmanaged)
        .field_access => blk: {
            const data = self.tree.nodeData(node).node_and_token;
            const field_name = self.tree.tokenSlice(data[1]);
            break :blk isPascalCase(field_name);
        },
        else => false,
    };
}

fn isPrivateTypeRef(
    self: *Linter,
    name: []const u8,
    use_site: Ast.Node.Index,
    enclosing_container: Ast.Node.OptionalIndex,
) bool {
    if (self.isCallerNameableType(name, enclosing_container)) return false;
    // Zig aliases are transparent, so an alias that reduces to something the
    // caller can spell without the alias exposes no private type, whatever
    // its `pub` status: `const Code = u40` gives them nothing `u40` does not.
    return !self.aliasesCallerSpellable(name, use_site, enclosing_container, 0);
}

/// True when an outside caller can name this type without the alias in the
/// signature: it is a primitive, it is declared `pub` where it lives, or it
/// comes from another module.
fn isCallerNameableType(
    self: *Linter,
    name: []const u8,
    enclosing_container: Ast.Node.OptionalIndex,
) bool {
    if (!isPascalCase(name)) return true;
    if (isBuiltinType(name)) return true;
    if (self.public_types.contains(name)) return true;
    if (self.imported_types.contains(name)) return true;
    // Don't flag Self type (type matching filename for file-as-struct pattern)
    if (self.isSelfType(name)) return true;
    // A type pub in any enclosing container is nameable alongside this
    // function, and so is an enclosing container itself: self-referencing
    // methods like `fn send(self: *Connection)` are not private exposures.
    var container_opt = enclosing_container;
    while (container_opt.unwrap()) |container| {
        if (self.containerOwnName(container)) |own| {
            if (mem.eql(u8, own, name)) return true;
        }
        if (self.isThisAliasInContainer(name, container)) return true;
        if (self.isPublicInContainer(name, container.toOptional())) return true;
        container_opt = self.findEnclosingContainer(container);
    }
    return false;
}

/// True when `name` resolves to a declaration whose initializer is spelled
/// only with types an outside caller can name, directly or through other
/// aliases.
fn aliasesCallerSpellable(
    self: *Linter,
    name: []const u8,
    use_site: Ast.Node.Index,
    enclosing_container: Ast.Node.OptionalIndex,
    depth: usize,
) bool {
    if (self.isCallerNameableType(name, enclosing_container)) return true;
    // Alias chains are shallow; the cap stops a self-referential file from
    // spinning the linter on a cycle that the compiler would reject anyway.
    if (depth > 8) return false;
    const init_node = self.findTypeAliasInit(
        name,
        use_site,
        enclosing_container,
    ) orelse return false;
    return self.typeExprIsCallerSpellable(init_node, enclosing_container, depth + 1);
}

fn typeExprIsCallerSpellable(
    self: *Linter,
    node: Ast.Node.Index,
    enclosing_container: Ast.Node.OptionalIndex,
    depth: usize,
) bool {
    if (depth > 8) return false;
    switch (self.tree.nodeTag(node)) {
        .identifier => {
            const name = self.tree.tokenSlice(self.tree.nodeMainToken(node));
            return self.aliasesCallerSpellable(name, node, enclosing_container, depth + 1);
        },
        .optional_type => {
            const child = self.tree.nodeData(node).node;
            return self.typeExprIsCallerSpellable(child, enclosing_container, depth + 1);
        },
        .ptr_type_aligned, .ptr_type_sentinel, .ptr_type, .ptr_type_bit_range => {
            const ptr = self.tree.fullPtrType(node) orelse return false;
            return self.typeExprIsCallerSpellable(
                ptr.ast.child_type,
                enclosing_container,
                depth + 1,
            );
        },
        .array_type, .array_type_sentinel => {
            const arr = self.tree.fullArrayType(node) orelse return false;
            return self.typeExprIsCallerSpellable(
                arr.ast.elem_type,
                enclosing_container,
                depth + 1,
            );
        },
        // `Outer.Inner` is spellable when both halves are; unknown paths
        // (import roots, calls) are not evidence either way, and the import
        // check has already had its say on those.
        .field_access => return self.fieldAccessIsCallerSpellable(
            node,
            enclosing_container,
            depth,
        ) orelse false,
        // A container literal is not spellable from outside, and an arbitrary
        // expression (`SomeFn()`, `@TypeOf(x)`) is not either.
        else => return false,
    }
}

/// Whether an outside caller can spell the field access `base.field`. Null
/// means the path does not resolve to a container declared in this file, so
/// the access is neither provably private nor provably nameable.
fn fieldAccessIsCallerSpellable(
    self: *Linter,
    node: Ast.Node.Index,
    enclosing_container: Ast.Node.OptionalIndex,
    depth: usize,
) ?bool {
    const container = self.fieldAccessContainer(node, enclosing_container) orelse return null;
    const data = self.tree.nodeData(node).node_and_token;
    const base_name = self.tree.tokenSlice(self.tree.nodeMainToken(data[0]));
    const field_name = self.tree.tokenSlice(data[1]);
    if (!self.aliasesCallerSpellable(base_name, node, enclosing_container, depth + 1)) return false;
    return self.isPublicInContainer(field_name, container.toOptional());
}

/// The container declaration a field access path points into, when its root
/// is an identifier naming a container declared in this file.
fn fieldAccessContainer(
    self: *Linter,
    node: Ast.Node.Index,
    enclosing_container: Ast.Node.OptionalIndex,
) ?Ast.Node.Index {
    if (self.tree.nodeTag(node) != .field_access) return null;
    const base = self.tree.nodeData(node).node_and_token[0];
    if (self.tree.nodeTag(base) != .identifier) return null;
    const base_name = self.tree.tokenSlice(self.tree.nodeMainToken(base));
    const init_node = self.findTypeAliasInit(
        base_name,
        node,
        enclosing_container,
    ) orelse return null;
    var members_buf: [2]Ast.Node.Index = undefined;
    if (self.getContainerMembers(init_node, &members_buf) == null) return null;
    return init_node;
}

/// True when a type alias initializer is a field access path (`Outer.Inner`)
/// rooted at a container declared in this file.
fn fieldAccessRootsAtLocalContainer(self: *Linter, init_node: Ast.Node.Index) bool {
    if (self.tree.nodeTag(init_node) != .field_access) return false;
    const base = self.tree.nodeData(init_node).node_and_token[0];
    if (self.tree.nodeTag(base) != .identifier) return false;
    const base_name = self.tree.tokenSlice(self.tree.nodeMainToken(base));
    const root_init = self.findTypeAliasInit(base_name, init_node, .none) orelse return false;
    var members_buf: [2]Ast.Node.Index = undefined;
    return self.getContainerMembers(root_init, &members_buf) != null;
}

/// Initializer of the declaration named `name`, searching blocks and
/// containers from the use site outward, then the file root. A nested function
/// cannot capture outer locals, but it can still use its container's declarations.
fn findTypeAliasInit(
    self: *Linter,
    name: []const u8,
    use_site: Ast.Node.Index,
    enclosing_container: Ast.Node.OptionalIndex,
) ?Ast.Node.Index {
    // Import classification runs before the parent map exists.
    if (self.parent_map.len > 0) {
        var current = use_site;
        while (self.parent_map[@backingInt(current)].unwrap()) |parent| {
            switch (self.tree.nodeTag(parent)) {
                // Read the block's statements directly: a block has one child
                // per statement, so a fixed-size child list would stop finding
                // an alias past the eighth one.
                .block, .block_semicolon => {
                    var block_buf: [2]Ast.Node.Index = undefined;
                    const stmts = self.tree.blockStatements(&block_buf, parent) orelse continue;
                    if (self.findAliasIn(name, use_site, stmts)) |decl| return decl;
                },
                .block_two, .block_two_semicolon => {
                    const data = self.tree.nodeData(parent).opt_node_and_opt_node;
                    for ([_]?Ast.Node.Index{ data[0].unwrap(), data[1].unwrap() }) |maybe_stmt| {
                        const stmt = maybe_stmt orelse continue;
                        if (self.findAliasIn(name, use_site, &.{stmt})) |decl| return decl;
                    }
                },
                .fn_decl => {
                    if (self.findParamTypeNode(parent, name) != null) return null;
                    break;
                },
                else => {},
            }
            current = parent;
        }
    }

    var container_opt = enclosing_container;
    while (container_opt.unwrap()) |container| {
        var members_buf: [2]Ast.Node.Index = undefined;
        if (self.getContainerMembers(container, &members_buf)) |members| {
            for (members) |member| {
                const var_decl = self.tree.fullVarDecl(member) orelse continue;
                if (!mem.eql(
                    u8,
                    self.tree.tokenSlice(var_decl.ast.mut_token + 1),
                    name,
                )) continue;
                return var_decl.ast.init_node.unwrap();
            }
        }
        container_opt = self.findEnclosingContainer(container);
    }
    const var_decl = self.findTopLevelVarDecl(name) orelse return null;
    return var_decl.ast.init_node.unwrap();
}

/// The alias `name` in `statements` whose declaration precedes `use_site`.
/// Hoisting does not apply: a local alias is visible only after its line.
fn findAliasIn(
    self: *Linter,
    name: []const u8,
    use_site: Ast.Node.Index,
    statements: []const Ast.Node.Index,
) ?Ast.Node.Index {
    for (statements) |stmt| {
        const var_decl = self.tree.fullVarDecl(stmt) orelse continue;
        if (!mem.eql(u8, self.tree.tokenSlice(var_decl.ast.mut_token + 1), name)) continue;
        if (self.tree.nodeMainToken(stmt) > self.tree.nodeMainToken(use_site)) continue;
        return var_decl.ast.init_node.unwrap();
    }
    return null;
}

/// True when `name` is declared in `container` as `const name = @This()` —
/// an alias for the container itself, so references to it are container-self
/// references, not private-type exposures.
fn isThisAliasInContainer(self: *Linter, name: []const u8, container: Ast.Node.Index) bool {
    var members_buf: [2]Ast.Node.Index = undefined;
    const members = self.getContainerMembers(container, &members_buf) orelse return false;
    for (members) |member| {
        switch (self.tree.nodeTag(member)) {
            .simple_var_decl, .aligned_var_decl, .local_var_decl, .global_var_decl => {},
            else => continue,
        }
        const var_decl = self.tree.fullVarDecl(member) orelse continue;
        const name_token = var_decl.ast.mut_token + 1;
        if (!mem.eql(u8, self.tree.tokenSlice(name_token), name)) continue;
        const init_node = var_decl.ast.init_node.unwrap() orelse continue;
        switch (self.tree.nodeTag(init_node)) {
            .builtin_call_two, .builtin_call_two_comma, .builtin_call, .builtin_call_comma => {},
            else => continue,
        }
        if (mem.eql(
            u8,
            self.tree.tokenSlice(self.tree.nodeMainToken(init_node)),
            "@This",
        )) return true;
    }
    return false;
}

/// Name of the decl a container belongs to (`const Foo = struct {...}` → Foo),
/// or null for anonymous containers.
fn containerOwnName(self: *Linter, container: Ast.Node.Index) ?[]const u8 {
    const parent = self.parent_map[@backingInt(container)].unwrap() orelse return null;
    const var_decl = self.tree.fullVarDecl(parent) orelse return null;
    const name_token = var_decl.ast.mut_token + 1;
    return self.tree.tokenSlice(name_token);
}

/// Check if a type name is declared as `pub const` within the given container
fn isPublicInContainer(
    self: *Linter,
    name: []const u8,
    container_opt: Ast.Node.OptionalIndex,
) bool {
    const container = container_opt.unwrap() orelse return false;
    var members_buf: [2]Ast.Node.Index = undefined;
    const members = self.getContainerMembers(container, &members_buf) orelse return false;

    for (members) |member| {
        const tag = self.tree.nodeTag(member);
        switch (tag) {
            .simple_var_decl, .aligned_var_decl, .local_var_decl, .global_var_decl => {
                // Check if this is a pub declaration
                if (!self.isPublicDecl(member)) continue;

                // Check if the name matches
                const var_decl = self.tree.fullVarDecl(member) orelse continue;
                const name_token = var_decl.ast.mut_token + 1;
                const decl_name = self.tree.tokenSlice(name_token);
                if (mem.eql(u8, decl_name, name)) return true;
            },
            else => {},
        }
    }
    return false;
}

/// Get the member declarations of a container node.
///
/// For containers with at most two members, fullContainerDecl stores the
/// members in `buf`, so the returned slice points into it: the buffer must
/// outlive every use of the result. Keeping it inside this function handed
/// callers a dangling stack slice (CI crashed reading garbage node indices).
fn getContainerMembers(
    self: *Linter,
    node: Ast.Node.Index,
    buf: *[2]Ast.Node.Index,
) ?[]const Ast.Node.Index {
    // fullContainerDecl covers every container shape (struct, enum, union,
    // tagged union, with/without args), so member lookups cannot miss a
    // variant the way a hand-rolled tag switch can.
    const container = self.tree.fullContainerDecl(buf, node) orelse return null;
    return container.ast.members;
}

fn isSelfType(self: *Linter, name: []const u8) bool {
    const basename = Io.Dir.path.basename(self.path);
    const stem = if (mem.endsWith(u8, basename, ".zig"))
        basename[0 .. basename.len - 4]
    else
        basename;
    return mem.eql(u8, name, stem);
}

/// True for Zig primitives: the numbered types, the C ABI aliases, and the
/// special types (`type`, `anyerror`, `anyopaque`, ...).
fn isBuiltinType(name: []const u8) bool {
    const builtins = [_][]const u8{
        "u8",           "u16",          "u32",            "u64",      "u128",       "usize",
        "i8",           "i16",          "i32",            "i64",      "i128",       "isize",
        "f16",          "f32",          "f64",            "f80",      "f128",       "bool",
        "void",         "noreturn",     "type",           "anyerror", "anytype",    "anyframe",
        "anyopaque",    "comptime_int", "comptime_float", "c_char",   "c_short",    "c_ushort",
        "c_int",        "c_uint",       "c_long",         "c_ulong",  "c_longlong", "c_ulonglong",
        "c_longdouble", "c_void",
    };
    for (builtins) |b| {
        if (mem.eql(u8, name, b)) return true;
    }
    // Zig integers take any width, so the table above only covers the widths
    // that happen to be common. `u40` (a packed five-byte code, say) is just
    // as much a primitive as `u64`.
    return isArbitraryWidthInt(name);
}

/// True for `u`/`i` followed by one or more digits, the spelling Zig uses for
/// arbitrary-width integers.
fn isArbitraryWidthInt(name: []const u8) bool {
    if (name.len < 2) return false;
    if (name[0] != 'u' and name[0] != 'i') return false;
    for (name[1..]) |c| {
        if (!ascii.isDigit(c)) return false;
    }
    return true;
}

const ParamKind = enum {
    type_param,
    comptime_value,
    allocator,
    io,
    other,

    fn order(self: ParamKind) u8 {
        return switch (self) {
            .type_param => 0,
            .comptime_value => 1,
            .allocator => 2,
            .io => 3,
            .other => 4,
        };
    }

    fn name(self: ParamKind) []const u8 {
        return switch (self) {
            .type_param => "type",
            .allocator => "Allocator",
            .io => "Io",
            .comptime_value => "comptime",
            .other => "other",
        };
    }
};

fn checkArgumentOrder(self: *Linter, node: Ast.Node.Index) void {
    var buf: [1]Ast.Node.Index = undefined;
    const fn_proto = self.tree.fullFnProto(&buf, node) orelse return;

    var max_order: u8 = 0;
    var max_kind: ParamKind = .type_param;
    var max_token: Ast.TokenIndex = 0;
    var is_first = true;

    var it = fn_proto.iterate(&self.tree);
    while (it.next()) |param| {
        // Skip first param if it's a receiver (type refers to @This() or container type)
        if (is_first) {
            is_first = false;
            if (self.isReceiverParam(param)) continue;
        }

        var peek = it;
        const kind: ParamKind = if (self.isFormatPair(param, peek.next()))
            .other
        else
            self.classifyParam(param);

        // Runtime value params take any position: std's own corpus
        // interleaves them freely (Writer.print(w, comptime fmt, args),
        // ArrayList.print(self, gpa, comptime fmt, args)). The rule
        // orders the structural kinds among themselves — a total order
        // including "other" flagged every writer-first and
        // ctx-then-callback API.
        if (kind == .other) continue;

        const current_order = kind.order();

        if (current_order < max_order) {
            // This parameter is out of order
            const token = param.name_token orelse
                (if (param.type_expr) |te| self.tree.nodeMainToken(te) else continue);
            const loc = self.tokenLocation(token);

            const context = self.allocator.print("{s}\x00{s}", .{
                kind.name(),
                max_kind.name(),
            }) catch continue;
            self.trackContext(context);
            self.report(loc, .Z023, context);
        }

        if (current_order >= max_order) {
            max_order = current_order;
            max_kind = kind;
            max_token = param.name_token orelse max_token;
        }
    }
}

/// `comptime fmt: []const u8, args: anytype` follows ArrayList.print, which
/// puts the format string after the allocator.
fn isFormatPair(self: *Linter, param: Ast.full.FnProto.Param, next: ?Ast.full.FnProto.Param) bool {
    if (!self.isComptimeParam(param)) return false;
    const type_node = param.type_expr orelse return false;
    if (!mem.eql(u8, self.tree.getNodeSource(type_node), "[]const u8")) return false;
    const args = next orelse return false;
    const token = args.anytype_ellipsis3 orelse return false;
    return self.tree.tokenTag(token) == .keyword_anytype;
}

fn isComptimeParam(self: *Linter, param: Ast.full.FnProto.Param) bool {
    const comptime_token = param.comptime_noalias orelse return false;
    const token_tag = self.tree.tokenTag(comptime_token);
    return token_tag == .keyword_comptime;
}

fn classifyParam(self: *Linter, param: Ast.full.FnProto.Param) ParamKind {
    const type_node = param.type_expr orelse return .other;
    const base_kind = self.classifyTypeNode(type_node);

    if (base_kind == .type_param) return .type_param;
    if (self.isComptimeParam(param)) return .comptime_value;

    return base_kind;
}

fn isReceiverParam(self: *Linter, param: Ast.full.FnProto.Param) bool {
    const type_node = param.type_expr orelse return false;

    // Use TypeResolver if available for accurate type resolution
    if (self.type_resolver) |resolver| {
        if (self.module_path) |mod_path| {
            const inner_node = self.unwrapPointerType(type_node);
            const type_info = resolver.typeOf(mod_path, inner_node);
            if (type_info == .user_type) {
                // Check if the type's module matches current module
                // (file-as-struct or local struct)
                if (mem.eql(u8, type_info.user_type.module_path, mod_path)) {
                    return true;
                }
            }
        }
    }

    // Fallback: check for @This() or Self
    return self.typeRefersToThis(type_node);
}

fn unwrapPointerType(self: *Linter, node: Ast.Node.Index) Ast.Node.Index {
    const tag = self.tree.nodeTag(node);
    return switch (tag) {
        .ptr_type_aligned, .ptr_type_sentinel, .ptr_type, .ptr_type_bit_range => blk: {
            const ptr_type = self.tree.fullPtrType(node) orelse break :blk node;
            break :blk self.unwrapPointerType(ptr_type.ast.child_type);
        },
        else => node,
    };
}

fn typeRefersToThis(self: *Linter, node: Ast.Node.Index) bool {
    const tag = self.tree.nodeTag(node);
    return switch (tag) {
        .builtin_call_two => blk: {
            const main_token = self.tree.nodeMainToken(node);
            const builtin_name = self.tree.tokenSlice(main_token);
            break :blk mem.eql(u8, builtin_name, "@This");
        },
        .ptr_type_aligned, .ptr_type_sentinel, .ptr_type, .ptr_type_bit_range => blk: {
            const ptr_type = self.tree.fullPtrType(node) orelse break :blk false;
            break :blk self.typeRefersToThis(ptr_type.ast.child_type);
        },
        .identifier => blk: {
            const name = self.tree.tokenSlice(self.tree.nodeMainToken(node));
            break :blk mem.eql(u8, name, "Self");
        },
        else => false,
    };
}

fn classifyTypeNode(self: *Linter, type_node: Ast.Node.Index) ParamKind {
    // Check for `type` (comptime type parameter)
    if (self.tree.nodeTag(type_node) == .identifier) {
        const type_name = self.tree.tokenSlice(self.tree.nodeMainToken(type_node));
        if (mem.eql(u8, type_name, "type")) return .type_param;
    }

    // Use TypeResolver for semantic type resolution (handles aliases)
    if (self.type_resolver) |resolver| {
        if (self.module_path) |mod_path| {
            const type_info = resolver.typeOf(mod_path, type_node);
            if (type_info == .std_type) {
                return self.classifyPath(type_info.std_type.path);
            }
        }
    }

    // Fallback: check for field access chains like std.mem.Allocator or Io
    const path = self.getFieldAccessPath(type_node) orelse return .other;
    return self.classifyPath(path);
}

fn classifyPath(self: *Linter, path: []const u8) ParamKind {
    _ = self;
    if (mem.eql(u8, path, "std.mem.Allocator") or
        mem.eql(u8, path, "mem.Allocator") or
        mem.eql(u8, path, "Allocator"))
    {
        return .allocator;
    }

    if (mem.eql(u8, path, "std.Io") or
        mem.eql(u8, path, "Io"))
    {
        return .io;
    }

    return .other;
}

fn getFieldAccessPath(self: *Linter, node: Ast.Node.Index) ?[]const u8 {
    var parts: [8][]const u8 = undefined;
    var count: usize = 0;

    var current = node;
    while (true) {
        const tag = self.tree.nodeTag(current);
        if (tag == .field_access) {
            const data = self.tree.nodeData(current).node_and_token;
            if (count < parts.len) {
                parts[parts.len - 1 - count] = self.tree.tokenSlice(data[1]);
                count += 1;
            }
            current = data[0];
        } else if (tag == .identifier) {
            if (count < parts.len) {
                const main_token = self.tree.nodeMainToken(current);
                parts[parts.len - 1 - count] = self.tree.tokenSlice(main_token);
                count += 1;
            }
            break;
        } else {
            return null;
        }
    }

    if (count == 0) return null;

    // Build the path string
    var total_len: usize = 0;
    for (parts[parts.len - count ..]) |p| {
        total_len += p.len + 1;
    }

    const result = self.allocator.alloc(u8, total_len - 1) catch return null;
    var pos: usize = 0;
    for (parts[parts.len - count ..], 0..) |p, i| {
        if (i > 0) {
            result[pos] = '.';
            pos += 1;
        }
        @memcpy(result[pos..][0..p.len], p);
        pos += p.len;
    }

    self.trackContext(result);
    return result;
}

fn checkExposedPrivateType(self: *Linter, node: Ast.Node.Index) void {
    var buf: [1]Ast.Node.Index = undefined;
    const fn_proto = self.tree.fullFnProto(&buf, node) orelse return;

    if (!self.isPublicDecl(node)) return;

    // Find enclosing container (struct/union/enum) if any
    const enclosing_container = self.findEnclosingContainer(node);

    // Collect generic type parameter names
    var generic_params: [16][]const u8 = undefined;
    var generic_count: usize = 0;
    var it = fn_proto.iterate(&self.tree);
    while (it.next()) |param| {
        const type_node = param.type_expr orelse continue;
        if (self.tree.nodeTag(type_node) == .identifier) {
            const type_name = self.tree.tokenSlice(self.tree.nodeMainToken(type_node));
            if (mem.eql(u8, type_name, "type")) {
                if (param.name_token) |name_tok| {
                    if (generic_count < 16) {
                        generic_params[generic_count] = self.tree.tokenSlice(name_tok);
                        generic_count += 1;
                    }
                }
            }
        }
    }

    // Check return type
    if (fn_proto.ast.return_type.unwrap()) |ret_node| {
        self.checkTypeNodeForPrivateWithGenerics(
            ret_node,
            fn_proto,
            generic_params[0..generic_count],
            enclosing_container,
        );
    }

    // Check parameter types
    var it2 = fn_proto.iterate(&self.tree);
    while (it2.next()) |param| {
        const type_node = param.type_expr orelse continue;
        // Skip generic parameters (comptime T: type)
        if (self.tree.nodeTag(type_node) == .identifier) {
            const type_name = self.tree.tokenSlice(self.tree.nodeMainToken(type_node));
            if (mem.eql(u8, type_name, "type")) continue;
        }
        self.checkTypeNodeForPrivateWithGenerics(
            type_node,
            fn_proto,
            generic_params[0..generic_count],
            enclosing_container,
        );
    }
}

fn checkTypeNodeForPrivateWithGenerics(
    self: *Linter,
    type_node: Ast.Node.Index,
    fn_proto: Ast.full.FnProto,
    generic_params: []const []const u8,
    enclosing_container: Ast.Node.OptionalIndex,
) void {
    self.checkTypeNodeForPrivateImpl(
        type_node,
        fn_proto,
        generic_params,
        false,
        enclosing_container,
    );
}

fn checkTypeNodeForPrivateImpl(
    self: *Linter,
    type_node: Ast.Node.Index,
    fn_proto: Ast.full.FnProto,
    generic_params: []const []const u8,
    is_error_position: bool,
    enclosing_container: Ast.Node.OptionalIndex,
) void {
    const tag = self.tree.nodeTag(type_node);

    switch (tag) {
        .identifier => {
            const type_name = self.tree.tokenSlice(self.tree.nodeMainToken(type_node));
            // Skip generic type parameters
            for (generic_params) |gp| {
                if (mem.eql(u8, type_name, gp)) return;
            }
            if (self.isPrivateTypeRef(type_name, type_node, enclosing_container)) {
                self.reportPrivateType(fn_proto, type_name, is_error_position);
            }
        },
        .optional_type => {
            const child = self.tree.nodeData(type_node).node;
            self.checkTypeNodeForPrivateImpl(
                child,
                fn_proto,
                generic_params,
                is_error_position,
                enclosing_container,
            );
        },
        .error_union => {
            const data = self.tree.nodeData(type_node).node_and_node;
            self.checkTypeNodeForPrivateImpl(
                data[0],
                fn_proto,
                generic_params,
                true,
                enclosing_container,
            );
            self.checkTypeNodeForPrivateImpl(
                data[1],
                fn_proto,
                generic_params,
                false,
                enclosing_container,
            );
        },
        // Pointer types (e.g., *Hidden, []Hidden, [*]const Hidden)
        .ptr_type_aligned, .ptr_type_sentinel, .ptr_type, .ptr_type_bit_range => {
            if (self.tree.fullPtrType(type_node)) |ptr| {
                self.checkTypeNodeForPrivateImpl(
                    ptr.ast.child_type,
                    fn_proto,
                    generic_params,
                    is_error_position,
                    enclosing_container,
                );
            }
        },
        // Array types (e.g., [4]Hidden)
        .array_type, .array_type_sentinel => {
            if (self.tree.fullArrayType(type_node)) |arr| {
                self.checkTypeNodeForPrivateImpl(
                    arr.ast.elem_type,
                    fn_proto,
                    generic_params,
                    is_error_position,
                    enclosing_container,
                );
            }
        },
        // Qualified paths into a local container (`Outer.Inner`). Paths into
        // imports are left alone: their names arrive through imported_types.
        .field_access => {
            if (self.fieldAccessIsCallerSpellable(type_node, enclosing_container, 0) == false) {
                const field_token = self.tree.nodeData(type_node).node_and_token[1];
                self.reportPrivateType(
                    fn_proto,
                    self.tree.tokenSlice(field_token),
                    is_error_position,
                );
            }
        },
        else => {},
    }
}

fn reportPrivateType(
    self: *Linter,
    fn_proto: Ast.full.FnProto,
    type_name: []const u8,
    is_error: bool,
) void {
    const name_token = fn_proto.name_token orelse return;
    const loc = self.tokenLocation(name_token);
    const rule: rules.Rule = if (is_error) .Z015 else .Z012;
    self.report(loc, rule, type_name);
}

fn visitNode(self: *Linter, node: Ast.Node.Index) void {
    const tag = self.tree.nodeTag(node);

    switch (tag) {
        .fn_decl => self.checkFnDecl(node),
        .simple_var_decl, .aligned_var_decl, .local_var_decl, .global_var_decl => {
            self.checkVarDecl(node);
        },
        .container_field_init, .container_field_align, .container_field => {
            self.checkNamedAllocatorField(node);
            self.checkEnumFieldRedundantCast(node);
        },
        .@"return" => self.checkReturn(node),
        .@"switch", .switch_comma, .@"if" => self.checkBranchReturns(node),
        .call_one, .call_one_comma, .call, .call_comma => {
            self.checkCallArgs(node);
            self.checkRedundantAsInCallArgs(node);

            if (self.rule_timer != null and self.io != null) {
                const assert_start = timerRead(self.io.?, self.rule_timer.?);
                self.checkCompoundAssert(node);
                self.trackRuleTime(.Z016, timerRead(self.io.?, self.rule_timer.?) - assert_start);
            } else {
                self.checkCompoundAssert(node);
            }
        },
        .array_init_one,
        .array_init_one_comma,
        .array_init_dot_two,
        .array_init_dot_two_comma,
        .array_init_dot,
        .array_init_dot_comma,
        .array_init,
        .array_init_comma,
        => {
            self.checkRedundantAsInArrayInit(node);
        },
        .struct_init_one,
        .struct_init_one_comma,
        .struct_init_dot_two,
        .struct_init_dot_two_comma,
        .struct_init_dot,
        .struct_init_dot_comma,
        .struct_init,
        .struct_init_comma,
        => {
            self.checkRedundantAsInStructInit(node);
        },
        else => {},
    }

    self.visitChildren(node);
}

fn visitChildren(self: *Linter, node: Ast.Node.Index) void {
    const tag = self.tree.nodeTag(node);
    switch (tag) {
        .fn_decl => {
            const data = self.tree.nodeData(node).node_and_node;
            // Track the function's return type for checks inside the body
            var buf: [1]Ast.Node.Index = undefined;
            const fn_proto = self.tree.fullFnProto(&buf, node);
            const prev_return_type = self.current_fn_return_type;
            if (fn_proto) |proto| {
                self.current_fn_return_type = proto.ast.return_type;
            }
            self.visitNode(data[0]);
            self.visitNode(data[1]);
            self.current_fn_return_type = prev_return_type;
        },
        .block, .block_semicolon => {
            var buf: [2]Ast.Node.Index = undefined;
            const stmts = self.tree.blockStatements(&buf, node) orelse return;
            for (stmts) |stmt| self.visitNode(stmt);
        },
        .block_two, .block_two_semicolon => {
            const data = self.tree.nodeData(node).opt_node_and_opt_node;
            if (data[0].unwrap()) |n| self.visitNode(n);
            if (data[1].unwrap()) |n| self.visitNode(n);
        },
        // Assignments - visit both sides to catch calls in RHS like `_ = deprecatedFunc()`
        .assign => {
            const data = self.tree.nodeData(node).node_and_node;
            self.visitNode(data[0]);
            self.visitNode(data[1]);
        },
        // Variable declarations - visit both type annotation and init node
        .simple_var_decl, .aligned_var_decl, .local_var_decl, .global_var_decl => {
            const var_decl = self.tree.fullVarDecl(node) orelse return;
            // Visit type annotation (e.g., for
            // `var x: std.ArrayListUnmanaged(u8)`) to catch deprecated calls
            if (var_decl.ast.type_node.unwrap()) |type_node| self.visitNode(type_node);
            if (var_decl.ast.init_node.unwrap()) |init_node| self.visitNode(init_node);
        },
        // Calls carry one child per argument, so the walk visits them here.
        .call, .call_comma => {
            var buf: [1]Ast.Node.Index = undefined;
            const call = self.tree.fullCall(&buf, node) orelse return;
            self.visitNode(call.ast.fn_expr);
            for (call.ast.params) |param| self.visitNode(param);
        },
        // Container declarations (structs, enums, unions) - visit members
        .container_decl,
        .container_decl_trailing,
        .container_decl_two,
        .container_decl_two_trailing,
        .container_decl_arg,
        .container_decl_arg_trailing,
        .tagged_union,
        .tagged_union_trailing,
        .tagged_union_two,
        .tagged_union_two_trailing,
        .tagged_union_enum_tag,
        .tagged_union_enum_tag_trailing,
        => {
            var buf: [2]Ast.Node.Index = undefined;
            const container = self.tree.fullContainerDecl(&buf, node) orelse return;
            for (container.ast.members) |member| {
                self.visitNode(member);
            }
        },
        else => {
            // For all other node types, use getNodeChildren to visit children
            const children = self.getNodeChildren(node);
            for (children.slice()) |child| {
                self.visitNode(child);
            }
        },
    }
}

fn checkFnDecl(self: *Linter, node: Ast.Node.Index) void {
    var buf: [1]Ast.Node.Index = undefined;
    const fn_proto = self.tree.fullFnProto(&buf, node) orelse return;

    self.checkNamedAllocatorParams(fn_proto);

    const name_token = fn_proto.name_token orelse return;
    const name = tokenText(&self.tree, name_token);
    self.trackContainerDecl(node, name_token, false);

    const returns_type = if (fn_proto.ast.return_type.unwrap()) |ret| blk: {
        break :blk self.tree.nodeTag(ret) == .identifier and
            mem.eql(u8, self.tree.tokenSlice(self.tree.nodeMainToken(ret)), "type");
    } else false;

    if (returns_type) {
        if (!isPascalCase(name)) {
            const loc = self.tokenLocation(name_token);
            self.report(loc, .Z005, name);
        }
    } else {
        if (!isValidFunctionName(name)) {
            const loc = self.tokenLocation(name_token);
            self.report(loc, .Z001, name);
        }
    }

    // Check for underscore prefix
    if (self.config.isRuleEnabled(.Z031) and hasUnderscorePrefix(name)) {
        const loc = self.tokenLocation(name_token);
        self.report(loc, .Z031, name);
    }

    // Check for acronym casing
    // Check for acronym casing
    if (self.config.isRuleEnabled(.Z032)) {
        if (checkAcronymCasing(self.allocator, name)) |suggestion| {
            const context = self.allocator.alloc(u8, name.len + 1 + suggestion.len) catch {
                self.allocator.free(suggestion);
                return;
            };
            @memcpy(context[0..name.len], name);
            context[name.len] = 0;
            @memcpy(context[name.len + 1 ..], suggestion);
            self.trackContext(context);
            self.trackContext(suggestion);
            const loc = self.tokenLocation(name_token);
            self.report(loc, .Z032, context);
        }
    }

    self.checkExposedPrivateType(node);
    self.checkArgumentOrder(node);
    self.checkDeinitUndefined(node, fn_proto);
}

/// Z042: an Allocator named `allocator` or `alloc` hides the lifetime
/// contract. Require `gpa` for general-purpose or individual frees and
/// `arena` for arena-backed allocations.
fn checkNamedAllocatorParams(self: *Linter, fn_proto: Ast.full.FnProto) void {
    if (!self.config.isRuleEnabled(.Z042)) return;

    var it = fn_proto.iterate(&self.tree);
    while (it.next()) |param| {
        const name_token = param.name_token orelse continue;
        const name = self.tree.tokenSlice(name_token);
        if (!isUnnamedAllocatorName(name)) continue;
        const type_node = param.type_expr orelse continue;
        if (!self.isAllocatorType(type_node)) continue;
        self.reportNamedAllocator(name_token, "parameter", name);
    }
}

fn checkNamedAllocatorField(self: *Linter, node: Ast.Node.Index) void {
    if (!self.config.isRuleEnabled(.Z042)) return;

    const field = self.tree.fullContainerField(node) orelse return;
    if (field.ast.tuple_like) return;

    const name_token = field.ast.main_token;
    const name = self.tree.tokenSlice(name_token);
    if (!isUnnamedAllocatorName(name)) return;
    const type_node = field.ast.type_expr.unwrap() orelse return;
    if (!self.isAllocatorType(type_node)) return;
    self.reportNamedAllocator(name_token, "field", name);
}

fn isUnnamedAllocatorName(name: []const u8) bool {
    return mem.eql(u8, name, "allocator") or mem.eql(u8, name, "alloc");
}

/// Match `Allocator`, its std-qualified spellings, aliases the resolver
/// resolves to `std.mem.Allocator`, and pointer or optional wrappers around
/// them. A known non-allocator type wins over the spelling fallback.
fn isAllocatorType(self: *Linter, type_node: Ast.Node.Index) bool {
    const unwrapped = self.stripTypeWrappers(type_node);

    if (self.type_resolver) |resolver| {
        if (self.module_path) |mod_path| {
            switch (resolver.typeOf(mod_path, unwrapped)) {
                .std_type => |std_type| {
                    return mem.eql(u8, std_type.path, "mem.Allocator") or
                        mem.eql(u8, std_type.path, "std.mem.Allocator");
                },
                .unknown => {},
                else => return false,
            }
        }
    }

    const path = self.getFieldAccessPath(unwrapped) orelse return false;
    return mem.eql(u8, path, "std.mem.Allocator") or
        mem.eql(u8, path, "mem.Allocator") or
        mem.eql(u8, path, "Allocator");
}

fn reportNamedAllocator(
    self: *Linter,
    name_token: Ast.TokenIndex,
    kind: []const u8,
    name: []const u8,
) void {
    const context = self.allocator.print("{s}\x00{s}", .{ kind, name }) catch return;
    self.allocated_contexts.append(self.allocator, context) catch {
        self.allocator.free(context);
        return;
    };
    self.report(self.tokenLocation(name_token), .Z042, context);
}

fn checkDeinitUndefined(self: *Linter, node: Ast.Node.Index, fn_proto: Ast.full.FnProto) void {
    if (!self.config.isRuleEnabled(.Z030)) return;

    // Only check functions named "deinit"
    const name_token = fn_proto.name_token orelse return;
    const name = self.tree.tokenSlice(name_token);
    if (!mem.eql(u8, name, "deinit")) return;

    // Check if first parameter is a pointer type
    var param_it = fn_proto.iterate(&self.tree);
    const first_param = param_it.next() orelse return;
    const param_type = first_param.type_expr orelse return;
    if (!self.isPointerType(param_type)) return;

    // Get the parameter name (usually "self")
    const param_name = if (first_param.name_token) |t| self.tree.tokenSlice(t) else return;

    // Get function body
    const body_node = self.tree.nodeData(node).node_and_node[1];

    const has_deferred_invalidation = self.hasDeferSelfUndefined(body_node, param_name);
    const lifetime = self.analyzeReceiverLifetime(body_node, param_name, false);

    // A deferred write would run after the receiver's allocation is freed.
    if (lifetime.deferred_invalidation_after_destroy) {
        const loc = self.tokenLocation(name_token);
        self.reportDeinitUndefined(
            loc,
            param_name,
            "deferred invalidation runs after receiver destruction",
        );
        return;
    }

    if (lifetime.invalidation_after_destroy) {
        const loc = self.tokenLocation(name_token);
        self.reportDeinitUndefined(loc, param_name, "invalidates receiver after destruction");
        return;
    }

    // `defer self.* = undefined;` handles every path that reaches the defer.
    if (has_deferred_invalidation) return;

    // Check for returns reached before this receiver is invalidated.
    if (self.hasUnsafeReturn(body_node, param_name, false)) {
        const loc = self.tokenLocation(name_token);
        self.reportDeinitUndefined(loc, param_name, "has early return before invalidation");
        return;
    }

    // Destroying a heap-allocated receiver also ends its lifetime. Requiring an
    // invalidating write afterward would introduce a use-after-free.
    if (self.lastStatementIsSelfDestroy(body_node, param_name)) return;

    if (self.lastStatementIsSelfUndefined(body_node, param_name)) return;

    // None of the valid patterns found
    const loc = self.tokenLocation(name_token);
    self.reportDeinitUndefined(loc, param_name, "");
}

fn reportDeinitUndefined(
    self: *Linter,
    loc: Ast.Location,
    param_name: []const u8,
    reason: []const u8,
) void {
    const context = self.allocator.print("{s}\x00{s}", .{ param_name, reason }) catch return;
    self.allocated_contexts.append(self.allocator, context) catch {
        self.allocator.free(context);
        return;
    };
    self.report(loc, .Z030, context);
}

fn isPointerType(self: *Linter, node: Ast.Node.Index) bool {
    const tag = self.tree.nodeTag(node);
    return switch (tag) {
        .ptr_type_aligned, .ptr_type_sentinel, .ptr_type, .ptr_type_bit_range => true,
        else => false,
    };
}

fn hasDeferSelfUndefined(self: *Linter, body_node: Ast.Node.Index, param_name: []const u8) bool {
    // Iterate through all nodes looking for defer
    var buf: [2]Ast.Node.Index = undefined;
    const stmts = self.tree.blockStatements(&buf, body_node) orelse return false;

    for (stmts) |stmt| {
        if (self.isDeferSelfUndefined(stmt, param_name)) return true;
    }
    return false;
}

fn isDeferSelfUndefined(self: *Linter, node: Ast.Node.Index, param_name: []const u8) bool {
    if (self.tree.nodeTag(node) != .@"defer") return false;
    return self.isSelfUndefinedAssign(self.tree.nodeData(node).node, param_name);
}

fn hasUnsafeReturn(
    self: *Linter,
    node: Ast.Node.Index,
    param_name: []const u8,
    invalidated_before: bool,
) bool {
    const tag = self.tree.nodeTag(node);
    if (tag == .@"return") return !invalidated_before;

    switch (tag) {
        .@"if", .if_simple => {
            const full_if = self.tree.fullIf(node) orelse return false;
            if (self.hasUnsafeReturn(
                full_if.ast.then_expr,
                param_name,
                invalidated_before,
            )) return true;
            if (full_if.ast.else_expr.unwrap()) |else_node| {
                if (self.hasUnsafeReturn(else_node, param_name, invalidated_before)) return true;
            }
        },
        .block, .block_semicolon, .block_two, .block_two_semicolon => {
            var block_buf: [2]Ast.Node.Index = undefined;
            const block_stmts = self.tree.blockStatements(&block_buf, node) orelse return false;
            var invalidated = invalidated_before;
            for (block_stmts) |stmt| {
                if (self.hasUnsafeReturn(stmt, param_name, invalidated)) return true;
                if (self.isSelfUndefinedAssign(
                    stmt,
                    param_name,
                ) or self.isSelfDestroyCall(stmt, param_name)) {
                    invalidated = true;
                }
            }
        },
        else => {},
    }
    return false;
}

fn lastStatementIsSelfUndefined(
    self: *Linter,
    body_node: Ast.Node.Index,
    param_name: []const u8,
) bool {
    var buf: [2]Ast.Node.Index = undefined;
    const stmts = self.tree.blockStatements(&buf, body_node) orelse return false;
    if (stmts.len == 0) return false;

    const last_stmt = stmts[stmts.len - 1];
    return self.isSelfUndefinedAssign(last_stmt, param_name);
}

fn lastStatementIsSelfDestroy(
    self: *Linter,
    body_node: Ast.Node.Index,
    param_name: []const u8,
) bool {
    var buf: [2]Ast.Node.Index = undefined;
    const stmts = self.tree.blockStatements(&buf, body_node) orelse return false;
    if (stmts.len == 0) return false;

    return self.isSelfDestroyCall(stmts[stmts.len - 1], param_name);
}

const ReceiverLifetime = struct {
    can_fallthrough: bool = true,
    destroyed_on_fallthrough: bool = false,
    saw_destroy: bool = false,
    invalidation_after_destroy: bool = false,
    deferred_invalidation_after_destroy: bool = false,
};

fn analyzeReceiverLifetime(
    self: *Linter,
    node: Ast.Node.Index,
    param_name: []const u8,
    destroyed_before: bool,
) ReceiverLifetime {
    if (self.isSelfUndefinedAssign(node, param_name)) return .{
        .destroyed_on_fallthrough = destroyed_before,
        .invalidation_after_destroy = destroyed_before,
    };
    if (self.isSelfDestroyCall(node, param_name)) return .{
        .destroyed_on_fallthrough = true,
        .saw_destroy = true,
    };
    if (self.tree.nodeTag(node) == .@"return") return .{ .can_fallthrough = false };

    switch (self.tree.nodeTag(node)) {
        .@"if", .if_simple => {
            const full_if = self.tree.fullIf(node) orelse return .{};
            const then_result = self.analyzeReceiverLifetime(
                full_if.ast.then_expr,
                param_name,
                destroyed_before,
            );
            const else_result = if (full_if.ast.else_expr.unwrap()) |else_node|
                self.analyzeReceiverLifetime(else_node, param_name, destroyed_before)
            else
                ReceiverLifetime{ .destroyed_on_fallthrough = destroyed_before };

            const destroyed_on_fallthrough =
                (then_result.can_fallthrough and then_result.destroyed_on_fallthrough) or
                (else_result.can_fallthrough and else_result.destroyed_on_fallthrough);
            const deferred_invalidation_after_destroy =
                then_result.deferred_invalidation_after_destroy or
                else_result.deferred_invalidation_after_destroy;
            return .{
                .can_fallthrough = then_result.can_fallthrough or else_result.can_fallthrough,
                .destroyed_on_fallthrough = destroyed_on_fallthrough,
                .saw_destroy = then_result.saw_destroy or else_result.saw_destroy,
                .invalidation_after_destroy = then_result.invalidation_after_destroy or
                    else_result.invalidation_after_destroy,
                .deferred_invalidation_after_destroy = deferred_invalidation_after_destroy,
            };
        },
        .block, .block_semicolon, .block_two, .block_two_semicolon => {
            var block_buf: [2]Ast.Node.Index = undefined;
            const block_stmts = self.tree.blockStatements(&block_buf, node) orelse return .{};
            var result: ReceiverLifetime = .{ .destroyed_on_fallthrough = destroyed_before };
            var has_deferred_invalidation = false;
            for (block_stmts) |stmt| {
                if (!result.can_fallthrough) break;
                if (self.isDeferSelfUndefined(stmt, param_name)) {
                    has_deferred_invalidation = true;
                    result.deferred_invalidation_after_destroy =
                        result.deferred_invalidation_after_destroy or
                        result.destroyed_on_fallthrough;
                    continue;
                }
                const stmt_result = self.analyzeReceiverLifetime(
                    stmt,
                    param_name,
                    result.destroyed_on_fallthrough,
                );
                result.can_fallthrough = stmt_result.can_fallthrough;
                result.destroyed_on_fallthrough = stmt_result.destroyed_on_fallthrough;
                result.saw_destroy = result.saw_destroy or stmt_result.saw_destroy;
                result.invalidation_after_destroy = result.invalidation_after_destroy or
                    stmt_result.invalidation_after_destroy;
                result.deferred_invalidation_after_destroy =
                    result.deferred_invalidation_after_destroy or
                    stmt_result.deferred_invalidation_after_destroy or
                    (has_deferred_invalidation and stmt_result.saw_destroy);
            }
            return result;
        },
        else => return .{ .destroyed_on_fallthrough = destroyed_before },
    }
}

fn isSelfDestroyCall(self: *Linter, node: Ast.Node.Index, param_name: []const u8) bool {
    var buf: [1]Ast.Node.Index = undefined;
    const call = self.tree.fullCall(&buf, node) orelse return false;
    if (call.ast.params.len != 1) return false;

    const fn_expr = call.ast.fn_expr;
    if (self.tree.nodeTag(fn_expr) != .field_access) return false;
    const field_access = self.tree.nodeData(fn_expr).node_and_token;
    if (!mem.eql(u8, self.tree.tokenSlice(field_access[1]), "destroy")) return false;

    const arg = call.ast.params[0];
    if (self.tree.nodeTag(arg) != .identifier) return false;
    return mem.eql(u8, self.tree.tokenSlice(self.tree.nodeMainToken(arg)), param_name);
}

fn isSelfUndefinedAssign(self: *Linter, node: Ast.Node.Index, param_name: []const u8) bool {
    if (self.tree.nodeTag(node) != .assign) return false;

    const assign_data = self.tree.nodeData(node).node_and_node;
    const lhs = assign_data[0];
    const rhs = assign_data[1];

    // LHS must be deref (self.*)
    if (self.tree.nodeTag(lhs) != .deref) return false;

    // The dereferenced expression must be the parameter name
    const deref_inner = self.tree.nodeData(lhs).node;
    if (self.tree.nodeTag(deref_inner) != .identifier) return false;
    const deref_name = self.tree.tokenSlice(self.tree.nodeMainToken(deref_inner));
    if (!mem.eql(u8, deref_name, param_name)) return false;

    // RHS must be undefined
    if (self.tree.nodeTag(rhs) != .identifier) return false;
    const rhs_name = self.tree.tokenSlice(self.tree.nodeMainToken(rhs));
    return mem.eql(u8, rhs_name, "undefined");
}

fn checkVarDecl(self: *Linter, node: Ast.Node.Index) void {
    const var_decl = self.tree.fullVarDecl(node) orelse return;

    const name_token = var_decl.ast.mut_token + 1;
    const name = tokenText(&self.tree, name_token);
    self.trackImportBinding(node, var_decl, name_token);
    const is_import = if (self.import_bindings.get(name)) |info|
        info.name_token == name_token
    else
        false;
    self.trackContainerDecl(node, name_token, is_import);

    if (name.len > 0 and name[0] == '_' and name.len > 1 and name[1] != '_') {
        if (var_decl.ast.init_node != .none) {
            const loc = self.tokenLocation(name_token);
            self.report(loc, .Z002, name);
        }
    }

    if (!isSnakeCase(name) and !isTypeAlias(self, var_decl) and !isFunctionAlias(self, var_decl)) {
        const loc = self.tokenLocation(name_token);
        self.report(loc, .Z006, name);
    }

    // Check for underscore prefix
    if (self.config.isRuleEnabled(.Z031) and hasUnderscorePrefix(name)) {
        const loc = self.tokenLocation(name_token);
        self.report(loc, .Z031, name);
    }

    // Check that error sets are PascalCase
    if (var_decl.ast.init_node.unwrap()) |init_node| {
        if (self.tree.nodeTag(init_node) == .error_set_decl and !isPascalCase(name)) {
            const loc = self.tokenLocation(name_token);
            self.report(loc, .Z014, name);
        }
    }

    if (var_decl.ast.type_node != .none) {
        if (var_decl.ast.init_node.unwrap()) |init_node| {
            self.checkRedundantType(init_node, true);
        }
    }

    if (var_decl.ast.type_node == .none) {
        if (var_decl.ast.init_node.unwrap()) |init_node| {
            if (isExplicitStructInit(self.tree.nodeTag(init_node))) {
                var buf: [2]Ast.Node.Index = undefined;
                const struct_init = self.tree.fullStructInit(&buf, init_node) orelse return;
                const type_node = struct_init.ast.type_expr.unwrap() orelse return;
                const type_source = self.getNodeSource(type_node);
                const context = self.allocator.print(
                    "{s}\x00{s}",
                    .{ name, type_source },
                ) catch return;
                self.allocated_contexts.append(self.allocator, context) catch {
                    self.allocator.free(context);
                    return;
                };
                const loc = self.tokenLocation(var_decl.ast.mut_token);
                self.report(loc, .Z004, context);
            }
        }
    }

    // Check for acronym casing (for type aliases)
    if (self.config.isRuleEnabled(.Z032) and isTypeAlias(self, var_decl)) {
        if (checkAcronymCasing(self.allocator, name)) |suggestion| {
            const context = self.allocator.alloc(u8, name.len + 1 + suggestion.len) catch {
                self.allocator.free(suggestion);
                return;
            };
            @memcpy(context[0..name.len], name);
            context[name.len] = 0;
            @memcpy(context[name.len + 1 ..], suggestion);
            self.trackContext(context);
            self.trackContext(suggestion);
            const loc = self.tokenLocation(name_token);
            self.report(loc, .Z032, context);
        }
    }

    // Check for redundant words (disabled by default)
    if (self.config.isRuleEnabled(.Z033) and isTypeAlias(self, var_decl)) {
        if (findRedundantWord(name)) |word| {
            const context = self.allocator.alloc(u8, name.len + 1 + word.len) catch return;
            @memcpy(context[0..name.len], name);
            context[name.len] = 0;
            @memcpy(context[name.len + 1 ..], word);
            self.trackContext(context);
            const loc = self.tokenLocation(name_token);
            self.report(loc, .Z033, context);
        }
    }

    self.checkDupeImport(var_decl, name_token, node);
    self.checkRedundantAsInVarDecl(var_decl);
}

/// Z038 scans every declaration in the tree rather than riding `checkVarDecl`:
/// the AST walk does not descend into `return struct { ... }`, so a
/// constructor inside a generic type's method would otherwise be invisible.
fn checkAnonymousMethodCalls(self: *Linter) void {
    if (!self.config.isRuleEnabled(.Z038)) return;
    for (0..self.tree.nodes.len) |i| {
        const node: Ast.Node.Index = @fromBackingInt(@intCast(i));
        switch (self.tree.nodeTag(node)) {
            .simple_var_decl, .aligned_var_decl, .local_var_decl, .global_var_decl => {
                const var_decl = self.tree.fullVarDecl(node) orelse continue;
                const init_node = var_decl.ast.init_node.unwrap() orelse continue;
                const name_token = var_decl.ast.mut_token + 1;
                if (mem.eql(u8, self.tree.tokenSlice(name_token), "_")) continue;
                const info = self.anonymousCallInfo(init_node) orelse continue;
                if (var_decl.ast.type_node.unwrap()) |type_node| {
                    const resolver = self.type_resolver orelse continue;
                    const mod_path = self.module_path orelse continue;
                    const declared = resolver.typeNodeInContext(
                        mod_path,
                        type_node,
                        node,
                    );
                    const target = unwrapTargetType(declared);
                    if (target == .unknown) continue;
                    if (!resolver.sameType(target, info.receiver_type)) continue;
                    self.reportAnonymousCall(info, self.tree.firstToken(init_node), null);
                } else {
                    self.reportAnonymousCall(info, var_decl.ast.mut_token, name_token);
                }
            },
            .assign => self.checkAnonymousAssignment(node),
            .@"return" => self.checkAnonymousReturn(node),
            .struct_init_one,
            .struct_init_one_comma,
            .struct_init_dot_two,
            .struct_init_dot_two_comma,
            .struct_init_dot,
            .struct_init_dot_comma,
            .struct_init,
            .struct_init_comma,
            => self.checkAnonymousStructInit(node),
            else => {},
        }
    }
}

const AnonymousCall = struct {
    receiver_node: Ast.Node.Index,
    fn_expr: Ast.Node.Index,
    receiver_type: TypeResolver.TypeInfo,
    type_source: []const u8,
};

/// Proves that `init_node` is a call `T.method(...)`, or `try T.method(...)`,
/// where the method returns `T` (or an error union whose payload is `T`).
fn anonymousCallInfo(self: *Linter, init_node: Ast.Node.Index) ?AnonymousCall {
    const resolver = self.type_resolver orelse return null;
    const mod_path = self.module_path orelse return null;

    var call_node = init_node;
    var is_try = false;
    if (self.tree.nodeTag(init_node) == .@"try") {
        call_node = self.tree.nodeData(init_node).node;
        is_try = true;
    }

    var buf: [1]Ast.Node.Index = undefined;
    const call = self.tree.fullCall(&buf, call_node) orelse return null;
    const fn_expr = call.ast.fn_expr;
    if (self.tree.nodeTag(fn_expr) != .field_access) return null;

    const receiver_node = self.tree.nodeData(fn_expr).node_and_token[0];
    if (!resolver.isTypeRef(mod_path, receiver_node)) return null;

    const receiver_type = resolver.typeOf(mod_path, receiver_node);
    if (receiver_type == .unknown) return null;
    const return_type = resolver.typeOf(mod_path, call_node);
    if (return_type == .unknown) return null;

    if (is_try) {
        switch (return_type) {
            .error_union => |eu| {
                const payload = eu.payload orelse return null;
                if (!resolver.sameType(receiver_type, payload.*)) return null;
            },
            else => return null,
        }
    } else if (!resolver.sameType(receiver_type, return_type)) return null;

    return .{
        .receiver_node = receiver_node,
        .fn_expr = fn_expr,
        .receiver_type = receiver_type,
        .type_source = self.getNodeSource(receiver_node),
    };
}

fn reportAnonymousCall(
    self: *Linter,
    info: AnonymousCall,
    loc_token: Ast.TokenIndex,
    name_token: ?Ast.TokenIndex,
) void {
    const loc = self.tokenLocation(loc_token);
    const fixes = self.anonymousMethodFixes(
        name_token,
        info.fn_expr,
        info.receiver_node,
        info.type_source,
    );
    if (name_token) |nt| {
        const name = self.tree.tokenSlice(nt);
        const context = self.allocator.print(
            "{s}\x00{s}",
            .{ name, info.type_source },
        ) catch return;
        self.trackContext(context);
        self.reportWithFixes(loc, .Z038, context, fixes);
    } else {
        self.reportWithFixes(loc, .Z038, info.type_source, fixes);
    }
}

fn checkAnonymousAssignment(self: *Linter, node: Ast.Node.Index) void {
    const data = self.tree.nodeData(node).node_and_node;
    const lhs = data[0];
    const rhs = data[1];
    if (self.tree.nodeTag(lhs) == .identifier) {
        const name = self.tree.tokenSlice(self.tree.nodeMainToken(lhs));
        if (mem.eql(u8, name, "_")) return;
    }
    const info = self.anonymousCallInfo(rhs) orelse return;
    const target_type = self.lvalueType(lhs) orelse return;
    const resolver = self.type_resolver orelse return;
    if (!resolver.sameType(unwrapTargetType(target_type), info.receiver_type)) return;
    self.reportAnonymousCall(info, self.tree.firstToken(lhs), null);
}

fn checkAnonymousReturn(self: *Linter, node: Ast.Node.Index) void {
    const expr = self.tree.nodeData(node).opt_node.unwrap() orelse return;
    const info = self.anonymousCallInfo(expr) orelse return;
    const fn_node = self.enclosingFnNode(node) orelse return;
    const resolver = self.type_resolver orelse return;
    const mod_path = self.module_path orelse return;
    const ret_type = unwrapTargetType(resolver.resolveFnReturnType(mod_path, fn_node));
    if (ret_type == .unknown) return;
    if (!resolver.sameType(ret_type, info.receiver_type)) return;
    self.reportAnonymousCall(info, self.tree.nodeMainToken(node), null);
}

fn checkAnonymousStructInit(self: *Linter, node: Ast.Node.Index) void {
    var buf: [2]Ast.Node.Index = undefined;
    const si = self.tree.fullStructInit(&buf, node) orelse return;
    if (si.ast.fields.len == 0) return;
    var has_call_field = false;
    for (si.ast.fields) |field_expr| {
        if (self.couldBeAnonymousCall(field_expr)) {
            has_call_field = true;
            break;
        }
    }
    if (!has_call_field) return;
    const resolver = self.type_resolver orelse return;
    const expected = self.expectedValueType(node) orelse return;
    for (si.ast.fields) |field_expr| {
        const info = self.anonymousCallInfo(field_expr) orelse continue;
        const field = self.structInitFieldName(field_expr) orelse continue;
        const field_type = resolver.fieldType(expected, field.name);
        const effective = unwrapTargetType(field_type);
        if (effective == .unknown) continue;
        if (!resolver.sameType(effective, info.receiver_type)) continue;
        self.reportAnonymousCall(info, self.tree.firstToken(field_expr), null);
    }
}

/// Cheap syntactic check matching `anonymousCallInfo`: a call, or `try` over
/// a call, to a `T.method` field access.
fn couldBeAnonymousCall(self: *Linter, expr: Ast.Node.Index) bool {
    var node = expr;
    if (self.tree.nodeTag(node) == .@"try") {
        node = self.tree.nodeData(node).node;
    }
    switch (self.tree.nodeTag(node)) {
        .call_one, .call_one_comma, .call, .call_comma => {},
        else => return false,
    }
    var buf: [1]Ast.Node.Index = undefined;
    const call = self.tree.fullCall(&buf, node) orelse return false;
    return self.tree.nodeTag(call.ast.fn_expr) == .field_access;
}

fn structInitFieldName(self: *Linter, expr: Ast.Node.Index) ?struct {
    name: []const u8,
    token: Ast.TokenIndex,
} {
    const first = self.tree.firstToken(expr);
    if (first < 3) return null;
    if (self.tree.tokenTag(first - 1) != .equal) return null;
    if (self.tree.tokenTag(first - 2) != .identifier) return null;
    if (self.tree.tokenTag(first - 3) != .period) return null;
    const token = first - 2;
    return .{ .name = self.tree.tokenSlice(token), .token = token };
}

fn expectedValueType(self: *Linter, node: Ast.Node.Index) ?TypeResolver.TypeInfo {
    const resolver = self.type_resolver orelse return null;
    const mod_path = self.module_path orelse return null;
    switch (self.tree.nodeTag(node)) {
        .struct_init_one,
        .struct_init_one_comma,
        .struct_init_dot_two,
        .struct_init_dot_two_comma,
        .struct_init_dot,
        .struct_init_dot_comma,
        .struct_init,
        .struct_init_comma,
        => {
            var struct_buf: [2]Ast.Node.Index = undefined;
            if (self.tree.fullStructInit(&struct_buf, node)) |struct_init| {
                if (struct_init.ast.type_expr.unwrap()) |type_expr| {
                    const info = resolver.typeNodeWithSelf(mod_path, type_expr, null);
                    if (info != .unknown) return info;
                }
            }
        },
        else => {},
    }
    const parent = self.parent_map[@backingInt(node)].unwrap() orelse {
        const struct_parent = self.findStructInitParent(node) orelse return null;
        const field = self.structInitFieldName(node) orelse return null;
        const outer = self.expectedValueType(struct_parent) orelse return null;
        const info = unwrapTargetType(resolver.fieldType(outer, field.name));
        return if (info == .unknown) null else info;
    };

    switch (self.tree.nodeTag(parent)) {
        .grouped_expression, .@"try", .@"comptime" => return self.expectedValueType(parent),
        .simple_var_decl, .aligned_var_decl, .local_var_decl, .global_var_decl => {
            const vd = self.tree.fullVarDecl(parent) orelse return null;
            if (vd.ast.init_node.unwrap() != node) return null;
            const type_node = vd.ast.type_node.unwrap() orelse return null;
            const info = resolver.typeNodeInContext(mod_path, type_node, parent);
            return if (info == .unknown) null else info;
        },
        .@"return" => {
            const fn_node = self.enclosingFnNode(parent) orelse return null;
            const ret = unwrapTargetType(resolver.resolveFnReturnType(mod_path, fn_node));
            return if (ret == .unknown) null else ret;
        },
        .assign => {
            const data = self.tree.nodeData(parent).node_and_node;
            if (data[1] != node) return null;
            return self.lvalueType(data[0]);
        },
        .struct_init_one,
        .struct_init_one_comma,
        .struct_init_dot_two,
        .struct_init_dot_two_comma,
        .struct_init_dot,
        .struct_init_dot_comma,
        .struct_init,
        .struct_init_comma,
        => {
            const field = self.structInitFieldName(node) orelse return null;
            const outer = self.expectedValueType(parent) orelse return null;
            const info = unwrapTargetType(resolver.fieldType(outer, field.name));
            return if (info == .unknown) null else info;
        },
        .call_one, .call_one_comma, .call, .call_comma => {
            return self.expectedCallArgType(parent, node);
        },
        .@"orelse" => return self.expectedOrelseType(parent, node),
        .@"if" => return self.expectedIfType(parent, node),
        .switch_case_one, .switch_case_inline_one, .switch_case, .switch_case_inline => {
            return self.expectedSwitchCaseType(parent, node);
        },
        .array_init_one,
        .array_init_one_comma,
        .array_init_dot_two,
        .array_init_dot_two_comma,
        .array_init_dot,
        .array_init_dot_comma,
        .array_init,
        .array_init_comma,
        => return self.expectedArrayElementType(parent),
        .container_field_init, .container_field_align, .container_field => {
            return self.expectedContainerFieldType(parent, node);
        },
        .builtin_call_two, .builtin_call_two_comma, .builtin_call, .builtin_call_comma => {
            return self.expectedBuiltinArgType(parent, node);
        },
        .@"break" => return self.expectedBreakType(parent, node),
        else => return null,
    }
}

fn expectedCallArgType(
    self: *Linter,
    call_node: Ast.Node.Index,
    arg_node: Ast.Node.Index,
) ?TypeResolver.TypeInfo {
    const resolver = self.type_resolver orelse return null;
    var call_buf: [1]Ast.Node.Index = undefined;
    const call = self.tree.fullCall(&call_buf, call_node) orelse return null;
    const resolved = self.resolveCalledFnProto(call.ast.fn_expr) orelse return null;

    var fn_buf: [1]Ast.Node.Index = undefined;
    const fn_proto = resolved.tree.fullFnProto(&fn_buf, resolved.fn_node) orelse return null;
    var params = fn_proto.iterate(resolved.tree);
    if (self.callSkipsReceiver(call.ast.fn_expr)) _ = params.next();

    for (call.ast.params) |arg| {
        const param = params.next() orelse return null;
        if (arg != arg_node) continue;
        const type_node = param.type_expr orelse return null;
        const info = resolver.typeNodeInContext(
            resolved.module_path orelse return null,
            type_node,
            resolved.fn_node,
        );
        return if (info == .unknown) null else info;
    }
    return null;
}

fn expectedOrelseType(
    self: *Linter,
    parent: Ast.Node.Index,
    node: Ast.Node.Index,
) ?TypeResolver.TypeInfo {
    const data = self.tree.nodeData(parent).node_and_node;
    if (data[1] != node) return null;
    if (self.runtimeValueType(data[0])) |info| {
        const payload = unwrapTargetType(info);
        if (payload != .unknown) return payload;
    }
    if (self.buildOptionType(data[0])) |info| return info;
    return self.expectedValueType(parent);
}

fn expectedIfType(
    self: *Linter,
    parent: Ast.Node.Index,
    node: Ast.Node.Index,
) ?TypeResolver.TypeInfo {
    const full_if = self.tree.fullIf(parent) orelse return null;
    if (full_if.ast.then_expr != node and full_if.ast.else_expr.unwrap() != node) return null;
    return self.expectedValueType(parent);
}

fn expectedSwitchCaseType(
    self: *Linter,
    parent: Ast.Node.Index,
    node: Ast.Node.Index,
) ?TypeResolver.TypeInfo {
    const switch_node = self.parent_map[@backingInt(parent)].unwrap() orelse return null;
    const case = self.tree.fullSwitchCase(parent) orelse return null;
    if (case.ast.target_expr == node) return self.expectedValueType(switch_node);
    for (case.ast.values) |value| {
        if (value != node) continue;
        const full_switch = self.tree.fullSwitch(switch_node) orelse return null;
        return self.runtimeValueType(full_switch.ast.condition);
    }
    return null;
}

fn expectedArrayElementType(self: *Linter, parent: Ast.Node.Index) ?TypeResolver.TypeInfo {
    const resolver = self.type_resolver orelse return null;
    const mod_path = self.module_path orelse return null;
    var buf: [2]Ast.Node.Index = undefined;
    const array_init = self.tree.fullArrayInit(&buf, parent) orelse return null;

    if (array_init.ast.type_expr.unwrap()) |type_expr| {
        const array_type = self.tree.fullArrayType(type_expr) orelse return null;
        const info = resolver.typeNodeInContext(mod_path, array_type.ast.elem_type, parent);
        return if (info == .unknown) null else info;
    }

    const array_info = self.expectedValueType(parent) orelse return null;
    return switch (array_info) {
        .array => |a| if (a.child) |child| child.* else null,
        .slice => |s| if (s.child) |child| child.* else null,
        else => null,
    };
}

fn expectedContainerFieldType(
    self: *Linter,
    parent: Ast.Node.Index,
    node: Ast.Node.Index,
) ?TypeResolver.TypeInfo {
    const resolver = self.type_resolver orelse return null;
    const mod_path = self.module_path orelse return null;
    const field = self.tree.fullContainerField(parent) orelse return null;
    if (field.ast.value_expr.unwrap() != node) return null;
    const type_node = field.ast.type_expr.unwrap() orelse return null;
    const info = resolver.typeNodeInContext(mod_path, type_node, parent);
    return if (info == .unknown) null else info;
}

fn expectedBuiltinArgType(
    self: *Linter,
    parent: Ast.Node.Index,
    node: Ast.Node.Index,
) ?TypeResolver.TypeInfo {
    const resolver = self.type_resolver orelse return null;
    const mod_path = self.module_path orelse return null;
    if (!mem.eql(u8, self.tree.tokenSlice(self.tree.nodeMainToken(parent)), "@as")) {
        return null;
    }
    var buf: [2]Ast.Node.Index = undefined;
    const params = self.tree.builtinCallParams(&buf, parent) orelse return null;
    if (params.len != 2 or params[1] != node) return null;
    const info = resolver.typeNodeInContext(mod_path, params[0], parent);
    return if (info == .unknown) null else info;
}

fn expectedBreakType(
    self: *Linter,
    parent: Ast.Node.Index,
    node: Ast.Node.Index,
) ?TypeResolver.TypeInfo {
    const data = self.tree.nodeData(parent).opt_token_and_opt_node;
    if (data[1].unwrap() != node) return null;
    const label_token = data[0].unwrap() orelse return null;
    const label = self.tree.tokenSlice(label_token);

    var current = parent;
    while (self.parent_map[@backingInt(current)].unwrap()) |ancestor| {
        switch (self.tree.nodeTag(ancestor)) {
            .block, .block_semicolon, .block_two, .block_two_semicolon => {
                const block_label = self.blockLabel(ancestor) orelse {
                    current = ancestor;
                    continue;
                };
                if (mem.eql(u8, label, block_label)) {
                    return self.expectedValueType(ancestor);
                }
            },
            else => {},
        }
        current = ancestor;
    }
    return null;
}

fn blockLabel(self: *Linter, node: Ast.Node.Index) ?[]const u8 {
    const main_token = self.tree.nodeMainToken(node);
    if (main_token < 2 or self.tree.tokenTag(main_token - 1) != .colon) return null;
    return self.tree.tokenSlice(main_token - 2);
}

fn runtimeValueType(self: *Linter, node: Ast.Node.Index) ?TypeResolver.TypeInfo {
    const resolver = self.type_resolver orelse return null;
    const mod_path = self.module_path orelse return null;
    if (self.isBuiltinModeValue(node)) {
        return .{ .std_type = .{ .path = "builtin.Optimize" } };
    }
    const info = resolver.typeOf(mod_path, node);
    if (info != .unknown) return info;
    return self.lvalueType(node);
}

fn isBuiltinModeValue(self: *Linter, node: Ast.Node.Index) bool {
    if (self.tree.nodeTag(node) != .field_access) return false;
    const data = self.tree.nodeData(node).node_and_token;
    if (!mem.eql(u8, self.tree.tokenSlice(data[1]), "mode")) return false;
    if (self.tree.nodeTag(data[0]) == .identifier) {
        return mem.eql(u8, self.tree.tokenSlice(self.tree.nodeMainToken(data[0])), "builtin");
    }
    switch (self.tree.nodeTag(data[0])) {
        .builtin_call_two, .builtin_call_two_comma, .builtin_call, .builtin_call_comma => {},
        else => return false,
    }
    if (!mem.eql(u8, self.tree.tokenSlice(self.tree.nodeMainToken(data[0])), "@import")) {
        return false;
    }
    var buf: [2]Ast.Node.Index = undefined;
    const params = self.tree.builtinCallParams(&buf, data[0]) orelse return false;
    if (params.len != 1) return false;
    return mem.eql(u8, self.tree.tokenSlice(self.tree.nodeMainToken(params[0])), "\"builtin\"");
}

/// `Build.option` returns `?T`, but the resolver cannot infer the comptime
/// type argument. Recover that argument when an `orelse` value needs its type.
fn buildOptionType(self: *Linter, node: Ast.Node.Index) ?TypeResolver.TypeInfo {
    const resolver = self.type_resolver orelse return null;
    var call_buf: [1]Ast.Node.Index = undefined;
    const call = self.tree.fullCall(&call_buf, node) orelse return null;
    if (call.ast.params.len == 0) return null;
    const resolved = self.resolveCalledFnProto(call.ast.fn_expr) orelse return null;
    const mod_path = resolved.module_path orelse return null;
    if (!mem.endsWith(u8, mod_path, "std/Build.zig")) return null;

    var fn_buf: [1]Ast.Node.Index = undefined;
    const fn_proto = resolved.tree.fullFnProto(&fn_buf, resolved.fn_node) orelse return null;
    const name_token = fn_proto.name_token orelse return null;
    if (!mem.eql(u8, resolved.tree.tokenSlice(name_token), "option")) return null;
    const source_mod_path = self.module_path orelse return null;
    const info = resolver.typeNodeInContext(source_mod_path, call.ast.params[0], node);
    return if (info == .unknown) null else info;
}

fn findStructInitParent(self: *Linter, child: Ast.Node.Index) ?Ast.Node.Index {
    for (0..self.tree.nodes.len) |i| {
        const node: Ast.Node.Index = @fromBackingInt(@intCast(i));
        switch (self.tree.nodeTag(node)) {
            .struct_init_one,
            .struct_init_one_comma,
            .struct_init_dot_two,
            .struct_init_dot_two_comma,
            .struct_init_dot,
            .struct_init_dot_comma,
            .struct_init,
            .struct_init_comma,
            => {
                var buf: [2]Ast.Node.Index = undefined;
                const si = self.tree.fullStructInit(&buf, node) orelse continue;
                for (si.ast.fields) |field| {
                    if (field == child) return node;
                }
            },
            else => {},
        }
    }
    return null;
}

fn lvalueType(self: *Linter, node: Ast.Node.Index) ?TypeResolver.TypeInfo {
    const resolver = self.type_resolver orelse return null;
    const mod_path = self.module_path orelse return null;
    switch (self.tree.nodeTag(node)) {
        .identifier => {
            const name = self.tree.tokenSlice(self.tree.nodeMainToken(node));
            if (resolver.localValueType(mod_path, node, name)) |info| {
                return if (info == .unknown) null else info;
            }
            const info = resolver.typeOf(mod_path, node);
            return if (info == .unknown) null else info;
        },
        .field_access => {
            const data = self.tree.nodeData(node).node_and_token;
            const base = self.lvalueType(data[0]) orelse return null;
            const structure = derefOnce(base);
            if (structure == .unknown) return null;
            const field_name = self.tree.tokenSlice(data[1]);
            const info = resolver.fieldType(structure, field_name);
            return if (info == .unknown) null else info;
        },
        .deref => {
            const base = self.lvalueType(self.tree.nodeData(node).node) orelse return null;
            const info = derefOnce(base);
            return if (info == .unknown) null else info;
        },
        .array_access => {
            const data = self.tree.nodeData(node).node_and_node;
            const base = self.lvalueType(data[0]) orelse return null;
            return switch (base) {
                .pointer => |p| if (p.child) |c| c.* else null,
                .slice => |s| if (s.child) |c| c.* else null,
                .array => |a| if (a.child) |c| c.* else null,
                else => null,
            };
        },
        .grouped_expression => return self.lvalueType(
            self.tree.nodeData(node).node_and_token[0],
        ),
        else => return null,
    }
}

fn derefOnce(info: TypeResolver.TypeInfo) TypeResolver.TypeInfo {
    return switch (info) {
        .pointer => |p| if (p.child) |child| child.* else .unknown,
        else => info,
    };
}

/// The declaration target may be an error union or optional: `.init` still
/// resolves against the payload/child type (`var x: ?Foo = .init(...)`,
/// `fn f() !?Foo { return .init(...); }` compile). Pointers do not, so they
/// stay wrapped.
fn unwrapTargetType(info: TypeResolver.TypeInfo) TypeResolver.TypeInfo {
    var current = info;
    while (true) {
        current = switch (current) {
            .error_union => |eu| (eu.payload orelse return .unknown).*,
            .optional => |o| (o.child orelse return .unknown).*,
            else => return current,
        };
    }
}

fn enclosingFnNode(self: *Linter, node: Ast.Node.Index) ?Ast.Node.Index {
    var current = node;
    while (self.parent_map[@backingInt(current)].unwrap()) |parent| {
        if (self.tree.nodeTag(parent) == .fn_decl) return parent;
        current = parent;
    }
    return null;
}

/// Z010's fix replaces the receiver path in `Type.value` with `.value`. It
/// refuses edits across lines or comments, where deleting the path would be
/// ambiguous for the fixer.
fn declLiteralFixes(
    self: *Linter,
    receiver_node: Ast.Node.Index,
    field_token: Ast.TokenIndex,
) []const Fix {
    const first_token = self.tree.firstToken(receiver_node);
    const last_token = self.tree.lastToken(receiver_node);
    if (self.tokenLocation(first_token).line !=
        self.tokenLocation(field_token).line) return &.{};

    const receiver_end = self.tree.tokenStart(last_token) +
        self.tree.tokenSlice(last_token).len;
    const field_start = self.tree.tokenStart(field_token);
    if (field_start < receiver_end) return &.{};
    if (!mem.eql(u8, self.source[receiver_end..field_start], ".")) return &.{};

    const receiver_start = self.tree.tokenStart(first_token);
    const path_source = self.source[receiver_start..field_start];
    if (mem.find(u8, path_source, "//") != null or
        mem.find(u8, path_source, "/*") != null) return &.{};

    return self.ownFixes(&.{.{
        .start = @intCast(receiver_start),
        .end = @intCast(field_start),
        .replacement = ".",
    }});
}

/// Z038's fix adds `: T` after the variable name when the call initializes a
/// declaration, and replaces `T.` in `T.init(...)` with `.`. The edits are
/// only correct together, so a receiver path that spans lines or carries a
/// comment between its tokens gets the report without a fix.
fn anonymousMethodFixes(
    self: *Linter,
    name_token: ?Ast.TokenIndex,
    fn_expr: Ast.Node.Index,
    receiver_node: Ast.Node.Index,
    type_source: []const u8,
) []const Fix {
    const field_token = self.tree.nodeData(fn_expr).node_and_token[1];
    if (mem.findScalar(u8, type_source, '\n') != null) return &.{};

    const first_token = self.tree.firstToken(receiver_node);
    if (self.tokenLocation(first_token).line !=
        self.tokenLocation(field_token).line) return &.{};

    const last_token = self.tree.lastToken(receiver_node);
    const receiver_end = self.tree.tokenStart(last_token) +
        self.tree.tokenSlice(last_token).len;
    const field_start = self.tree.tokenStart(field_token);
    if (field_start < receiver_end) return &.{};
    if (!mem.eql(u8, self.source[receiver_end..field_start], ".")) return &.{};

    const receiver_start = self.tree.tokenStart(first_token);
    const path_source = self.source[receiver_start..field_start];
    if (mem.find(u8, path_source, "//") != null or
        mem.find(u8, path_source, "/*") != null) return &.{};

    var edits: [2]Fix = undefined;
    var count: usize = 0;
    if (name_token) |nt| {
        const name_start = self.tree.tokenStart(nt);
        const name_end = name_start + self.tree.tokenSlice(nt).len;
        const annotation = self.allocator.print(": {s}", .{type_source}) catch return &.{};
        self.trackContext(annotation);
        edits[count] = .{
            .start = @intCast(name_end),
            .end = @intCast(name_end),
            .replacement = annotation,
        };
        count += 1;
    }
    edits[count] = .{
        .start = @intCast(receiver_start),
        .end = @intCast(field_start),
        .replacement = ".",
    };
    count += 1;
    return self.ownFixes(edits[0..count]);
}

fn checkRedundantAsInVarDecl(self: *Linter, var_decl: Ast.full.VarDecl) void {
    // Need both a type annotation and an init expression
    const type_node = var_decl.ast.type_node.unwrap() orelse return;
    const init_node = var_decl.ast.init_node.unwrap() orelse return;

    // Get the declared type name
    const decl_type_name = self.getTypeNodeName(type_node) orelse return;

    // Get the @as type from init expression
    const as_type_name = self.getAsTypeName(init_node) orelse return;

    // Compare types
    if (mem.eql(u8, decl_type_name, as_type_name)) {
        const loc = self.tokenLocation(self.tree.nodeMainToken(init_node));
        self.reportWithFixes(loc, .Z018, as_type_name, self.redundantAsFixes(init_node));
    }
}

fn checkEnumFieldRedundantCast(self: *Linter, node: Ast.Node.Index) void {
    if (!self.config.isRuleEnabled(.Z018)) return;

    const parent = self.parent_map[@backingInt(node)].unwrap() orelse return;
    var cbuf: [2]Ast.Node.Index = undefined;
    const container = self.tree.fullContainerDecl(&cbuf, parent) orelse return;
    if (!mem.eql(u8, self.tree.tokenSlice(container.ast.main_token), "enum")) return;
    const arg = container.ast.arg.unwrap() orelse return;
    const backing_name = self.getTypeNodeName(arg) orelse return;

    const field = self.tree.fullContainerField(node) orelse return;
    const value = field.ast.value_expr.unwrap() orelse return;

    if (self.getAsTypeName(value)) |as_type| {
        if (!mem.eql(u8, as_type, backing_name)) return;
        const inner = self.getAsInnerExpr(value) orelse return;
        if (self.getIntCastExpr(inner)) |leaf| {
            const context = self.allocator.print("{s}\x00intcast_as", .{backing_name}) catch return;
            self.trackContext(context);
            self.reportWithFixes(
                self.tokenLocation(self.tree.nodeMainToken(value)),
                .Z018,
                context,
                self.redundantCastFixes(value, leaf),
            );
        } else {
            self.reportWithFixes(
                self.tokenLocation(self.tree.nodeMainToken(value)),
                .Z018,
                as_type,
                self.redundantAsFixes(value),
            );
        }
        return;
    }

    if (self.getIntCastExpr(value)) |leaf| {
        const context = self.allocator.print("{s}\x00intcast", .{backing_name}) catch return;
        self.trackContext(context);
        self.reportWithFixes(
            self.tokenLocation(self.tree.nodeMainToken(value)),
            .Z018,
            context,
            self.redundantCastFixes(value, leaf),
        );
    }
}

fn getAsInnerExpr(self: *Linter, node: Ast.Node.Index) ?Ast.Node.Index {
    const tag = self.tree.nodeTag(node);
    if (tag != .builtin_call_two and tag != .builtin_call_two_comma and
        tag != .builtin_call and tag != .builtin_call_comma) return null;
    if (!tokenIs(&self.tree, self.tree.nodeMainToken(node), "@as")) return null;
    var buf: [2]Ast.Node.Index = undefined;
    const params = self.tree.builtinCallParams(&buf, node) orelse return null;
    if (params.len != 2) return null;
    return params[1];
}

fn getIntCastExpr(self: *Linter, node: Ast.Node.Index) ?Ast.Node.Index {
    const tag = self.tree.nodeTag(node);
    if (tag != .builtin_call_two and tag != .builtin_call_two_comma and
        tag != .builtin_call and tag != .builtin_call_comma) return null;
    if (!tokenIs(&self.tree, self.tree.nodeMainToken(node), "@intCast")) return null;
    var buf: [2]Ast.Node.Index = undefined;
    const params = self.tree.builtinCallParams(&buf, node) orelse return null;
    if (params.len != 1) return null;
    return params[0];
}

/// Replaces a wrapper cast node with the expression inside it. Refuses
/// multi-line spans and comments in the removed wrapper.
fn redundantCastFixes(self: *Linter, node: Ast.Node.Index, expr: Ast.Node.Index) []const Fix {
    const open_token = self.tree.nodeMainToken(node);
    const close_token = self.tree.lastToken(node);
    if (self.tokenLocation(open_token).line != self.tokenLocation(close_token).line) return &.{};
    const node_start = self.tree.tokenStart(open_token);
    const node_end = self.nodeEndToken(node);
    const expr_start = self.tree.tokenStart(self.tree.firstToken(expr));
    const expr_end = self.nodeEndToken(expr);
    if (expr_start <= node_start or expr_end >= node_end) return &.{};
    if (self.containsComment(node_start, expr_start) or
        self.containsComment(expr_end, node_end)) return &.{};
    const replacement = self.source[expr_start..expr_end];
    const edits = [1]Fix{.{
        .start = @intCast(node_start),
        .end = @intCast(node_end),
        .replacement = replacement,
    }};
    return self.ownFixes(&edits);
}

const LocalBinding = union(enum) {
    param: Ast.full.FnProto.Param,
    var_decl: Ast.full.VarDecl,
};

fn checkRedundantComptimeAll(self: *Linter) void {
    if (!self.config.isRuleEnabled(.Z045)) return;
    if (mem.find(u8, self.source, "comptime") == null) return;
    for (0..self.tree.nodes.len) |i| {
        const node: Ast.Node.Index = @fromBackingInt(@intCast(i));
        if (self.tree.nodeTag(node) != .@"comptime") continue;
        self.checkRedundantComptime(node);
    }
}

/// Z045: a `comptime` annotation is redundant when the expression is always
/// evaluated at comptime: its value is already known, it is an argument to a
/// comptime parameter, the call returns a comptime-only type, or the enclosing
/// function body already runs at comptime because it returns `type`.
fn checkRedundantComptime(self: *Linter, node: Ast.Node.Index) void {
    if (!self.config.isRuleEnabled(.Z045)) return;
    const inner = self.tree.nodeData(node).node;
    // `comptime { ... }` introduces a comptime scope rather than annotating a
    // value. Its body is checked from the outside.
    switch (self.tree.nodeTag(inner)) {
        .block, .block_two, .block_semicolon, .block_two_semicolon => return,
        else => {},
    }
    if (!self.isComptimeExpr(inner, 0) and !self.inComptimeContext(node)) return;
    self.reportWithFixes(
        self.tokenLocation(self.tree.nodeMainToken(node)),
        .Z045,
        "",
        self.redundantComptimeFixes(node, inner),
    );
}

fn redundantComptimeFixes(self: *Linter, node: Ast.Node.Index, inner: Ast.Node.Index) []const Fix {
    const kw_token = self.tree.nodeMainToken(node);
    const keep_token = self.tree.firstToken(inner);
    const start = self.tree.tokenStart(kw_token);
    const end = self.tree.tokenStart(keep_token);
    const kw_end = start + self.tree.tokenSlice(kw_token).len;
    if (kw_end > end or end > self.source.len) return &.{};
    if (self.tokenLocation(kw_token).line != self.tokenLocation(keep_token).line) return &.{};
    for (self.source[kw_end..end]) |c| {
        if (c != ' ' and c != '\t') return &.{};
    }
    const edits = [1]Fix{.{
        .start = @intCast(start),
        .end = @intCast(end),
        .replacement = "",
    }};
    return self.ownFixes(&edits);
}

/// True when the expression is already evaluated at comptime from its syntax
/// and the visible bindings alone. Calls and blocks are not included unless
/// their result type forces comptime evaluation.
fn isComptimeExpr(self: *Linter, node: Ast.Node.Index, depth: u8) bool {
    if (depth > 16) return false;
    const tag = self.tree.nodeTag(node);
    switch (tag) {
        .number_literal,
        .string_literal,
        .multiline_string_literal,
        .char_literal,
        .enum_literal,
        .error_value,
        .unreachable_literal,
        .anyframe_literal,
        .@"comptime",
        .container_decl,
        .container_decl_trailing,
        .container_decl_two,
        .container_decl_two_trailing,
        .container_decl_arg,
        .container_decl_arg_trailing,
        .tagged_union,
        .tagged_union_trailing,
        .tagged_union_two,
        .tagged_union_two_trailing,
        .tagged_union_enum_tag,
        .tagged_union_enum_tag_trailing,
        .error_set_decl,
        .optional_type,
        .array_type,
        .array_type_sentinel,
        .ptr_type_aligned,
        .ptr_type_sentinel,
        .ptr_type,
        .ptr_type_bit_range,
        .error_union,
        .fn_proto_simple,
        .fn_proto_multi,
        .fn_proto_one,
        .fn_proto,
        .anyframe_type,
        => return true,
        .identifier => return self.isComptimeIdentifier(node, depth + 1),
        .grouped_expression, .unwrap_optional => {
            const data = self.tree.nodeData(node).node_and_token;
            return self.isComptimeExpr(data[0], depth + 1);
        },
        .bool_not, .negation, .bit_not, .negation_wrap => {
            return self.isComptimeExpr(self.tree.nodeData(node).node, depth + 1);
        },
        .field_access => {
            const data = self.tree.nodeData(node).node_and_token;
            return self.isComptimeExpr(data[0], depth + 1);
        },
        .array_access,
        .slice_open,
        .@"orelse",
        .equal_equal,
        .bang_equal,
        .less_than,
        .greater_than,
        .less_or_equal,
        .greater_or_equal,
        .bool_and,
        .bool_or,
        .bit_and,
        .bit_xor,
        .bit_or,
        .div,
        .mod,
        .mul,
        .mul_wrap,
        .mul_sat,
        .add,
        .sub,
        .add_wrap,
        .sub_wrap,
        .add_sat,
        .sub_sat,
        .shl,
        .shl_sat,
        .shr,
        .array_cat,
        => {
            const data = self.tree.nodeData(node).node_and_node;
            return self.isComptimeExpr(data[0], depth + 1) and
                self.isComptimeExpr(data[1], depth + 1);
        },
        .builtin_call_two, .builtin_call_two_comma, .builtin_call, .builtin_call_comma => {
            const main = self.tree.nodeMainToken(node);
            if (tokenIs(&self.tree, main, "@TypeOf")) return true;
            var buf: [2]Ast.Node.Index = undefined;
            const params = self.tree.builtinCallParams(&buf, node) orelse return false;
            for (params) |param| {
                if (!self.isComptimeExpr(param, depth + 1)) return false;
            }
            return true;
        },
        .call_one, .call_one_comma, .call, .call_comma => {
            return self.callReturnsComptimeOnly(node);
        },
        else => return false,
    }
}

fn isComptimeIdentifier(self: *Linter, node: Ast.Node.Index, depth: u8) bool {
    const name = tokenText(&self.tree, self.tree.nodeMainToken(node));
    if (mem.eql(u8, name, "true") or mem.eql(u8, name, "false") or
        mem.eql(u8, name, "null") or mem.eql(u8, name, "undefined"))
    {
        return true;
    }
    if (isBuiltinType(name)) return true;

    if (self.findLocalBinding(node, name)) |binding| {
        switch (binding) {
            .param => |param| return self.paramIsComptime(&self.tree, param),
            .var_decl => |var_decl| {
                if (var_decl.comptime_token != null) return true;
                if (self.tree.tokenTag(var_decl.ast.mut_token) == .keyword_var) return false;
                const init_node = var_decl.ast.init_node.unwrap() orelse return false;
                return self.isComptimeExpr(init_node, depth + 1);
            },
        }
    }
    return self.rootDeclComptime(name) orelse false;
}

fn findLocalBinding(self: *Linter, use_site: Ast.Node.Index, name: []const u8) ?LocalBinding {
    var current = use_site;
    while (true) {
        const parent = self.parent_map[@backingInt(current)].unwrap() orelse break;
        switch (self.tree.nodeTag(parent)) {
            .block, .block_semicolon => {
                var buf: [2]Ast.Node.Index = undefined;
                if (self.tree.blockStatements(&buf, parent)) |stmts| {
                    if (self.findLocalDeclIn(stmts, use_site, name)) |var_decl| {
                        return .{ .var_decl = var_decl };
                    }
                }
            },
            .block_two, .block_two_semicolon => {
                const data = self.tree.nodeData(parent).opt_node_and_opt_node;
                var stmts: [2]Ast.Node.Index = undefined;
                var len: usize = 0;
                if (data[0].unwrap()) |stmt| {
                    stmts[len] = stmt;
                    len += 1;
                }
                if (data[1].unwrap()) |stmt| {
                    stmts[len] = stmt;
                    len += 1;
                }
                if (self.findLocalDeclIn(stmts[0..len], use_site, name)) |var_decl| {
                    return .{ .var_decl = var_decl };
                }
            },
            .fn_decl => {
                if (self.findParamByName(parent, name)) |param| return .{ .param = param };
                break;
            },
            else => {},
        }
        current = parent;
    }
    return null;
}

fn findLocalDeclIn(
    self: *Linter,
    stmts: []const Ast.Node.Index,
    use_site: Ast.Node.Index,
    name: []const u8,
) ?Ast.full.VarDecl {
    const use_token = self.tree.nodeMainToken(use_site);
    for (stmts) |stmt| {
        const var_decl = self.tree.fullVarDecl(stmt) orelse continue;
        if (!tokenIs(&self.tree, var_decl.ast.mut_token + 1, name)) continue;
        if (self.tree.nodeMainToken(stmt) > use_token) continue;
        return var_decl;
    }
    return null;
}

fn findParamByName(
    self: *Linter,
    fn_decl: Ast.Node.Index,
    name: []const u8,
) ?Ast.full.FnProto.Param {
    var proto_buf: [1]Ast.Node.Index = undefined;
    const fn_proto = self.tree.fullFnProto(&proto_buf, fn_decl) orelse return null;
    var it = fn_proto.iterate(&self.tree);
    while (it.next()) |param| {
        const name_token = param.name_token orelse continue;
        if (!tokenIs(&self.tree, name_token, name)) continue;
        return param;
    }
    return null;
}

fn rootDeclComptime(self: *Linter, name: []const u8) ?bool {
    const root_node: Ast.Node.Index = blk: {
        if (self.module_decl_index) |idx| {
            const root = idx.roots.get(name) orelse return null;
            break :blk root.node;
        }
        for (self.tree.rootDecls()) |decl| {
            switch (self.tree.nodeTag(decl)) {
                .fn_decl => {
                    var buf: [1]Ast.Node.Index = undefined;
                    const proto = self.tree.fullFnProto(&buf, decl) orelse continue;
                    const name_token = proto.name_token orelse continue;
                    if (!tokenIs(&self.tree, name_token, name)) continue;
                    break :blk decl;
                },
                .simple_var_decl, .aligned_var_decl, .local_var_decl, .global_var_decl => {
                    const var_decl = self.tree.fullVarDecl(decl) orelse continue;
                    if (!tokenIs(&self.tree, var_decl.ast.mut_token + 1, name)) continue;
                    break :blk decl;
                },
                else => continue,
            }
        }
        return null;
    };
    if (self.tree.nodeTag(root_node) == .fn_decl) return true;
    const var_decl = self.tree.fullVarDecl(root_node) orelse return null;
    return self.tree.tokenTag(var_decl.ast.mut_token) == .keyword_const;
}

fn paramIsComptime(_: *Linter, tree: *const Ast, param: Ast.full.FnProto.Param) bool {
    if (param.comptime_noalias) |token| {
        if (tree.tokenTag(token) == .keyword_comptime) return true;
    }
    const type_node = param.type_expr orelse return false;
    if (tree.nodeTag(type_node) != .identifier) return false;
    return tokenIs(tree, tree.nodeMainToken(type_node), "type");
}

fn callReturnsComptimeOnly(self: *Linter, call_node: Ast.Node.Index) bool {
    var call_buf: [1]Ast.Node.Index = undefined;
    const call = self.tree.fullCall(&call_buf, call_node) orelse return false;
    const resolved = self.resolveCalledFnProto(call.ast.fn_expr) orelse return false;
    var proto_buf: [1]Ast.Node.Index = undefined;
    const proto = resolved.tree.fullFnProto(&proto_buf, resolved.fn_node) orelse return false;
    const ret = proto.ast.return_type.unwrap() orelse return false;
    return isComptimeOnlyTypeNode(resolved.tree, ret);
}

fn isComptimeOnlyTypeNode(tree: *const Ast, node: Ast.Node.Index) bool {
    if (tree.nodeTag(node) != .identifier) return false;
    const token = tree.nodeMainToken(node);
    return tokenIs(tree, token, "type") or
        tokenIs(tree, token, "comptime_int") or
        tokenIs(tree, token, "comptime_float");
}

/// True when the annotation is nested in a context that already evaluates at
/// comptime: another `comptime`, a call argument for a comptime parameter or a
/// comptime-only return type, or the body of a function that returns `type`.
fn inComptimeContext(self: *Linter, node: Ast.Node.Index) bool {
    var current = node;
    var in_body = false;
    while (true) {
        const parent = self.parent_map[@backingInt(current)].unwrap() orelse break;
        switch (self.tree.nodeTag(parent)) {
            .@"comptime" => return true,
            .block, .block_semicolon, .block_two, .block_two_semicolon => in_body = true,
            .fn_decl => {
                if (in_body) {
                    var proto_buf: [1]Ast.Node.Index = undefined;
                    const proto = self.tree.fullFnProto(&proto_buf, parent) orelse return false;
                    const ret = proto.ast.return_type.unwrap() orelse return false;
                    return isComptimeOnlyTypeNode(&self.tree, ret);
                }
            },
            .call, .call_comma, .call_one, .call_one_comma => {
                if (self.callArgIsComptime(parent, current) or
                    self.callReturnsComptimeOnly(parent)) return true;
            },
            else => {},
        }
        current = parent;
    }
    return false;
}

fn callArgIsComptime(self: *Linter, call_node: Ast.Node.Index, child: Ast.Node.Index) bool {
    var call_buf: [1]Ast.Node.Index = undefined;
    const call = self.tree.fullCall(&call_buf, call_node) orelse return false;
    var arg_index: usize = 0;
    var found = false;
    for (call.ast.params, 0..) |param, i| {
        if (param == child) {
            arg_index = i;
            found = true;
            break;
        }
    }
    if (!found) return false;

    const resolved = self.resolveCalledFnProto(call.ast.fn_expr) orelse return false;
    var proto_buf: [1]Ast.Node.Index = undefined;
    const proto = resolved.tree.fullFnProto(&proto_buf, resolved.fn_node) orelse return false;
    var it = proto.iterate(resolved.tree);
    if (self.callSkipsReceiver(call.ast.fn_expr)) _ = it.next();
    var param_index: usize = 0;
    while (it.next()) |param| : (param_index += 1) {
        if (param_index == arg_index) return self.paramIsComptime(resolved.tree, param);
    }
    return false;
}

fn trackImportBinding(
    self: *Linter,
    node: Ast.Node.Index,
    var_decl: Ast.full.VarDecl,
    name_token: Ast.TokenIndex,
) void {
    const init_node = var_decl.ast.init_node.unwrap() orelse return;

    // Check if this is a @import call
    const init_tag = self.tree.nodeTag(init_node);
    if (init_tag != .builtin_call_two and init_tag != .builtin_call_two_comma) return;
    const main_token = self.tree.nodeMainToken(init_node);
    if (!tokenIs(&self.tree, main_token, "@import")) return;

    const name = tokenText(&self.tree, name_token);
    const is_discard = mem.eql(u8, name, "_");
    const is_pub = self.isPublicDecl(node);

    self.import_bindings.put(self.allocator, name, .{
        .name_token = name_token,
        .node = node,
        .is_pub = is_pub,
        .is_discard = is_discard,
        // ziglint-ignore: Z026 -- import tracking must survive OOM mid-lint
    }) catch {};
}

fn trackContainerDecl(
    self: *Linter,
    node: Ast.Node.Index,
    name_token: Ast.TokenIndex,
    is_import: bool,
) void {
    if (!self.config.isRuleEnabled(.Z037)) return;
    if (!self.isContainerScopedDecl(node)) return;

    var current = node;
    while (self.parent_map[@backingInt(current)].unwrap()) |parent| {
        if (self.tree.nodeTag(parent) == .test_decl) return;
        current = parent;
    }

    const decl: ContainerDecl = .{
        .node = node,
        .name_token = name_token,
        .is_import = is_import,
    };
    // ziglint-ignore: Z026 -- declaration tracking must survive OOM mid-lint
    self.container_decls.append(self.allocator, decl) catch {};
}

fn checkDupeImport(
    self: *Linter,
    var_decl: Ast.full.VarDecl,
    name_token: Ast.TokenIndex,
    node: Ast.Node.Index,
) void {
    const init_node = var_decl.ast.init_node.unwrap() orelse return;

    // Check if this is a @import call
    const init_tag = self.tree.nodeTag(init_node);
    if (init_tag != .builtin_call_two and init_tag != .builtin_call_two_comma) return;
    const main_token = self.tree.nodeMainToken(init_node);
    if (!tokenIs(&self.tree, main_token, "@import")) return;

    // Get the import argument
    var buf: [2]Ast.Node.Index = undefined;
    const params = self.tree.builtinCallParams(&buf, init_node) orelse return;
    if (params.len == 0) return;

    const arg_token = self.tree.nodeMainToken(params[0]);
    const import_path = self.tree.tokenSlice(arg_token);

    // Check for duplicate
    if (self.seen_imports.get(import_path)) |_| {
        const loc = self.tokenLocation(name_token);
        // Deleting the duplicate is only safe when nothing refers to its name;
        // a used second binding would leave dangling references.
        const name = self.tree.tokenSlice(name_token);
        const fixes: []const Fix = if (self.used_identifiers.contains(name))
            &.{}
        else
            self.declarationDeletionFixes(node);
        self.reportWithFixes(loc, .Z007, import_path, fixes);
    } else {
        // ziglint-ignore: Z026 -- import tracking must survive OOM mid-lint
        self.seen_imports.put(self.allocator, import_path, name_token) catch {};
    }
}

fn checkReturn(self: *Linter, node: Ast.Node.Index) void {
    const return_expr = self.tree.nodeData(node).opt_node.unwrap() orelse return;
    self.checkRedundantType(return_expr, true);

    if (self.rule_timer != null and self.io != null) {
        const start = timerRead(self.io.?, self.rule_timer.?);
        self.checkReturnTry(node, return_expr);
        self.trackRuleTime(.Z017, timerRead(self.io.?, self.rule_timer.?) - start);
    } else {
        self.checkReturnTry(node, return_expr);
    }

    self.checkRedundantAsInReturn(node, return_expr);
}

fn checkReturnTry(self: *Linter, return_node: Ast.Node.Index, return_expr: Ast.Node.Index) void {
    // Check if the return expression is a try
    if (self.tree.nodeTag(return_expr) != .@"try") return;

    // Get the inner expression being tried
    const try_expr = self.tree.nodeData(return_expr).node;
    const expr_source = self.getNodeSource(try_expr);
    const truncated = truncateExpr(expr_source);

    const loc = self.tokenLocation(self.tree.nodeMainToken(return_node));
    self.report(loc, .Z017, truncated);
}

fn checkCatchReturnAll(self: *Linter) void {
    if (!self.config.isRuleEnabled(.Z025)) return;
    for (0..self.tree.nodes.len) |i| {
        const node: Ast.Node.Index = @fromBackingInt(@intCast(i));
        if (self.tree.nodeTag(node) != .@"catch") continue;

        const data = self.tree.nodeData(node).node_and_node;

        // Must have a capture payload: `catch |err|`
        const catch_token = self.tree.nodeMainToken(node);
        const pipe_token = catch_token + 1;
        if (self.tree.tokenTag(pipe_token) != .pipe) continue;

        const payload_token = pipe_token + 1;
        const payload_name = self.tree.tokenSlice(payload_token);

        const body = data[1];
        const form: ?CatchRethrowForm = switch (self.tree.nodeTag(body)) {
            .@"return" => self.returnRethrowsPayload(body, payload_name),
            .block_two, .block_two_semicolon, .block, .block_semicolon => blk: {
                const expr = self.switchCaseReturnExpr(body) orelse break :blk null;
                break :blk self.returnExprRethrowsPayload(expr, payload_name);
            },
            .@"switch", .switch_comma => blk: {
                const ok = self.switchRethrowsPayload(body, payload_name, .returns);
                break :blk if (ok) .switch_form else null;
            },
            else => null,
        };
        const rethrow_form = form orelse continue;

        const loc = self.tokenLocation(catch_token);
        const context = if (rethrow_form == .switch_form)
            self.catchSwitchContext(payload_name)
        else
            payload_name;
        self.reportWithFixes(loc, .Z025, context, self.catchTryFixes(node, data[0]));
    }
}

const CatchRethrowForm = enum { direct, switch_form };

/// Whether `return_node` returns the catch payload unchanged, either directly
/// or through a switch whose prongs evaluate to the matched error.
fn returnRethrowsPayload(
    self: *Linter,
    return_node: Ast.Node.Index,
    payload_name: []const u8,
) ?CatchRethrowForm {
    const return_expr = self.tree.nodeData(return_node).opt_node.unwrap() orelse return null;
    return self.returnExprRethrowsPayload(return_expr, payload_name);
}

fn returnExprRethrowsPayload(
    self: *Linter,
    return_expr: Ast.Node.Index,
    payload_name: []const u8,
) ?CatchRethrowForm {
    switch (self.tree.nodeTag(return_expr)) {
        .identifier => {
            const return_name = self.tree.tokenSlice(self.tree.nodeMainToken(return_expr));
            return if (mem.eql(u8, payload_name, return_name)) .direct else null;
        },
        .@"switch", .switch_comma => {
            return if (self.switchRethrowsPayload(return_expr, payload_name, .value))
                .switch_form
            else
                null;
        },
        else => return null,
    }
}

const SwitchProngMode = enum {
    /// Prongs are `return <error>` statements, as in `catch |e| switch (e) { ... }`.
    returns,
    /// Prong bodies are the error values themselves, as in `catch |e| return switch (e) { ... }`.
    value,
};

/// Whether `switch (err)` returns the matched error unchanged on every prong.
fn switchRethrowsPayload(
    self: *Linter,
    switch_node: Ast.Node.Index,
    payload_name: []const u8,
    mode: SwitchProngMode,
) bool {
    const full_switch = self.tree.fullSwitch(switch_node) orelse return false;

    const condition = full_switch.ast.condition;
    if (self.tree.nodeTag(condition) != .identifier) return false;
    const condition_name = self.tree.tokenSlice(self.tree.nodeMainToken(condition));
    if (!mem.eql(u8, condition_name, payload_name)) return false;

    if (full_switch.ast.cases.len == 0) return false;

    for (full_switch.ast.cases) |case_node| {
        const case = self.tree.fullSwitchCase(case_node) orelse return false;
        if (!self.switchCaseRethrowsPayload(case, payload_name, mode)) return false;
    }
    return true;
}

fn switchCaseRethrowsPayload(
    self: *Linter,
    case: Ast.full.SwitchCase,
    payload_name: []const u8,
    mode: SwitchProngMode,
) bool {
    var prong_name: ?[]const u8 = null;
    if (case.payload_token) |token| {
        if (self.tree.tokenTag(token) != .identifier) return false;
        prong_name = self.tree.tokenSlice(token);
    }

    const expr = switch (mode) {
        .returns => self.switchCaseReturnExpr(case.ast.target_expr) orelse return false,
        .value => case.ast.target_expr,
    };

    switch (self.tree.nodeTag(expr)) {
        .identifier => {
            const name = self.tree.tokenSlice(self.tree.nodeMainToken(expr));
            if (mem.eql(u8, name, payload_name)) return true;
            if (prong_name) |prong| return mem.eql(u8, name, prong);
            return false;
        },
        .error_value => {
            // An else prong could return one named error for any remaining
            // error, so it only proves identity when it returns the payload.
            if (case.ast.values.len == 0) return false;
            const returned = self.errorValueName(expr) orelse return false;
            for (case.ast.values) |value| {
                const matched = self.errorValueName(value) orelse return false;
                if (!mem.eql(u8, matched, returned)) return false;
            }
            return true;
        },
        else => return false,
    }
}

/// Unwraps a prong's `return <expr>` payload, allowing a single-statement block.
fn switchCaseReturnExpr(self: *Linter, target: Ast.Node.Index) ?Ast.Node.Index {
    var node = target;
    switch (self.tree.nodeTag(node)) {
        .block_two, .block_two_semicolon, .block, .block_semicolon => {
            var buf: [2]Ast.Node.Index = undefined;
            const stmts = self.tree.blockStatements(&buf, node) orelse return null;
            if (stmts.len != 1) return null;
            node = stmts[0];
        },
        else => {},
    }
    if (self.tree.nodeTag(node) != .@"return") return null;
    return self.tree.nodeData(node).opt_node.unwrap();
}

fn errorValueName(self: *Linter, node: Ast.Node.Index) ?[]const u8 {
    if (self.tree.nodeTag(node) != .error_value) return null;
    const name_token = self.tree.nodeMainToken(node) + 2;
    if (self.tree.tokenTag(name_token) != .identifier) return null;
    return self.tree.tokenSlice(name_token);
}

/// Z025's switch form uses a null-separated context so its message differs.
fn catchSwitchContext(self: *Linter, payload_name: []const u8) []const u8 {
    const context = self.allocator.print(
        "{s}\x00switch",
        .{payload_name},
    ) catch return payload_name;
    self.trackContext(context);
    return context;
}

/// Z043: a statement-level switch or if whose branches all return can return
/// its value once instead. The fix moves `return` in front of the construct and
/// strips the per-branch returns.
fn checkBranchReturns(self: *Linter, node: Ast.Node.Index) void {
    if (!self.config.isRuleEnabled(.Z043)) return;

    if (self.parent_map.len == 0) return;
    const parent = self.parent_map[@backingInt(node)].unwrap() orelse return;
    switch (self.tree.nodeTag(parent)) {
        .block, .block_semicolon, .block_two, .block_two_semicolon => {},
        else => return,
    }

    var fixes: std.ArrayList(Fix) = .empty;
    defer fixes.deinit(self.allocator);
    var fixable = true;

    const kind: []const u8 = switch (self.tree.nodeTag(node)) {
        .@"switch", .switch_comma => blk: {
            const full_switch = self.tree.fullSwitch(node) orelse return;
            if (full_switch.label_token != null) return;
            if (full_switch.ast.cases.len == 0) return;
            for (full_switch.ast.cases) |case_node| {
                const case = self.tree.fullSwitchCase(case_node) orelse return;
                if (!self.collectBranchReturn(case.ast.target_expr, &fixes, &fixable)) return;
            }
            break :blk "switch";
        },
        .@"if" => blk: {
            const full_if = self.tree.fullIf(node) orelse return;
            const else_expr = full_if.ast.else_expr.unwrap() orelse return;
            if (!self.collectBranchReturn(full_if.ast.then_expr, &fixes, &fixable)) return;
            if (!self.collectBranchReturn(else_expr, &fixes, &fixable)) return;
            break :blk "if";
        },
        else => return,
    };

    const loc = self.tokenLocation(self.tree.nodeMainToken(node));

    if (!fixable) {
        self.report(loc, .Z043, kind);
        return;
    }

    const node_start: u32 = @intCast(self.tree.tokenStart(self.tree.firstToken(node)));
    const node_end: u32 = @intCast(self.nodeEndToken(node));

    // Insertion at the start precedes every branch edit in source order.
    fixes.insert(self.allocator, 0, .{
        .start = node_start,
        .end = node_start,
        .replacement = "return ",
    }) catch {
        self.report(loc, .Z043, kind);
        return;
    };

    if (!self.hasFollowingSemicolon(node_end)) {
        fixes.append(self.allocator, .{
            .start = node_end,
            .end = node_end,
            .replacement = ";",
        }) catch {
            self.report(loc, .Z043, kind);
            return;
        };
    }

    self.reportWithFixes(loc, .Z043, kind, self.ownFixes(fixes.items));
}

fn hasFollowingSemicolon(self: *Linter, offset: u32) bool {
    var i: usize = offset;
    while (i < self.source.len) : (i += 1) {
        switch (self.source[i]) {
            ' ', '\t', '\r', '\n' => {},
            ';' => return true,
            else => return false,
        }
    }
    return false;
}

/// True when `branch` returns on every path. Each per-branch `return` wrapper
/// gets one edit that replaces the wrapper with its expression source.
fn collectBranchReturn(
    self: *Linter,
    branch: Ast.Node.Index,
    fixes: *std.ArrayList(Fix),
    fixable: *bool,
) bool {
    switch (self.tree.nodeTag(branch)) {
        .@"return" => return self.collectReturnFix(branch, branch, fixes, fixable),
        .block_two, .block_two_semicolon, .block, .block_semicolon => {
            var buf: [2]Ast.Node.Index = undefined;
            const stmts = self.tree.blockStatements(&buf, branch) orelse return false;
            if (stmts.len != 1) return false;
            if (self.tree.nodeTag(stmts[0]) != .@"return") return false;
            return self.collectReturnFix(branch, stmts[0], fixes, fixable);
        },
        .@"if" => {
            const full_if = self.tree.fullIf(branch) orelse return false;
            const else_expr = full_if.ast.else_expr.unwrap() orelse return false;
            return self.collectBranchReturn(full_if.ast.then_expr, fixes, fixable) and
                self.collectBranchReturn(else_expr, fixes, fixable);
        },
        .@"switch", .switch_comma => {
            const full_switch = self.tree.fullSwitch(branch) orelse return false;
            if (full_switch.ast.cases.len == 0) return false;
            for (full_switch.ast.cases) |case_node| {
                const case = self.tree.fullSwitchCase(case_node) orelse return false;
                if (!self.collectBranchReturn(case.ast.target_expr, fixes, fixable)) return false;
            }
            return true;
        },
        else => return false,
    }
}

fn collectReturnFix(
    self: *Linter,
    outer: Ast.Node.Index,
    return_node: Ast.Node.Index,
    fixes: *std.ArrayList(Fix),
    fixable: *bool,
) bool {
    const expr = self.tree.nodeData(return_node).opt_node.unwrap() orelse return false;

    const outer_start = self.tree.tokenStart(self.tree.firstToken(outer));
    const outer_end = self.nodeEndToken(outer);
    const expr_start = self.tree.tokenStart(self.tree.firstToken(expr));
    const expr_end = self.nodeEndToken(expr);

    // A comment in the discarded wrapper would be lost, so keep the report
    // and skip the edit.
    if (self.containsComment(outer_start, expr_start) or
        self.containsComment(expr_end, outer_end))
    {
        fixable.* = false;
    } else {
        fixes.append(self.allocator, .{
            .start = @intCast(outer_start),
            .end = @intCast(outer_end),
            .replacement = self.source[expr_start..expr_end],
        }) catch {
            fixable.* = false;
        };
    }
    return true;
}

fn containsComment(self: *Linter, start: usize, end: usize) bool {
    if (start >= end or end > self.source.len) return false;
    const text = self.source[start..end];
    return mem.find(u8, text, "//") != null or mem.find(u8, text, "/*") != null;
}

/// Z025's fix replaces the whole `catch |e| return e` or switch tail with `try`
/// in front of the operand. Only operands that bind tighter than `try` qualify;
/// moving `try` inside a binary expression would change meaning.
fn catchTryFixes(self: *Linter, node: Ast.Node.Index, operand: Ast.Node.Index) []const Fix {
    if (!bindsTighterThanTry(self.tree.nodeTag(operand))) return &.{};

    // `return foo() catch |e| return e` already reads as intent, and `return
    // try foo()` is exactly what Z017 asks to hoist. Leave the interaction to
    // the user instead of trading one diagnostic for another.
    if (self.parent_map.len > 0) {
        if (self.parent_map[@backingInt(node)].unwrap()) |parent| {
            if (self.tree.nodeTag(parent) == .@"return") return &.{};
        }
    }

    const insert_at = self.tree.tokenStart(self.tree.firstToken(operand));
    const delete_from = self.nodeEndToken(operand);
    const delete_to = self.nodeEndToken(node);
    if (delete_to <= delete_from) return &.{};

    const edits = [2]Fix{
        .{ .start = @intCast(insert_at), .end = @intCast(insert_at), .replacement = "try " },
        .{ .start = @intCast(delete_from), .end = @intCast(delete_to), .replacement = "" },
    };
    return self.ownFixes(&edits);
}

/// Whether `try <expr>` parses as applying to the whole expression. Binary
/// operators, `orelse`, blocks and control flow all bind looser than `try`.
fn bindsTighterThanTry(tag: Ast.Node.Tag) bool {
    return switch (tag) {
        .identifier,
        .number_literal,
        .string_literal,
        .char_literal,
        .call,
        .call_comma,
        .call_one,
        .call_one_comma,
        .field_access,
        .array_access,
        .deref,
        .unwrap_optional,
        .grouped_expression,
        .builtin_call_two,
        .builtin_call_two_comma,
        .builtin_call,
        .builtin_call_comma,
        => true,
        else => false,
    };
}

fn checkEmptyCatchAll(self: *Linter) void {
    if (!self.config.isRuleEnabled(.Z026)) return;
    for (0..self.tree.nodes.len) |i| {
        const node: Ast.Node.Index = @fromBackingInt(@intCast(i));
        if (self.tree.nodeTag(node) != .@"catch") continue;

        const data = self.tree.nodeData(node).node_and_node;
        const rhs = data[1];

        if (!self.isEmptyBlock(rhs)) continue;

        // Skip if under a defer node
        if (self.isUnderDefer(node)) continue;

        const catch_token = self.tree.nodeMainToken(node);
        const loc = self.tokenLocation(catch_token);
        self.report(loc, .Z026, "");
    }
}

fn checkInstanceDeclAccess(self: *Linter) void {
    if (!self.config.isRuleEnabled(.Z027)) return;
    const resolver = self.type_resolver orelse return;
    const mod_path = self.module_path orelse return;

    for (0..self.tree.nodes.len) |i| {
        const node: Ast.Node.Index = @fromBackingInt(@intCast(i));
        if (self.tree.nodeTag(node) != .field_access) continue;

        const data = self.tree.nodeData(node).node_and_token;
        const lhs_node = data[0];
        const field_token = data[1];
        const field_name = tokenText(&self.tree, field_token);

        const lhs_type = resolver.typeOf(mod_path, lhs_node);
        if (lhs_type != .user_type) continue;
        if (resolver.isTypeRef(mod_path, lhs_node)) continue;
        if (!resolver.isContainerLevelDecl(lhs_type, field_name)) continue;

        const type_name = switch (lhs_type) {
            .user_type => |u| u.name,
            else => continue,
        };

        const loc = self.tokenLocation(field_token);
        const context = self.allocator.print("{s}\x00{s}", .{
            field_name, type_name,
        }) catch continue;
        self.trackContext(context);
        self.report(loc, .Z027, context);
    }
}

/// Z034: `writer.print("literal", .{})` performs no formatting. On an
/// `Io.Writer`, `writeAll` states the intent directly.
///
/// The receiver must resolve to `std.Io.Writer`. An unresolved receiver is
/// skipped: custom `print` methods (for example `std.json.Stringify.print`)
/// have the same call shape but no `writeAll` alternative.
fn checkPrintLiteralArgs(self: *Linter) void {
    if (!self.config.isRuleEnabled(.Z034)) return;

    for (0..self.tree.nodes.len) |i| {
        const node: Ast.Node.Index = @fromBackingInt(@intCast(i));
        const tag = self.tree.nodeTag(node);
        if (tag != .call and tag != .call_comma) continue;

        var call_buf: [1]Ast.Node.Index = undefined;
        const call = self.tree.fullCall(&call_buf, node) orelse continue;
        if (call.ast.params.len != 2) continue;

        const callee = call.ast.fn_expr;
        if (self.tree.nodeTag(callee) != .field_access) continue;
        const callee_data = self.tree.nodeData(callee).node_and_token;
        const method_token = callee_data[1];
        if (!mem.eql(u8, self.tree.tokenSlice(method_token), "print")) continue;

        if (!self.isFormatlessStringLiteral(call.ast.params[0])) continue;
        if (!self.isEmptyArgsTuple(call.ast.params[1])) continue;
        if (!self.isIoWriterExpr(node, callee_data[0])) continue;

        const loc = self.tokenLocation(method_token);
        self.reportWithFixes(loc, .Z034, "", self.printLiteralFixes(method_token, call.ast.params));
    }
}

/// Z034's fix renames the method and drops the args tuple in one edit set.
/// Doing only one of the two would leave a call that parses but is wrong, so
/// both edits ride on the same diagnostic.
fn printLiteralFixes(
    self: *Linter,
    method_token: Ast.TokenIndex,
    params: []const Ast.Node.Index,
) []const Fix {
    // `print` collapses escaped braces: `print("{{}}", .{})` writes `{}`, while
    // `writeAll("{{}}")` writes `{{}}`. Only a literal with no braces at all is
    // interchangeable.
    const literal = self.getNodeSource(params[0]);
    if (mem.findAny(u8, literal, "{}") != null) return &.{};

    const method_start = self.tree.tokenStart(method_token);
    const method_end = method_start + self.tree.tokenSlice(method_token).len;

    const args_start = self.nodeEndToken(params[0]);
    var args_end = self.nodeEndToken(params[1]);
    if (args_end <= args_start) return &.{};

    // Swallow a trailing comma after the args tuple, so a call written across
    // several lines collapses instead of keeping a dangling separator.
    var probe = args_end;
    while (probe < self.source.len and isSpaceTab(self.source[probe])) probe += 1;
    if (probe < self.source.len and self.source[probe] == ',') args_end = probe + 1;

    const edits = [2]Fix{
        .{
            .start = @intCast(method_start),
            .end = @intCast(method_end),
            .replacement = "writeAll",
        },
        .{ .start = @intCast(args_start), .end = @intCast(args_end), .replacement = "" },
    };
    return self.ownFixes(&edits);
}

/// Byte offset just past the last token of `node`.
fn nodeEndToken(self: *Linter, node: Ast.Node.Index) usize {
    const last = self.tree.lastToken(node);
    return self.tree.tokenStart(last) + self.tree.tokenSlice(last).len;
}

/// Returns true when the argument is a string literal with no format
/// placeholders. Doubled braces are literal braces, not placeholders.
fn isFormatlessStringLiteral(self: *Linter, node: Ast.Node.Index) bool {
    return switch (self.tree.nodeTag(node)) {
        .string_literal => blk: {
            const raw = self.tree.tokenSlice(self.tree.nodeMainToken(node));
            if (raw.len < 2) break :blk false;
            break :blk !hasFormatPlaceholder(raw[1 .. raw.len - 1], true);
        },
        .multiline_string_literal => blk: {
            const first = self.tree.firstToken(node);
            const last = self.tree.lastToken(node);
            var token = first;
            while (token <= last) : (token += 1) {
                const raw = self.tree.tokenSlice(token);
                // Multiline string bodies do not process backslash escapes.
                const body = if (mem.startsWith(u8, raw, "\\\\")) raw[2..] else raw;
                if (hasFormatPlaceholder(body, false)) break :blk false;
            }
            break :blk true;
        },
        else => false,
    };
}

fn hasFormatPlaceholder(raw: []const u8, escapes: bool) bool {
    var i: usize = 0;
    while (i < raw.len) {
        const c = raw[i];
        if (escapes and c == '\\') {
            i += 2;
            continue;
        }
        if ((c == '{' or c == '}') and i + 1 < raw.len and raw[i + 1] == c) {
            i += 2;
            continue;
        }
        if (c == '{' or c == '}') return true;
        i += 1;
    }
    return false;
}

/// `.{}` is an anonymous empty struct init. A named empty struct (`Foo{}`)
/// also works as an args tuple but is not what this rule targets.
fn isEmptyArgsTuple(self: *Linter, node: Ast.Node.Index) bool {
    var init_buf: [2]Ast.Node.Index = undefined;
    const struct_init = self.tree.fullStructInit(&init_buf, node) orelse return false;
    return struct_init.ast.fields.len == 0 and struct_init.ast.type_expr.unwrap() == null;
}

fn isIoWriterExpr(self: *Linter, use_site: Ast.Node.Index, expr: Ast.Node.Index) bool {
    const tag = self.tree.nodeTag(expr);
    switch (tag) {
        .identifier => {
            const name = self.tree.tokenSlice(self.tree.nodeMainToken(expr));
            const type_node = self.lookupScopedTypeNode(use_site, name) orelse return false;
            return self.isIoWriterType(type_node, use_site);
        },
        .address_of => {
            const inner = self.tree.nodeData(expr).node;
            return self.isIoWriterExpr(use_site, inner);
        },
        .field_access => {
            const data = self.tree.nodeData(expr).node_and_token;
            const field_name = self.tree.tokenSlice(data[1]);
            const field_type = self.lookupReceiverFieldType(
                use_site,
                data[0],
                field_name,
            ) orelse return false;
            return self.isIoWriterType(field_type, use_site);
        },
        else => return false,
    }
}

/// Finds a parameter or local declaration with an explicit type annotation.
/// Declarations are searched from the innermost block outward; a nested
/// function cannot capture outer locals, so the search stops there.
fn lookupScopedTypeNode(self: *Linter, use_site: Ast.Node.Index, name: []const u8) ?Ast.Node.Index {
    var current = use_site;
    var reached_fn = false;
    while (true) {
        const parent = self.parent_map[@backingInt(current)].unwrap() orelse break;
        switch (self.tree.nodeTag(parent)) {
            .block, .block_semicolon => {
                var block_buf: [2]Ast.Node.Index = undefined;
                if (self.tree.blockStatements(&block_buf, parent)) |stmts| {
                    if (self.findVarDeclTypeIn(stmts, use_site, name)) |type_node| return type_node;
                }
            },
            .block_two, .block_two_semicolon => {
                const data = self.tree.nodeData(parent).opt_node_and_opt_node;
                if (data[0].unwrap()) |stmt| {
                    if (self.findVarDeclTypeIn(
                        &.{stmt},
                        use_site,
                        name,
                    )) |type_node| return type_node;
                }
                if (data[1].unwrap()) |stmt| {
                    if (self.findVarDeclTypeIn(
                        &.{stmt},
                        use_site,
                        name,
                    )) |type_node| return type_node;
                }
            },
            .fn_decl => {
                reached_fn = true;
                if (self.findParamTypeNode(parent, name)) |type_node| return type_node;
                break;
            },
            else => {},
        }
        current = parent;
    }

    // The parent map does not connect every wrapper (switch prongs, return
    // expressions). Fall back to the innermost function that contains the
    // use site.
    if (!reached_fn) {
        if (self.findEnclosingFnByToken(use_site)) |fn_decl| {
            if (self.findParamTypeNode(fn_decl, name)) |type_node| return type_node;
            return self.findLocalTypeNodeNear(fn_decl, use_site, name);
        }
    }
    return self.findTopLevelTypeNode(name);
}

fn findEnclosingFnByToken(self: *Linter, use_site: Ast.Node.Index) ?Ast.Node.Index {
    const use_token = self.tree.nodeMainToken(use_site);
    var best: ?Ast.Node.Index = null;
    var best_start: Ast.TokenIndex = 0;
    for (0..self.tree.nodes.len) |i| {
        const node: Ast.Node.Index = @fromBackingInt(@intCast(i));
        if (self.tree.nodeTag(node) != .fn_decl) continue;
        const start = self.tree.firstToken(node);
        const end = self.tree.lastToken(node);
        if (start <= use_token and use_token <= end and (best == null or start >= best_start)) {
            best = node;
            best_start = start;
        }
    }
    return best;
}

/// Nearest preceding local with this name inside the function. Shadowing is
/// forbidden in Zig, so at most one declaration can be in scope.
fn findLocalTypeNodeNear(
    self: *Linter,
    fn_decl: Ast.Node.Index,
    use_site: Ast.Node.Index,
    name: []const u8,
) ?Ast.Node.Index {
    const use_token = self.tree.nodeMainToken(use_site);
    const fn_start = self.tree.firstToken(fn_decl);
    const fn_end = self.tree.lastToken(fn_decl);

    var found: ?Ast.Node.Index = null;
    var found_token: Ast.TokenIndex = 0;
    for (0..self.tree.nodes.len) |i| {
        const node: Ast.Node.Index = @fromBackingInt(@intCast(i));
        const var_decl = self.tree.fullVarDecl(node) orelse continue;
        const name_token = var_decl.ast.mut_token + 1;
        if (!mem.eql(u8, self.tree.tokenSlice(name_token), name)) continue;
        const decl_token = self.tree.nodeMainToken(node);
        if (decl_token < fn_start or decl_token > fn_end) continue;
        if (decl_token > use_token) continue;
        if (found == null or decl_token > found_token) {
            found = var_decl.ast.type_node.unwrap();
            found_token = decl_token;
        }
    }
    return found;
}

fn findVarDeclTypeIn(
    self: *Linter,
    stmts: []const Ast.Node.Index,
    use_site: Ast.Node.Index,
    name: []const u8,
) ?Ast.Node.Index {
    for (stmts) |stmt| {
        const var_decl = self.tree.fullVarDecl(stmt) orelse continue;
        const name_token = var_decl.ast.mut_token + 1;
        if (!mem.eql(u8, self.tree.tokenSlice(name_token), name)) continue;
        // A declaration after the use cannot be the referent.
        if (self.tree.nodeMainToken(stmt) > self.tree.nodeMainToken(use_site)) continue;
        return var_decl.ast.type_node.unwrap();
    }
    return null;
}

fn findParamTypeNode(self: *Linter, fn_decl: Ast.Node.Index, name: []const u8) ?Ast.Node.Index {
    var proto_buf: [1]Ast.Node.Index = undefined;
    const fn_proto = self.tree.fullFnProto(&proto_buf, fn_decl) orelse return null;
    var it = fn_proto.iterate(&self.tree);
    while (it.next()) |param| {
        const name_token = param.name_token orelse continue;
        if (!tokenIs(&self.tree, name_token, name)) continue;
        return param.type_expr;
    }
    return null;
}

fn findTopLevelTypeNode(self: *Linter, name: []const u8) ?Ast.Node.Index {
    const var_decl = self.findTopLevelVarDecl(name) orelse return null;
    return var_decl.ast.type_node.unwrap();
}

fn findTopLevelVarDecl(self: *Linter, name: []const u8) ?Ast.full.VarDecl {
    if (self.module_decl_index) |idx| {
        const root = idx.roots.get(name) orelse return null;
        return self.tree.fullVarDecl(root.node);
    }
    for (self.tree.rootDecls()) |decl| {
        const var_decl = self.tree.fullVarDecl(decl) orelse continue;
        const name_token = var_decl.ast.mut_token + 1;
        if (!mem.eql(u8, self.tree.tokenSlice(name_token), name)) continue;
        return var_decl;
    }
    return null;
}

/// Resolves `base.field` for `self.field` and for fields of a user type that
/// the current file declares. Standard-library field types are not resolved.
fn lookupReceiverFieldType(
    self: *Linter,
    use_site: Ast.Node.Index,
    base: Ast.Node.Index,
    field_name: []const u8,
) ?Ast.Node.Index {
    if (self.tree.nodeTag(base) != .identifier) return null;
    const base_name = self.tree.tokenSlice(self.tree.nodeMainToken(base));

    var container: Ast.Node.Index = undefined;
    if (mem.eql(u8, base_name, "self") or mem.eql(u8, base_name, "Self")) {
        container = self.findEnclosingContainer(use_site).unwrap() orelse return null;
    } else {
        const base_type = self.lookupScopedTypeNode(use_site, base_name) orelse return null;
        const unwrapped = self.stripTypeWrappers(base_type);
        if (self.tree.nodeTag(unwrapped) != .identifier) return null;
        const type_name = self.tree.tokenSlice(self.tree.nodeMainToken(unwrapped));
        container = self.findTopLevelContainerDecl(type_name) orelse return null;
    }
    return self.findContainerFieldTypeNode(container, field_name);
}

fn findTopLevelContainerDecl(self: *Linter, name: []const u8) ?Ast.Node.Index {
    const var_decl = self.findTopLevelVarDecl(name) orelse return null;
    const init_node = var_decl.ast.init_node.unwrap() orelse return null;
    var container_buf: [2]Ast.Node.Index = undefined;
    if (self.tree.fullContainerDecl(&container_buf, init_node) == null) return null;
    return init_node;
}

fn findContainerFieldTypeNode(
    self: *Linter,
    container_node: Ast.Node.Index,
    field_name: []const u8,
) ?Ast.Node.Index {
    var container_buf: [2]Ast.Node.Index = undefined;
    const container = self.tree.fullContainerDecl(
        &container_buf,
        container_node,
    ) orelse return null;
    for (container.ast.members) |member| {
        const field = self.tree.fullContainerField(member) orelse continue;
        if (!mem.eql(u8, self.tree.tokenSlice(field.ast.main_token), field_name)) continue;
        return field.ast.type_expr.unwrap();
    }
    return null;
}

fn stripTypeWrappers(self: *Linter, type_node: Ast.Node.Index) Ast.Node.Index {
    var node = type_node;
    while (true) {
        switch (self.tree.nodeTag(node)) {
            .ptr_type_aligned, .ptr_type_sentinel, .ptr_type, .ptr_type_bit_range => {
                const ptr = self.tree.fullPtrType(node) orelse return node;
                node = ptr.ast.child_type;
            },
            .optional_type => node = self.tree.nodeData(node).node,
            .error_union => node = self.tree.nodeData(node).node_and_node[0],
            else => return node,
        }
    }
}

fn isIoWriterType(self: *Linter, type_node: Ast.Node.Index, use_site: Ast.Node.Index) bool {
    const unwrapped = self.stripTypeWrappers(type_node);

    if (self.type_resolver) |resolver| {
        if (self.module_path) |mod_path| {
            const info = resolver.typeOf(mod_path, unwrapped);
            // Only a confirmed match short-circuits. Alias chains such as
            // `const Io = Io;` resolve to an incomplete path in the
            // resolver, so fall through to the syntactic alias walk.
            if (info == .std_type and mem.eql(u8, info.std_type.path, "Io.Writer")) {
                return true;
            }
        }
    }

    // Unit tests and files without semantic analysis use the syntactic path.
    return self.isIoWriterTypePath(unwrapped, use_site, 0);
}

/// Syntactic fallback for `std.Io.Writer`, including local aliases such as
/// `const Writer = std.Io.Writer;` and `const Io = Io;`.
fn isIoWriterTypePath(
    self: *Linter,
    node: Ast.Node.Index,
    use_site: Ast.Node.Index,
    depth: u8,
) bool {
    if (depth > 8) return false;
    switch (self.tree.nodeTag(node)) {
        .identifier => {
            const name = self.tree.tokenSlice(self.tree.nodeMainToken(node));
            const container = self.findEnclosingContainer(use_site);
            const alias_init = self.findTypeAliasInit(
                name,
                use_site,
                container,
            ) orelse return false;
            return self.isIoWriterTypePath(
                self.stripTypeWrappers(alias_init),
                alias_init,
                depth + 1,
            );
        },
        .field_access => {
            const data = self.tree.nodeData(node).node_and_token;
            if (!mem.eql(u8, self.tree.tokenSlice(data[1]), "Writer")) return false;
            return self.isStdIoRef(data[0], use_site, depth + 1);
        },
        else => return false,
    }
}

fn isStdIoRef(self: *Linter, node: Ast.Node.Index, use_site: Ast.Node.Index, depth: u8) bool {
    if (depth > 8) return false;
    switch (self.tree.nodeTag(node)) {
        .identifier => {
            const name = self.tree.tokenSlice(self.tree.nodeMainToken(node));
            const container = self.findEnclosingContainer(use_site);
            if (self.findTypeAliasInit(name, use_site, container)) |alias_init| {
                return self.isStdIoRef(self.stripTypeWrappers(alias_init), alias_init, depth + 1);
            }
            // `Io.Writer` is the conventional alias for `std.Io.Writer`.
            return mem.eql(u8, name, "Io");
        },
        .field_access => {
            const data = self.tree.nodeData(node).node_and_token;
            if (!mem.eql(u8, self.tree.tokenSlice(data[1]), "Io")) return false;
            return self.isStdImportRef(data[0], use_site, depth + 1);
        },
        else => return false,
    }
}

fn isStdImportRef(self: *Linter, node: Ast.Node.Index, use_site: Ast.Node.Index, depth: u8) bool {
    if (depth > 8) return false;
    if (self.tree.nodeTag(node) != .identifier) return false;
    const name = self.tree.tokenSlice(self.tree.nodeMainToken(node));
    const container = self.findEnclosingContainer(use_site);
    if (self.findTypeAliasInit(name, use_site, container)) |alias_init| {
        return self.isStdImportCall(alias_init);
    }
    return mem.eql(u8, name, "std");
}

fn isStdImportCall(self: *Linter, node: Ast.Node.Index) bool {
    const tag = self.tree.nodeTag(node);
    if (tag != .builtin_call_two and tag != .builtin_call_two_comma) return false;
    const main_token = self.tree.nodeMainToken(node);
    if (!mem.eql(u8, self.tree.tokenSlice(main_token), "@import")) return false;

    var params_buf: [2]Ast.Node.Index = undefined;
    const params = self.tree.builtinCallParams(&params_buf, node) orelse return false;
    if (params.len != 1) return false;
    if (self.tree.nodeTag(params[0]) != .string_literal) return false;
    return mem.eql(u8, self.tree.tokenSlice(self.tree.nodeMainToken(params[0])), "\"std\"");
}

/// Z036: flag `std.testing.expect(...)` wrapping stdlib comparisons that have
/// dedicated `std.testing.expect*` assertions with richer failure output.
fn checkTestingExpect(self: *Linter) void {
    if (!self.config.isRuleEnabled(.Z036)) return;

    for (0..self.tree.nodes.len) |i| {
        const node: Ast.Node.Index = @fromBackingInt(@intCast(i));
        switch (self.tree.nodeTag(node)) {
            .call_one, .call_one_comma, .call, .call_comma => {},
            else => continue,
        }

        var call_buf: [1]Ast.Node.Index = undefined;
        const call = self.tree.fullCall(&call_buf, node) orelse continue;
        if (call.ast.params.len != 1) continue;
        if (!self.calleeIsNamed(call.ast.fn_expr, "expect")) continue;
        if (!self.resolvesToStdPath(call.ast.fn_expr, &.{ "testing", "expect" }, 0)) continue;

        const replacement = self.matchTestingExpectArg(call.ast.params[0]) orelse continue;
        const loc = self.tokenLocation(self.tree.lastToken(call.ast.fn_expr));
        self.report(loc, .Z036, replacement);
    }
}

fn matchTestingExpectArg(self: *Linter, raw_arg: Ast.Node.Index) ?[]const u8 {
    var arg = raw_arg;
    while (self.tree.nodeTag(arg) == .grouped_expression) {
        arg = self.tree.nodeData(arg).node_and_token[0];
    }

    switch (self.tree.nodeTag(arg)) {
        .call_one, .call_one_comma, .call, .call_comma => {},
        else => return null,
    }

    var inner_buf: [1]Ast.Node.Index = undefined;
    const inner = self.tree.fullCall(&inner_buf, arg) orelse return null;

    for (rules.testing_expect_patterns) |pattern| {
        if (inner.ast.params.len != pattern.arity) continue;
        if (!self.matchesTestingExpectTypeArg(pattern.type_arg, inner.ast.params[0])) continue;
        if (!self.resolvesToStdPath(
            inner.ast.fn_expr,
            &.{ pattern.module, pattern.func },
            0,
        )) continue;
        return pattern.id;
    }
    return null;
}

fn matchesTestingExpectTypeArg(
    self: *Linter,
    kind: rules.TestingExpectPattern.TypeArg,
    arg: Ast.Node.Index,
) bool {
    return switch (kind) {
        .none => true,
        .u8_only => self.isIdentifierNamed(arg, "u8"),
        .non_u8_runtime => !self.isIdentifierNamed(
            arg,
            "u8",
        ) and !self.isComptimeOnlyTypeIdent(arg),
        .non_comptime_float => !self.isIdentifierNamed(arg, "comptime_float"),
    };
}

fn isIdentifierNamed(self: *Linter, node: Ast.Node.Index, name: []const u8) bool {
    if (self.tree.nodeTag(node) != .identifier) return false;
    return mem.eql(u8, self.tree.tokenSlice(self.tree.nodeMainToken(node)), name);
}

fn isComptimeOnlyTypeIdent(self: *Linter, node: Ast.Node.Index) bool {
    if (self.tree.nodeTag(node) != .identifier) return false;
    const name = self.tree.tokenSlice(self.tree.nodeMainToken(node));
    return mem.eql(u8, name, "type") or
        mem.eql(u8, name, "comptime_int") or
        mem.eql(u8, name, "comptime_float");
}

/// True when `fn_expr` names a function called `name`, either bare or as
/// the last member of a field access. A cheap filter before type resolution.
fn calleeIsNamed(self: *Linter, fn_expr: Ast.Node.Index, name: []const u8) bool {
    const token = switch (self.tree.nodeTag(fn_expr)) {
        .identifier => self.tree.nodeMainToken(fn_expr),
        .field_access => self.tree.nodeData(fn_expr).node_and_token[1],
        else => return false,
    };
    return mem.eql(u8, self.tree.tokenSlice(token), name);
}

fn resolvesToStdPath(
    self: *Linter,
    node: Ast.Node.Index,
    segments: []const []const u8,
    depth: u8,
) bool {
    if (depth > 8) return false;
    return switch (self.tree.nodeTag(node)) {
        .identifier => {
            const name = self.tree.tokenSlice(self.tree.nodeMainToken(node));
            const alias_init = self.findTypeAliasInit(
                name,
                node,
                self.findEnclosingContainer(node),
            ) orelse return false;
            return self.resolvesToStdPath(alias_init, segments, depth + 1);
        },
        .field_access => {
            if (segments.len == 0) return false;
            const data = self.tree.nodeData(node).node_and_token;
            if (!mem.eql(
                u8,
                self.tree.tokenSlice(data[1]),
                segments[segments.len - 1],
            )) return false;
            return self.resolvesToStdPath(data[0], segments[0 .. segments.len - 1], depth + 1);
        },
        else => segments.len == 0 and self.isStdImportCall(node),
    };
}

fn isEmptyBlock(self: *Linter, node: Ast.Node.Index) bool {
    const tag = self.tree.nodeTag(node);
    return switch (tag) {
        .block_two, .block_two_semicolon => {
            const block_data = self.tree.nodeData(node).opt_node_and_opt_node;
            return block_data[0] == .none and block_data[1] == .none;
        },
        .block, .block_semicolon => {
            var buf: [2]Ast.Node.Index = undefined;
            const stmts = self.tree.blockStatements(&buf, node) orelse return true;
            return stmts.len == 0;
        },
        else => false,
    };
}

fn isUnderDefer(self: *Linter, node: Ast.Node.Index) bool {
    if (self.parent_map.len == 0) return false;
    var current = node;
    while (true) {
        const parent_opt = self.parent_map[@backingInt(current)];
        const parent = parent_opt.unwrap() orelse return false;
        const tag = self.tree.nodeTag(parent);
        if (tag == .@"defer" or tag == .@"errdefer") return true;
        current = parent;
    }
}

fn checkRedundantAsInReturn(
    self: *Linter,
    return_node: Ast.Node.Index,
    return_expr: Ast.Node.Index,
) void {
    // Get the @as type from return expression
    const as_type_name = self.getAsTypeName(return_expr) orelse return;

    // Get function's return type
    const fn_return_type = self.current_fn_return_type.unwrap() orelse return;
    const fn_return_name = self.getTypeNodeName(fn_return_type) orelse return;

    // Compare types
    if (mem.eql(u8, as_type_name, fn_return_name)) {
        const loc = self.tokenLocation(self.tree.nodeMainToken(return_node));
        self.reportWithFixes(loc, .Z018, as_type_name, self.redundantAsFixes(return_expr));
    }
}

/// Removes the `@as(T, ...)` wrapper, keeping the value expression. Every site
/// that reports Z018 or Z029 hands this a node whose value stands alone (an
/// initializer, a return value, a call argument, an element, a field value), so
/// dropping the wrapper cannot change how the value binds.
///
/// A multi-line `@as` gets no fix: deleting its brackets leaves the value on a
/// line of its own, which is not the shape anyone writes.
fn redundantAsFixes(self: *Linter, node: Ast.Node.Index) []const Fix {
    var buf: [2]Ast.Node.Index = undefined;
    const params = self.tree.builtinCallParams(&buf, node) orelse return &.{};
    if (params.len != 2) return &.{};

    const as_token = self.tree.nodeMainToken(node);
    const close = self.tree.lastToken(node);
    if (!mem.eql(u8, self.tree.tokenSlice(close), ")")) return &.{};

    const as_loc = self.tokenLocation(as_token);
    const close_loc = self.tokenLocation(close);
    if (as_loc.line != close_loc.line) return &.{};

    const prefix_start = self.tree.tokenStart(as_token);
    const value_start = self.tree.tokenStart(self.tree.firstToken(params[1]));
    const close_start = self.tree.tokenStart(close);
    if (value_start <= prefix_start or close_start < value_start) return &.{};

    const edits = [2]Fix{
        .{ .start = @intCast(prefix_start), .end = @intCast(value_start), .replacement = "" },
        .{ .start = @intCast(close_start), .end = @intCast(close_start + 1), .replacement = "" },
    };
    return self.ownFixes(&edits);
}

fn getAsTypeName(self: *Linter, node: Ast.Node.Index) ?[]const u8 {
    const tag = self.tree.nodeTag(node);
    if (tag != .builtin_call_two and tag != .builtin_call_two_comma and
        tag != .builtin_call and tag != .builtin_call_comma) return null;

    const main_token = self.tree.nodeMainToken(node);
    const builtin_name = self.tree.tokenSlice(main_token);
    if (!mem.eql(u8, builtin_name, "@as")) return null;

    var buf: [2]Ast.Node.Index = undefined;
    const params = self.tree.builtinCallParams(&buf, node) orelse return null;
    if (params.len < 1) return null;

    return self.getTypeNodeName(params[0]);
}

fn getTypeNodeName(self: *Linter, type_node: Ast.Node.Index) ?[]const u8 {
    const tag = self.tree.nodeTag(type_node);
    return switch (tag) {
        .identifier => self.tree.tokenSlice(self.tree.nodeMainToken(type_node)),
        else => null,
    };
}

fn checkRedundantAsInCallArgs(self: *Linter, node: Ast.Node.Index) void {
    if (!self.config.isRuleEnabled(.Z029)) return;
    var call_buf: [1]Ast.Node.Index = undefined;
    const call = self.tree.fullCall(&call_buf, node) orelse return;
    const params = call.ast.params;
    if (params.len == 0) return;

    var has_as_arg = false;
    for (params) |arg| {
        if (self.getAsTypeName(arg) != null) {
            has_as_arg = true;
            break;
        }
    }
    if (!has_as_arg) return;

    // Resolve the called function's prototype and determine param offset
    const resolved = self.resolveCalledFnProto(call.ast.fn_expr) orelse return;
    const fn_tree = resolved.tree;
    var fn_buf: [1]Ast.Node.Index = undefined;
    const fn_proto = fn_tree.fullFnProto(&fn_buf, resolved.fn_node) orelse return;

    var it = fn_proto.iterate(fn_tree);
    var param_idx: usize = 0;

    if (self.callSkipsReceiver(call.ast.fn_expr)) {
        _ = it.next();
    }

    while (it.next()) |param| : (param_idx += 1) {
        if (param_idx >= params.len) break;
        const arg = params[param_idx];

        const as_type_name = self.getAsTypeName(arg) orelse continue;
        const type_node = param.type_expr orelse continue;
        const param_type_name = self.getTypeNodeNameFromTree(fn_tree, type_node) orelse continue;

        if (mem.eql(u8, as_type_name, param_type_name)) {
            const loc = self.tokenLocation(self.tree.nodeMainToken(arg));
            self.reportWithFixes(loc, .Z029, as_type_name, self.redundantAsFixes(arg));
        }
    }
}

const ResolvedFnProto = struct {
    tree: *const Ast,
    module_path: ?[]const u8,
    fn_node: Ast.Node.Index,
};

/// A field-access call skips the first parameter only for a value receiver.
/// `value.method(arg)` has that hidden receiver; `Type.method(arg)` does not.
fn callSkipsReceiver(self: *Linter, fn_expr: Ast.Node.Index) bool {
    if (self.tree.nodeTag(fn_expr) != .field_access) return false;
    const resolver = self.type_resolver orelse return false;
    const mod_path = self.module_path orelse return false;
    const receiver = self.tree.nodeData(fn_expr).node_and_token[0];
    return !resolver.isTypeRef(mod_path, receiver);
}

fn resolveCalledFnProto(self: *Linter, callee_expr: Ast.Node.Index) ?ResolvedFnProto {
    const tag = self.tree.nodeTag(callee_expr);
    switch (tag) {
        .identifier => {
            const fn_name = tokenText(&self.tree, self.tree.nodeMainToken(callee_expr));
            if (self.module_decl_index) |idx| {
                const root = idx.roots.get(fn_name) orelse return null;
                if (self.tree.nodeTag(root.node) != .fn_decl) return null;
                return .{
                    .tree = &self.tree,
                    .module_path = self.module_path,
                    .fn_node = root.node,
                };
            }
            for (self.tree.rootDecls()) |decl_node| {
                if (self.tree.nodeTag(decl_node) != .fn_decl) continue;
                var buf: [1]Ast.Node.Index = undefined;
                const fn_proto = self.tree.fullFnProto(&buf, decl_node) orelse continue;
                const name_token = fn_proto.name_token orelse continue;
                if (tokenIs(&self.tree, name_token, fn_name)) {
                    return .{
                        .tree = &self.tree,
                        .module_path = self.module_path,
                        .fn_node = decl_node,
                    };
                }
            }
        },
        .field_access => {
            const resolver = self.type_resolver orelse return null;
            const mod_path = self.module_path orelse return null;
            const data = self.tree.nodeData(callee_expr).node_and_token;
            const receiver_node = data[0];
            const method_name = tokenText(&self.tree, data[1]);
            const receiver_type = if (self.tree.nodeTag(receiver_node) == .identifier)
                self.lvalueType(receiver_node) orelse return null
            else
                resolver.typeOf(mod_path, receiver_node);
            const method_def = resolver.findMethodDef(
                receiver_type,
                method_name,
            ) orelse return null;
            const mod = resolver.graph.getModule(method_def.module_path) orelse return null;
            return .{
                .tree = &mod.tree,
                .module_path = method_def.module_path,
                .fn_node = method_def.node,
            };
        },
        else => {},
    }
    return null;
}

fn checkRedundantAsInArrayInit(self: *Linter, node: Ast.Node.Index) void {
    var buf: [2]Ast.Node.Index = undefined;
    const array_init = self.tree.fullArrayInit(&buf, node) orelse return;
    const type_expr = array_init.ast.type_expr.unwrap() orelse return;

    // Get the element type from the array type expression
    const elem_type_name = self.getArrayElemTypeName(type_expr) orelse return;

    for (array_init.ast.elements) |elem| {
        const as_type_name = self.getAsTypeName(elem) orelse continue;
        if (mem.eql(u8, as_type_name, elem_type_name)) {
            const loc = self.tokenLocation(self.tree.nodeMainToken(elem));
            self.reportWithFixes(loc, .Z029, as_type_name, self.redundantAsFixes(elem));
        }
    }
}

fn getArrayElemTypeName(self: *Linter, type_expr: Ast.Node.Index) ?[]const u8 {
    const type_tag = self.tree.nodeTag(type_expr);
    return switch (type_tag) {
        .array_type, .array_type_sentinel => {
            const array_type = self.tree.fullArrayType(type_expr) orelse return null;
            return self.getTypeNodeName(array_type.ast.elem_type);
        },
        else => null,
    };
}

fn getTypeNodeNameFromTree(_: *Linter, tree: *const Ast, type_node: Ast.Node.Index) ?[]const u8 {
    const tag = tree.nodeTag(type_node);
    return switch (tag) {
        .identifier => tree.tokenSlice(tree.nodeMainToken(type_node)),
        else => null,
    };
}

fn checkRedundantAsInStructInit(self: *Linter, node: Ast.Node.Index) void {
    var buf: [2]Ast.Node.Index = undefined;
    const struct_init = self.tree.fullStructInit(&buf, node) orelse return;
    if (struct_init.ast.fields.len == 0) return;

    // Determine the struct type name
    const struct_type_name = self.resolveStructInitTypeName(node, struct_init) orelse return;

    for (struct_init.ast.fields) |field_value| {
        const as_type_name = self.getAsTypeName(field_value) orelse continue;

        // Get field name: token before '=' before the value expression
        const value_main_token = self.tree.nodeMainToken(field_value);
        if (value_main_token < 2) continue;
        const field_name_token = value_main_token - 2;
        if (self.tree.tokenTag(field_name_token) != .identifier) continue;
        const field_name = self.tree.tokenSlice(field_name_token);

        const field_type_name = self.findContainerFieldType(
            struct_type_name,
            field_name,
        ) orelse continue;
        if (mem.eql(u8, as_type_name, field_type_name)) {
            const loc = self.tokenLocation(self.tree.nodeMainToken(field_value));
            self.reportWithFixes(loc, .Z029, as_type_name, self.redundantAsFixes(field_value));
        }
    }
}

fn resolveStructInitTypeName(
    self: *Linter,
    node: Ast.Node.Index,
    struct_init: Ast.full.StructInit,
) ?[]const u8 {
    // Case 1: explicit type expression (e.g., Foo{ .x = 1 })
    if (struct_init.ast.type_expr.unwrap()) |type_expr| {
        return self.getTypeNodeName(type_expr);
    }

    // Case 2: anonymous init — walk parent_map to find type context
    if (self.parent_map.len == 0) return null;
    const parent = self.parent_map[@backingInt(node)].unwrap() orelse return null;
    const parent_tag = self.tree.nodeTag(parent);
    switch (parent_tag) {
        .simple_var_decl, .aligned_var_decl, .local_var_decl, .global_var_decl => {
            const var_decl = self.tree.fullVarDecl(parent) orelse return null;
            const type_node = var_decl.ast.type_node.unwrap() orelse return null;
            return self.getTypeNodeName(type_node);
        },
        else => return null,
    }
}

fn findContainerFieldType(
    self: *Linter,
    struct_type_name: []const u8,
    field_name: []const u8,
) ?[]const u8 {
    return self.findContainerFieldTypeInTree(&self.tree, struct_type_name, field_name);
}

fn findContainerFieldTypeInTree(
    self: *Linter,
    tree: *const Ast,
    struct_type_name: []const u8,
    field_name: []const u8,
) ?[]const u8 {
    _ = self;
    for (tree.rootDecls()) |decl_node| {
        const tag = tree.nodeTag(decl_node);
        switch (tag) {
            .simple_var_decl, .aligned_var_decl, .local_var_decl, .global_var_decl => {
                const var_decl = tree.fullVarDecl(decl_node) orelse continue;
                const name_token = var_decl.ast.mut_token + 1;
                if (!mem.eql(u8, tree.tokenSlice(name_token), struct_type_name)) continue;
                const init_node = var_decl.ast.init_node.unwrap() orelse continue;

                var container_buf: [2]Ast.Node.Index = undefined;
                const container = tree.fullContainerDecl(&container_buf, init_node) orelse continue;
                for (container.ast.members) |member| {
                    const field = tree.fullContainerField(member) orelse continue;
                    if (!mem.eql(
                        u8,
                        tree.tokenSlice(field.ast.main_token),
                        field_name,
                    )) continue;
                    const type_node = field.ast.type_expr.unwrap() orelse return null;
                    const field_type_tag = tree.nodeTag(type_node);
                    return switch (field_type_tag) {
                        .identifier => tree.tokenSlice(tree.nodeMainToken(type_node)),
                        else => null,
                    };
                }
            },
            else => {},
        }
    }
    return null;
}

fn checkCallArgs(self: *Linter, node: Ast.Node.Index) void {
    if (!self.config.isRuleEnabled(.Z010)) return;
    var call_buf: [1]Ast.Node.Index = undefined;
    const call = self.tree.fullCall(&call_buf, node) orelse return;

    // Only a typed struct initializer argument can report here. Check that
    // shape before resolving the callee.
    var has_typed_init = false;
    for (call.ast.params) |arg| {
        var struct_buf: [2]Ast.Node.Index = undefined;
        const struct_init = self.tree.fullStructInit(&struct_buf, arg) orelse continue;
        if (struct_init.ast.type_expr.unwrap() != null) {
            has_typed_init = true;
            break;
        }
    }
    if (!has_typed_init) return;

    const resolved = self.resolveCalledFnProto(call.ast.fn_expr) orelse return;

    var fn_buf: [1]Ast.Node.Index = undefined;
    const fn_proto = resolved.tree.fullFnProto(&fn_buf, resolved.fn_node) orelse return;
    var param_it = fn_proto.iterate(resolved.tree);
    if (self.callSkipsReceiver(call.ast.fn_expr)) _ = param_it.next();

    for (call.ast.params) |arg| {
        const param = param_it.next() orelse break;
        const param_type = param.type_expr orelse continue;

        var struct_buf: [2]Ast.Node.Index = undefined;
        const struct_init = self.tree.fullStructInit(&struct_buf, arg) orelse continue;
        const arg_type = struct_init.ast.type_expr.unwrap() orelse continue;

        // Anonymous initialization is only safe when the parameter provides the
        // same concrete result type. Generic and unresolved calls are skipped.
        const arg_type_source = self.getNodeSource(arg_type);
        const param_type_source = getNodeSourceFromTree(resolved.tree, param_type);
        if (!mem.eql(u8, arg_type_source, param_type_source)) continue;

        self.checkRedundantType(arg, false);
    }
}

/// Z041: capitalized optimize modes are deprecated constants in Zig 0.17.
/// Code needs a resolved result type because another enum can use the same
/// member names. Comments and strings get a narrower textual pass below.
fn checkLegacyOptimizeModes(self: *Linter) void {
    if (!self.config.isRuleEnabled(.Z041)) return;
    if (mem.find(u8, self.source, "Debug") == null and
        mem.find(u8, self.source, "Release") == null) return;
    if (!self.legacyOptimizeStdSupported()) return;

    for (0..self.tree.nodes.len) |i| {
        const node: Ast.Node.Index = @fromBackingInt(@intCast(i));
        switch (self.tree.nodeTag(node)) {
            .enum_literal => self.checkLegacyOptimizeEnumLiteral(node),
            .field_access => self.checkLegacyOptimizeFieldAccess(node),
            else => {},
        }
    }

    self.checkLegacyOptimizeText();
}

/// The first optimize enum the std source resolves decides for the whole
/// file. Null means no std source or no such enum, not evidence of 0.16.
fn legacyOptimizeStdSupported(self: *Linter) bool {
    const resolver = self.type_resolver orelse return true;
    return resolver.stdOptimizeSupported();
}

fn checkLegacyOptimizeEnumLiteral(self: *Linter, node: Ast.Node.Index) void {
    const token = self.tree.nodeMainToken(node);
    const name = tokenText(&self.tree, token);
    _ = rules.legacyOptimizeModeReplacement(name) orelse return;
    if (isZonFile(self.path)) {
        if (!self.isZonOptimizeValue(node)) return;
    } else {
        const expected = self.expectedValueType(node) orelse return;
        if (!isLegacyOptimizeType(expected)) return;
    }

    self.report(self.tokenLocation(token), .Z041, name);
}

fn isZonOptimizeValue(self: *Linter, node: Ast.Node.Index) bool {
    const field = self.structInitFieldName(node) orelse return false;
    return mem.eql(u8, field.name, "optimize") or
        mem.eql(u8, field.name, "preferred_optimize_mode");
}

fn isZonFile(path: []const u8) bool {
    return mem.endsWith(u8, path, ".zon");
}

fn checkLegacyOptimizeFieldAccess(self: *Linter, node: Ast.Node.Index) void {
    const resolver = self.type_resolver orelse return;
    const mod_path = self.module_path orelse return;
    const data = self.tree.nodeData(node).node_and_token;
    const name = tokenText(&self.tree, data[1]);
    _ = rules.legacyOptimizeModeReplacement(name) orelse return;
    if (!isLegacyOptimizeType(resolver.typeOf(mod_path, data[0]))) return;

    self.report(self.tokenLocation(data[1]), .Z041, name);
}

fn isLegacyOptimizeType(info: TypeResolver.TypeInfo) bool {
    const path = switch (unwrapTargetType(info)) {
        .std_type => |s| s.path,
        else => return false,
    };
    const optimize_paths = [_][]const u8{
        "lang.Optimize",
        "lang.OptimizeMode",
        "builtin.Optimize",
        "builtin.OptimizeMode",
    };
    for (optimize_paths) |optimize_path| {
        if (mem.eql(u8, path, optimize_path)) return true;
    }
    return false;
}

/// Scans only comments and string literals. Code goes through the AST above,
/// so a textual match cannot turn another enum's member into a diagnostic.
fn checkLegacyOptimizeText(self: *Linter) void {
    var i: usize = 0;
    var line: usize = 0;
    var line_start: usize = 0;

    while (i < self.source.len) {
        switch (self.source[i]) {
            '"' => {
                const end = @min(skipQuoted(self.source, i, '"'), self.source.len);
                if (!skipLegacyOptimizeString(self.source, i)) {
                    self.checkLegacyOptimizeTextSegment(i, end, line, line_start);
                }
                i = end;
            },
            '\'' => i = skipQuoted(self.source, i, '\''),
            '\\' => {
                if (i + 1 < self.source.len and self.source[i + 1] == '\\') {
                    var end = i;
                    while (end < self.source.len and self.source[end] != '\n') end += 1;
                    self.checkLegacyOptimizeTextSegment(i, end, line, line_start);
                    i = end;
                } else i += 1;
            },
            '/' => {
                if (i + 1 >= self.source.len or self.source[i + 1] != '/') {
                    i += 1;
                    continue;
                }
                var end = i;
                while (end < self.source.len and self.source[end] != '\n') end += 1;
                self.checkLegacyOptimizeTextSegment(i, end, line, line_start);
                i = end;
            },
            '\n' => {
                line += 1;
                i += 1;
                line_start = i;
            },
            else => i += 1,
        }
    }
}

fn checkLegacyOptimizeTextSegment(
    self: *Linter,
    start: usize,
    end: usize,
    line: usize,
    line_start: usize,
) void {
    const text = self.source[start..end];
    var i: usize = 0;
    while (i < text.len) {
        if (!isLegacyOptimizeIdentByte(text[i])) {
            i += 1;
            continue;
        }
        const word_start = i;
        while (i < text.len and isLegacyOptimizeIdentByte(text[i])) i += 1;
        var name_start = word_start;
        var name = text[name_start..i];
        if (rules.legacyOptimizeModeReplacement(name) == null and
            word_start > 0 and text[word_start - 1] == '-' and text[word_start] == 'O')
        {
            name_start += 1;
            name = text[name_start..i];
        }
        _ = rules.legacyOptimizeModeReplacement(name) orelse continue;
        if (!legacyOptimizeTextContext(text, name_start, name)) continue;

        self.report(.{
            .line = line,
            .column = start + name_start - line_start,
            .line_start = line_start,
            .line_end = end,
        }, .Z041, name);
    }
}

fn isLegacyOptimizeIdentByte(byte: u8) bool {
    return ascii.isAlphanumeric(byte) or byte == '_';
}
/// Import paths and quoted identifiers are names, not optimize prose.
fn skipLegacyOptimizeString(source: []const u8, start: usize) bool {
    if (start > 0 and source[start - 1] == '@') return true;
    const before = mem.trimEnd(u8, source[0..start], " \t\r\n");
    if (before.len == 0 or before[before.len - 1] != '(') return false;
    const before_paren = mem.trimEnd(u8, before[0 .. before.len - 1], " \t\r\n");
    return mem.endsWith(u8, before_paren, "@import");
}

/// Bare release names are old optimize terminology even in prose. `Debug`
/// and dot-qualified names need optimize syntax, which keeps examples for
/// unrelated enums quiet.
fn legacyOptimizeTextContext(text: []const u8, word_start: usize, name: []const u8) bool {
    const previous = previousNonSpace(text, word_start);
    if (mem.eql(u8, name, "Debug")) {
        return isLegacyOptimizeTextReference(text, word_start);
    }
    if (previous) |index| {
        if (text[index] == '.') return isLegacyOptimizeTextReference(text, word_start);
    }
    return true;
}

fn isLegacyOptimizeTextReference(text: []const u8, word_start: usize) bool {
    const previous = previousNonSpace(text, word_start) orelse return false;
    if (text[previous] == '.') {
        const before_dot = previousNonSpace(text, previous) orelse return false;
        if (text[before_dot] == '=') {
            return mem.eql(u8, trailingWord(text, before_dot), "optimize");
        }
        const receiver = trailingWord(text, previous);
        return mem.eql(u8, receiver, "Optimize") or
            mem.eql(u8, receiver, "OptimizeMode");
    }
    if (text[previous] == '=') {
        const word = trailingWord(text, previous);
        return mem.eql(u8, word, "optimize") or
            mem.eql(u8, word, "Doptimize");
    }
    return text[previous] == 'O' and previous > 0 and text[previous - 1] == '-';
}

fn previousNonSpace(text: []const u8, start: usize) ?usize {
    var i = start;
    while (i > 0) {
        i -= 1;
        if (!isSpaceTab(text[i])) return i;
    }
    return null;
}

fn trailingWord(text: []const u8, start: usize) []const u8 {
    var end = start;
    while (end > 0 and isSpaceTab(text[end - 1])) end -= 1;
    var word_start = end;
    while (word_start > 0 and isLegacyOptimizeIdentByte(text[word_start - 1])) {
        word_start -= 1;
    }
    return text[word_start..end];
}

/// Reports every deprecated declaration reference in the file.
///
/// Z011 sweeps the node table instead of the recursive `visitNode` walk. That
/// walk stops at function signatures, container fields, and type-only
/// positions, so `std.meta.Int()` in a return type or struct field and
/// `std.debug.runtime_safety` in an initializer would otherwise go
/// unreported. Calls and plain const or type references are both checked.
fn checkDeprecations(self: *Linter) void {
    if (!self.config.isRuleEnabled(.Z011)) return;

    const start = if (self.rule_timer != null and self.io != null) timerRead(
        self.io.?,
        self.rule_timer.?,
    ) else 0;

    for (0..self.tree.nodes.len) |i| {
        const node: Ast.Node.Index = @fromBackingInt(@intCast(i));
        switch (self.tree.nodeTag(node)) {
            .call_one, .call_one_comma, .call, .call_comma => self.checkDeprecatedCall(node),
            .field_access => {
                if (self.isStandaloneReference(node)) self.checkDeprecatedFieldAccess(node);
            },
            .identifier => {
                if (self.isStandaloneReference(node)) self.checkDeprecatedIdentifier(node);
            },
            else => {},
        }
    }

    if (self.rule_timer != null and self.io != null) {
        self.trackRuleTime(.Z011, timerRead(self.io.?, self.rule_timer.?) - start);
    }
}

/// A node the call or enclosing field-access check does not already cover.
/// The callee of a call and the left side of a longer field-access chain
/// belong to one expression; checking both would report it twice.
fn isStandaloneReference(self: *Linter, node: Ast.Node.Index) bool {
    const parent = self.parent_map[@backingInt(node)].unwrap() orelse return true;
    switch (self.tree.nodeTag(parent)) {
        .field_access => return false,
        .call_one, .call_one_comma, .call, .call_comma => {
            var buf: [1]Ast.Node.Index = undefined;
            const call = self.tree.fullCall(&buf, parent) orelse return true;
            return call.ast.fn_expr != node;
        },
        else => return true,
    }
}

/// Reports a deprecated declaration named by a field access path, such as
/// `std.debug.runtime_safety` or `OtherType.oldConst`.
fn checkDeprecatedFieldAccess(self: *Linter, node: Ast.Node.Index) void {
    const resolver = self.type_resolver orelse return;
    const mod_path = self.module_path orelse return;

    const data = self.tree.nodeData(node).node_and_token;
    const name_token = data[1];
    const field_name = tokenText(&self.tree, name_token);
    const info = resolver.fieldAccessInfo(mod_path, node);
    const std_path = info.std_path;

    if (info.decl) |decl| {
        if (self.isAliasDeclarationInit(node, decl)) return;

        // Name an import namespace in full (`std.fs.path`), matching the
        // namespace diagnostic that call paths produce.
        if (self.isNamespaceDecl(decl)) {
            if (std_path) |path| {
                const namespace = self.allocator.print("std.{s}", .{path}) catch return;
                defer self.allocator.free(namespace);
                if (self.checkDefDeprecation(decl, name_token, namespace)) return;
            } else if (self.checkDefDeprecation(decl, name_token, field_name)) {
                return;
            }
        } else if (self.checkDefDeprecation(decl, name_token, field_name)) {
            return;
        }
    }

    // The deprecation may live on an enclosing stdlib module instead of the
    // referenced declaration, as with `std.fs.path.basename`.
    if (std_path) |path| self.checkStdlibNamespaceDeprecation(path, name_token);
}

/// Reports a deprecated declaration named by a plain identifier, such as a
/// same-module const or type or an alias to a stdlib declaration.
fn checkDeprecatedIdentifier(self: *Linter, node: Ast.Node.Index) void {
    const resolver = self.type_resolver orelse return;
    const mod_path = self.module_path orelse return;

    const name_token = self.tree.nodeMainToken(node);
    const name = tokenText(&self.tree, name_token);
    var def: TypeResolver.MethodDef = undefined;
    if (self.module_decl_index) |idx| {
        const root = idx.roots.get(name) orelse return;
        def = .{ .module_path = mod_path, .node = root.node, .name_token = root.name_token };
    } else {
        def = resolver.findModuleDecl(mod_path, name) orelse return;
    }
    var depth: u8 = 0;
    while (depth < 8) : (depth += 1) {
        if (self.isAliasDeclarationInit(node, def)) return;
        if (self.checkDefDeprecation(def, name_token, name)) return;
        def = self.aliasTarget(def) orelse return;
    }
}

/// The declaration an alias's initializer names, for alias chains such as
/// `const Alias = OldType;` or `const copy = std.mem.copyForwards;`.
fn aliasTarget(self: *Linter, def: TypeResolver.MethodDef) ?TypeResolver.MethodDef {
    const resolver = self.type_resolver orelse return null;
    const mod = resolver.graph.getModule(def.module_path) orelse return null;
    const tree = &mod.tree;
    switch (tree.nodeTag(def.node)) {
        .simple_var_decl, .aligned_var_decl, .local_var_decl, .global_var_decl => {},
        else => return null,
    }
    const var_decl = tree.fullVarDecl(def.node) orelse return null;
    const init_node = var_decl.ast.init_node.unwrap() orelse return null;
    return switch (tree.nodeTag(init_node)) {
        .identifier => blk: {
            const target = tree.tokenSlice(tree.nodeMainToken(init_node));
            if (isLiteralName(target)) break :blk null;
            break :blk resolver.findModuleDecl(def.module_path, target);
        },
        .field_access => resolver.findFieldAccessDecl(def.module_path, init_node),
        else => null,
    };
}

/// Full stdlib path of a field access (`debug.runtime_safety`), or null when
/// the expression does not root at `std`.
fn isNamespaceDecl(self: *Linter, def: TypeResolver.MethodDef) bool {
    const resolver = self.type_resolver orelse return false;
    const mod = resolver.graph.getModule(def.module_path) orelse return false;
    const tree = &mod.tree;
    switch (tree.nodeTag(def.node)) {
        .simple_var_decl, .aligned_var_decl, .local_var_decl, .global_var_decl => {},
        else => return false,
    }
    const var_decl = tree.fullVarDecl(def.node) orelse return false;
    const init_node = var_decl.ast.init_node.unwrap() orelse return false;
    switch (tree.nodeTag(init_node)) {
        .builtin_call_two, .builtin_call_two_comma => {},
        else => return false,
    }
    return mem.eql(u8, tree.tokenSlice(tree.nodeMainToken(init_node)), "@import");
}

/// True when `node` is the initializer of a declaration alias such as
/// `const copy = std.mem.copyForwards;`. The alias declaration itself is not
/// a use; the call or type site through the alias reports instead. Local
/// variables are uses instead: `const x = std.debug.runtime_safety;` reads
/// the deprecated value where it stands.
fn isAliasDeclarationInit(
    self: *Linter,
    node: Ast.Node.Index,
    def: TypeResolver.MethodDef,
) bool {
    const parent = self.parent_map[@backingInt(node)].unwrap() orelse return false;
    switch (self.tree.nodeTag(parent)) {
        .simple_var_decl, .aligned_var_decl, .local_var_decl, .global_var_decl => {},
        else => return false,
    }
    if (!self.isContainerScopedDecl(parent)) return false;
    const var_decl = self.tree.fullVarDecl(parent) orelse return false;
    const init_node = var_decl.ast.init_node.unwrap() orelse return false;
    if (init_node != node) return false;
    return self.isDeferredSymbol(def);
}

/// True when the declaration names a function or type rather than a value.
/// Aliasing such a symbol does not use it; its call or type site does.
fn isDeferredSymbol(self: *Linter, def: TypeResolver.MethodDef) bool {
    const resolver = self.type_resolver orelse return false;
    const mod = resolver.graph.getModule(def.module_path) orelse return false;
    const tree = &mod.tree;
    switch (tree.nodeTag(def.node)) {
        .fn_decl => return true,
        .simple_var_decl, .aligned_var_decl, .local_var_decl, .global_var_decl => {},
        else => return false,
    }
    const var_decl = tree.fullVarDecl(def.node) orelse return false;
    const init_node = var_decl.ast.init_node.unwrap() orelse return false;
    return switch (tree.nodeTag(init_node)) {
        .container_decl,
        .container_decl_trailing,
        .container_decl_two,
        .container_decl_two_trailing,
        .container_decl_arg,
        .container_decl_arg_trailing,
        .tagged_union,
        .tagged_union_trailing,
        .tagged_union_two,
        .tagged_union_two_trailing,
        .tagged_union_enum_tag,
        .tagged_union_enum_tag_trailing,
        .field_access,
        => true,
        .identifier => blk: {
            const name = tree.tokenSlice(tree.nodeMainToken(init_node));
            break :blk !isLiteralName(name);
        },
        .builtin_call_two, .builtin_call_two_comma => blk: {
            const name = tree.tokenSlice(tree.nodeMainToken(init_node));
            break :blk mem.eql(u8, name, "@import") or mem.eql(u8, name, "@This");
        },
        else => false,
    };
}

fn isLiteralName(name: []const u8) bool {
    return mem.eql(u8, name, "true") or mem.eql(u8, name, "false") or
        mem.eql(u8, name, "null") or mem.eql(u8, name, "undefined");
}

fn checkDeprecatedCall(self: *Linter, node: Ast.Node.Index) void {
    const resolver = self.type_resolver orelse return;
    const mod_path = self.module_path orelse return;

    var buf: [1]Ast.Node.Index = undefined;
    const call = self.tree.fullCall(&buf, node) orelse return;

    const fn_expr = call.ast.fn_expr;
    const fn_expr_tag = self.tree.nodeTag(fn_expr);

    var method_def: ?TypeResolver.MethodDef = null;
    var stdlib_decl: ?TypeResolver.MethodDef = null;
    var stdlib_path: ?[]const u8 = null;
    var name_token: Ast.TokenIndex = undefined;
    var fn_name: []const u8 = undefined;

    if (fn_expr_tag == .field_access) {
        const data = self.tree.nodeData(fn_expr).node_and_token;
        const receiver_node = data[0];
        name_token = data[1];
        fn_name = tokenText(&self.tree, name_token);

        const receiver_type = self.receiverType(receiver_node);
        if (receiver_type) |typ| {
            method_def = resolver.findMethodDef(typ, fn_name);

            // For stdlib types, also get the declaration without following
            // aliases (the alias itself may be deprecated, like
            // std.ArrayListUnmanaged)
            switch (unwrapPointerTypeInfo(typ)) {
                .std_type => |s| {
                    stdlib_path = s.path;
                    stdlib_decl = resolver.findStdlibDecl(s.path, fn_name);
                },
                else => {},
            }
        }
    } else if (fn_expr_tag == .identifier) {
        // Direct function call in the same module (e.g., `DeprecatedFunc()`)
        name_token = self.tree.nodeMainToken(fn_expr);
        fn_name = tokenText(&self.tree, name_token);
        if (self.module_decl_index) |idx| {
            if (idx.roots.get(fn_name) == null) return;
        }

        // Look up the function in the current module
        method_def = resolver.findFnInCurrentModule(mod_path, fn_name);

        // The name may alias a stdlib declaration, e.g.
        // `const copy = std.mem.copyBackwards;`.
        if (method_def == null) {
            stdlib_decl = resolver.findStdlibAliasDecl(mod_path, fn_name);
        }
    } else {
        return;
    }

    // Check the target definition for deprecation
    if (method_def) |def| {
        if (self.checkDefDeprecation(def, name_token, fn_name)) return;
    }

    // Also check the stdlib declaration itself (for deprecated aliases like std.ArrayListUnmanaged)
    if (stdlib_decl) |decl| {
        if (self.checkDefDeprecation(decl, name_token, fn_name)) return;
    }

    // The deprecation may live on an enclosing module instead of the called
    // function, as with `std.fs.path`.
    if (stdlib_path) |path| {
        self.checkStdlibNamespaceDeprecation(path, name_token);
    }
}

/// Type of a method-call receiver. The resolver answers module-level names
/// and imports; a parameter receiver needs the enclosing function, which only
/// the linter maps. `b.lazyDependency(...)` in a build.zig has a parameter
/// receiver (`b: *std.Build`) and resolved to unknown before.
///
/// Parameters only: walking block scopes for typed locals cost 30s on the Zig
/// tree for a case that is rare next to `self` and build.zig's `b`.
fn receiverType(self: *Linter, receiver_node: Ast.Node.Index) ?TypeResolver.TypeInfo {
    const resolver = self.type_resolver orelse return null;
    const mod_path = self.module_path orelse return null;

    if (self.tree.nodeTag(receiver_node) == .identifier) {
        const name = tokenText(&self.tree, self.tree.nodeMainToken(receiver_node));
        const skip_lookup = mem.eql(u8, name, "self") and
            (self.module_decl_index == null or
                self.module_decl_index.?.roots.get(name) == null);
        if (!skip_lookup) {
            const type_info = resolver.typeOf(mod_path, receiver_node);
            if (type_info != .unknown) return type_info;
        }
        var current = receiver_node;
        while (true) {
            const parent = self.parent_map[@backingInt(current)].unwrap() orelse return null;
            if (self.tree.nodeTag(parent) == .fn_decl) {
                const type_node = self.findParamTypeNode(parent, name) orelse return null;
                const key: u32 = @backingInt(type_node);
                if (self.param_type_cache.get(key)) |cached| return cached;
                const info = resolver.typeOf(mod_path, type_node);
                // ziglint-ignore: Z026 -- a cache write is an optimization, not correctness
                self.param_type_cache.put(self.allocator, key, info) catch {};
                return info;
            }
            current = parent;
        }
    }

    const type_info = resolver.typeOf(mod_path, receiver_node);
    if (type_info != .unknown) return type_info;
    return null;
}

/// Method lookup treats pointers and optionals as transparent: `self: *Foo`
/// dispatches to `Foo`'s methods.
fn unwrapPointerTypeInfo(type_info: TypeResolver.TypeInfo) TypeResolver.TypeInfo {
    var current = type_info;
    while (true) {
        current = switch (current) {
            .pointer => |p| (p.child orelse return current).*,
            .optional => |o| (o.child orelse return current).*,
            else => return current,
        };
    }
}

/// Reports calls made through a deprecated stdlib namespace.
///
/// A module deprecation is documented on the namespace declaration itself
/// (`/// Deprecated, use ...` above `pub const path = @import(...)`), so
/// checking only the called declaration misses `std.fs.path.basename(path)`.
fn checkStdlibNamespaceDeprecation(
    self: *Linter,
    path: []const u8,
    name_token: Ast.TokenIndex,
) void {
    const resolver = self.type_resolver orelse return;

    var end = path.len;
    while (end > 0) {
        const dot = mem.findScalarLast(u8, path[0..end], '.');
        const parent = if (dot) |i| path[0..i] else "";
        const name = if (dot) |i| path[i + 1 .. end] else path[0..end];

        if (resolver.findStdlibDecl(parent, name)) |decl| {
            // Name the namespace (`std.fs.path`) in the message, not the
            // function that is not itself deprecated.
            const namespace = self.allocator.print("std.{s}", .{path[0..end]}) catch return;
            defer self.allocator.free(namespace);
            if (self.checkDefDeprecation(decl, name_token, namespace)) return;
        }

        end = dot orelse 0;
    }
}

fn checkDefDeprecation(
    self: *Linter,
    def: TypeResolver.MethodDef,
    name_token: Ast.TokenIndex,
    display_name: []const u8,
) bool {
    const resolver = self.type_resolver orelse return false;
    const mod = resolver.graph.getModule(def.module_path) orelse return false;

    // Check cache first
    const cache_key: DeprecationKey = .init(def.module_path, def.node);
    if (self.deprecation_cache.get(cache_key)) |is_deprecated| {
        if (!is_deprecated) return false;

        // Still deprecated, extract doc comment for the error message
        const doc = doc_comments.getDocComment(
            self.allocator,
            &mod.tree,
            def.node,
        ) orelse return false;
        defer self.allocator.free(doc);

        const loc = self.tokenLocation(name_token);
        const msg = self.allocator.print(
            "'{s}' is deprecated: {s}",
            .{ display_name, deprecationSummary(doc) },
        ) catch return false;
        self.allocated_contexts.append(self.allocator, msg) catch {
            self.allocator.free(msg);
            return false;
        };
        self.report(loc, .Z011, msg);
        return true;
    }

    // Not in cache, extract doc comment and cache the result
    const doc = doc_comments.getDocComment(self.allocator, &mod.tree, def.node) orelse {
        // No doc comment, cache as not deprecated (cache failure is non-critical)
        self.deprecation_cache.put(self.allocator, cache_key, false) catch return false;
        return false;
    };
    defer self.allocator.free(doc);

    const is_deprecated = containsDeprecated(doc);

    if (is_deprecated) {
        // Cache before reporting (cache failure is non-critical)
        self.deprecation_cache.put(self.allocator, cache_key, true) catch return true;

        const loc = self.tokenLocation(name_token);
        const msg = self.allocator.print(
            "'{s}' is deprecated: {s}",
            .{ display_name, deprecationSummary(doc) },
        ) catch return false;
        self.allocated_contexts.append(self.allocator, msg) catch {
            self.allocator.free(msg);
            return false;
        };
        self.report(loc, .Z011, msg);
        return true;
    }

    // Not deprecated, cache the result (cache failure is non-critical)
    self.deprecation_cache.put(self.allocator, cache_key, false) catch return false;
    return false;
}

fn containsDeprecated(text: []const u8) bool {
    var lines = mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw_line| {
        const line = mem.trim(u8, raw_line, " \t\r");
        if (isDeprecationLine(line)) return true;
    }
    return false;
}

/// Whether a doc comment line announces the deprecation.
fn isDeprecationLine(line: []const u8) bool {
    if (ascii.startsWithIgnoreCase(line, "deprecated")) {
        if (line.len == "deprecated".len) return true;
        const separator = line["deprecated".len];
        if (separator == ':' or separator == ';' or separator == ',' or
            separator == '.' or separator == ' ') return true;
    }
    return ascii.startsWithIgnoreCase(line, "this function is deprecated");
}

/// The deprecation line of a doc comment, for the diagnostic message. A
/// comment can run to several lines (`std.mem.Allocator.dupeZ` continues with
/// a description) and a diagnostic is one line.
fn deprecationSummary(doc: []const u8) []const u8 {
    var lines = mem.splitScalar(u8, doc, '\n');
    var first: ?[]const u8 = null;
    while (lines.next()) |raw_line| {
        const line = mem.trim(u8, raw_line, " \t\r");
        if (isDeprecationLine(line)) return line;
        if (first == null and line.len != 0) first = line;
    }
    return first orelse doc;
}

fn checkCompoundAssert(self: *Linter, node: Ast.Node.Index) void {
    if (!self.config.isRuleEnabled(.Z016)) return;
    var buf: [1]Ast.Node.Index = undefined;
    const call = self.tree.fullCall(&buf, node) orelse return;

    // Most calls cannot report Z016. Check the argument shape before
    // resolving the callee path.
    if (call.ast.params.len == 0) return;
    const arg = call.ast.params[0];
    if (self.tree.nodeTag(arg) != .bool_and) return;

    if (!self.isStdDebugAssert(call.ast.fn_expr)) return;

    const loc = self.tokenLocation(self.tree.nodeMainToken(node));
    self.report(loc, .Z016, "and");
}

fn isStdDebugAssert(self: *Linter, node: Ast.Node.Index) bool {
    if (self.isStdDebugAssertField(node)) return true;
    if (self.tree.nodeTag(node) != .identifier) return false;

    const name = self.tree.tokenSlice(self.tree.nodeMainToken(node));
    for (self.tree.rootDecls()) |decl| {
        const var_decl = self.tree.fullVarDecl(decl) orelse continue;
        const name_token = var_decl.ast.mut_token + 1;
        if (!mem.eql(u8, self.tree.tokenSlice(name_token), name)) continue;
        const init_node = var_decl.ast.init_node.unwrap() orelse return false;
        return self.isStdDebugAssertField(init_node);
    }
    return false;
}

fn isStdDebugAssertField(self: *Linter, node: Ast.Node.Index) bool {
    if (self.tree.nodeTag(node) != .field_access) return false;
    const assert_access = self.tree.nodeData(node).node_and_token;
    if (!mem.eql(u8, self.tree.tokenSlice(assert_access[1]), "assert")) return false;

    const debug_node = assert_access[0];
    if (self.tree.nodeTag(debug_node) != .field_access) return false;
    const debug_access = self.tree.nodeData(debug_node).node_and_token;
    if (!mem.eql(u8, self.tree.tokenSlice(debug_access[1]), "debug")) return false;

    return self.isStdImport(debug_access[0]);
}

fn isStdImport(self: *Linter, node: Ast.Node.Index) bool {
    if (self.tree.nodeTag(node) == .identifier) {
        const name = self.tree.tokenSlice(self.tree.nodeMainToken(node));
        for (self.tree.rootDecls()) |decl| {
            const var_decl = self.tree.fullVarDecl(decl) orelse continue;
            const name_token = var_decl.ast.mut_token + 1;
            if (!mem.eql(u8, self.tree.tokenSlice(name_token), name)) continue;
            const init_node = var_decl.ast.init_node.unwrap() orelse return false;
            return self.isDirectStdImport(init_node);
        }
        return false;
    }

    return self.isDirectStdImport(node);
}

fn isDirectStdImport(self: *Linter, node: Ast.Node.Index) bool {
    const main_token = self.tree.nodeMainToken(node);
    if (!mem.eql(u8, self.tree.tokenSlice(main_token), "@import")) return false;
    var buf: [2]Ast.Node.Index = undefined;
    const params = self.tree.builtinCallParams(&buf, node) orelse return false;
    if (params.len != 1) return false;
    return mem.eql(u8, self.tree.tokenSlice(self.tree.nodeMainToken(params[0])), "\"std\"");
}

fn checkRedundantType(self: *Linter, node: Ast.Node.Index, check_field_access: bool) void {
    const tag = self.tree.nodeTag(node);

    if (isExplicitStructInit(tag)) {
        var buf: [2]Ast.Node.Index = undefined;
        const struct_init = self.tree.fullStructInit(&buf, node) orelse return;
        const type_node = struct_init.ast.type_expr.unwrap() orelse return;
        const type_token = self.tree.nodeMainToken(type_node);
        const loc = self.tokenLocation(type_token);
        // Get the fields part (everything after the type name)
        const full_expr = self.getNodeSource(node);
        const type_name = self.tree.tokenSlice(type_token);
        // Find where the type name ends and extract the { ... } part
        const brace_start = mem.find(u8, full_expr, "{") orelse return;
        const fields_part = truncateExpr(full_expr[brace_start..]);
        const full_truncated = truncateExpr(full_expr);
        const msg = self.allocator.print(
            ".{s}\x00{s}",
            .{ fields_part, full_truncated },
        ) catch return;
        self.allocated_contexts.append(self.allocator, msg) catch {
            self.allocator.free(msg);
            return;
        };
        _ = type_name;
        self.report(loc, .Z010, msg);
    } else if (check_field_access and tag == .field_access) {
        // Only flag if the LHS is a PascalCase identifier (likely a type/enum)
        const data = self.tree.nodeData(node).node_and_token;
        const lhs = data[0];
        if (self.tree.nodeTag(lhs) != .identifier) return;
        const lhs_name = self.tree.tokenSlice(self.tree.nodeMainToken(lhs));
        if (!isPascalCase(lhs_name)) return;
        const field_token = data[1];
        const field_name = self.tree.tokenSlice(field_token);

        // With a resolver, require the qualified value to be a valid anonymous
        // form for the expected type. An enum member needs the enum as the
        // expected type. A struct constant is a decl literal only when the
        // receiver is the expected type and the constant is declared in that
        // type with the same type; `Ssa.no_tie` in a `u32` result stays
        // qualified because the namespace of `u32` does not contain `no_tie`.
        // Without a resolver, keep the old syntactic check for standalone
        // unit tests.
        if (self.type_resolver) |resolver| {
            const mod_path = self.module_path orelse return;
            if (!resolver.isTypeRef(mod_path, lhs)) return;
            const receiver_type = resolver.typeOf(mod_path, lhs);
            if (receiver_type == .unknown) return;
            const expected = self.expectedValueType(node) orelse return;
            const target = unwrapTargetType(expected);
            if (target == .unknown) return;
            if (!resolver.sameType(receiver_type, target)) return;
            if (!resolver.isEnumType(mod_path, lhs)) {
                const decl_type = resolver.declLiteralType(receiver_type, field_name);
                if (decl_type == .unknown) return;
                if (!resolver.sameType(decl_type, receiver_type)) return;
            }
        }

        const loc = self.tokenLocation(self.tree.nodeMainToken(lhs));
        // Full expression is "Type.field"
        const full_expr = truncateExpr(self.getNodeSource(node));
        const msg = self.allocator.print(".{s}\x00{s}", .{ field_name, full_expr }) catch return;
        self.allocated_contexts.append(self.allocator, msg) catch {
            self.allocator.free(msg);
            return;
        };
        self.reportWithFixes(loc, .Z010, msg, self.declLiteralFixes(lhs, field_token));
    }
}

fn getNodeSource(self: *Linter, node: Ast.Node.Index) []const u8 {
    return getNodeSourceFromTree(&self.tree, node);
}

fn getNodeSourceFromTree(tree: *const Ast, node: Ast.Node.Index) []const u8 {
    const token_starts = tree.tokens.items(.start);
    const first_token = tree.firstToken(node);
    const last_token = tree.lastToken(node);
    const start = token_starts[first_token];
    const end = token_starts[last_token] + tree.tokenSlice(last_token).len;
    return tree.source[start..end];
}

fn truncateExpr(expr: []const u8) []const u8 {
    const max_len = 32;
    if (expr.len <= max_len) return expr;
    // Find a good break point (after opening brace if present)
    if (mem.find(u8, expr[0..@min(max_len, expr.len)], "{")) |brace| {
        return expr[0 .. brace + 1];
    }
    return expr[0..max_len];
}

fn isExplicitStructInit(tag: Ast.Node.Tag) bool {
    return switch (tag) {
        .struct_init,
        .struct_init_comma,
        .struct_init_one,
        .struct_init_one_comma,
        => true,
        else => false,
    };
}

fn isValidFunctionName(name: []const u8) bool {
    if (name.len == 0) return false;
    // Must start with lowercase letter
    if (name[0] >= 'A' and name[0] <= 'Z') return false;
    // Leading underscore is allowed (private/internal convention)
    if (name[0] == '_') return true;

    // No underscores allowed in camelCase (except leading)
    for (name) |c| {
        if (c == '_') return false;
    }

    return true;
}

fn isPascalCase(name: []const u8) bool {
    if (name.len == 0) return false;
    if (name[0] < 'A' or name[0] > 'Z') return false;
    for (name) |c| {
        if (c == '_') return false;
    }
    return true;
}

fn isSnakeCase(name: []const u8) bool {
    if (name.len == 0) return false;
    if (name[0] == '_') return true;
    for (name) |c| {
        if (c >= 'A' and c <= 'Z') return false;
    }
    return true;
}

/// Returns true if the identifier has an underscore prefix (but not just `_` or `__`).
fn hasUnderscorePrefix(name: []const u8) bool {
    if (name.len < 2) return false;
    if (name[0] != '_') return false;
    // Allow `__` double-underscore prefix (e.g., `__builtin`)
    if (name[1] == '_') return false;
    return true;
}

/// Checks if a name has incorrect acronym casing (e.g., XMLParser instead of XmlParser).
/// Returns the suggested fix if there's an issue, null otherwise.
fn checkAcronymCasing(allocator: Allocator, name: []const u8) ?[]const u8 {
    if (name.len < 2) return null;

    // Find sequences of 2+ uppercase letters that should be title-cased
    // XMLParser -> XmlParser (XML at start)
    // readXML -> readXml (XML at end)
    // HTTPSConnection -> HttpsConnection (HTTPS at start)
    // getHTTPSConnection -> getHttpsConnection (HTTPS in middle)

    var result = allocator.alloc(u8, name.len) catch return null;
    @memcpy(result, name);
    var has_issue = false;

    var i: usize = 0;
    while (i < name.len) {
        if (isUppercase(name[i])) {
            // Found start of potential acronym
            const start = i;
            var end = i + 1;
            while (end < name.len and isUppercase(name[end])) {
                end += 1;
            }

            const acronym_len = end - start;
            if (acronym_len >= 2) {
                // We have 2+ consecutive uppercase letters
                // Check if this is at the end or followed by lowercase
                if (end < name.len and isLowercase(name[end])) {
                    // e.g., "XMLParser" - the last letter of "XML" is part of "Parser"
                    // Convert all but last uppercase to lowercase: "XmlParser"
                    for (start + 1..end - 1) |j| {
                        result[j] = toLowercase(name[j]);
                    }
                    if (acronym_len > 2) has_issue = true;
                } else {
                    // At end or followed by non-alpha (e.g., "readXML" or "XML123")
                    // Convert all but first to lowercase: "readXml" or "Xml123"
                    for (start + 1..end) |j| {
                        result[j] = toLowercase(name[j]);
                    }
                    if (acronym_len >= 2) has_issue = true;
                }
            }
            i = end;
        } else {
            i += 1;
        }
    }

    if (has_issue) {
        return result;
    } else {
        allocator.free(result);
        return null;
    }
}

fn isUppercase(c: u8) bool {
    return c >= 'A' and c <= 'Z';
}

fn isLowercase(c: u8) bool {
    return c >= 'a' and c <= 'z';
}

fn toLowercase(c: u8) u8 {
    if (c >= 'A' and c <= 'Z') return c + 32;
    return c;
}

/// Words that are considered redundant in identifier names per the Zig style guide.
const redundant_words = [_][]const u8{
    "Value",
    "Data",
    "Context",
    "Manager",
    "State",
    "utils",
    "misc",
    "Util",
    "Utils",
    "Misc",
};

/// Checks if a name contains a redundant word and returns it if found.
fn findRedundantWord(name: []const u8) ?[]const u8 {
    // Check if the name contains any redundant word as a complete word boundary
    for (redundant_words) |word| {
        if (containsWordBoundary(name, word)) {
            return word;
        }
    }
    return null;
}

/// Returns true if name contains word at a word boundary (start, end, or camelCase boundary).
fn containsWordBoundary(name: []const u8, word: []const u8) bool {
    if (word.len > name.len) return false;

    // Check if name equals word exactly
    if (mem.eql(u8, name, word)) return true;

    // Check if name starts with word followed by uppercase or end
    if (mem.startsWith(u8, name, word)) {
        if (word.len == name.len) return true;
        const next = name[word.len];
        // Word boundary: followed by uppercase (camelCase) or non-alpha
        if (isUppercase(next) or (!isLowercase(next) and !isUppercase(next))) return true;
    }

    // Check if name ends with word preceded by lowercase
    if (mem.endsWith(u8, name, word) and name.len > word.len) {
        const prev = name[name.len - word.len - 1];
        if (isLowercase(prev)) return true;
    }

    // Check for word in middle with camelCase boundaries
    var i: usize = 1;
    while (i + word.len <= name.len) {
        if (mem.startsWith(u8, name[i..], word)) {
            const prev = name[i - 1];
            // Must be preceded by lowercase (camelCase boundary)
            if (isLowercase(prev)) {
                if (i + word.len == name.len) return true;
                const next = name[i + word.len];
                // Must be followed by uppercase or non-alpha
                if (isUppercase(next) or (!isLowercase(next) and !isUppercase(next))) return true;
            }
        }
        i += 1;
    }

    return false;
}

/// Returns true if the identifier is a primitive type (e.g., i32, u8, f64, bool, etc.)
fn isPrimitiveType(name: []const u8) bool {
    const primitives = [_][]const u8{
        "bool",     "true",         "false",          "null",        "undefined",
        "noreturn", "void",         "anyopaque",      "anyerror",    "anytype",
        "anyframe", "comptime_int", "comptime_float", "isize",       "usize",
        "c_char",   "c_short",      "c_ushort",       "c_int",       "c_uint",
        "c_long",   "c_ulong",      "c_longlong",     "c_ulonglong", "c_longdouble",
        "f16",      "f32",          "f64",            "f80",         "f128",
    };
    for (primitives) |p| {
        if (mem.eql(u8, name, p)) return true;
    }
    // Check for integer types: i{N}, u{N} where N is digits
    if (name.len >= 2 and (name[0] == 'i' or name[0] == 'u')) {
        for (name[1..]) |c| {
            if (c < '0' or c > '9') return false;
        }
        return true;
    }
    return false;
}

fn isTypeAlias(self: *Linter, var_decl: Ast.full.VarDecl) bool {
    const init_node = var_decl.ast.init_node.unwrap() orelse return false;

    // With a module graph, ask the resolver instead of guessing from callee
    // name shape: a camelCase type-fn (std.log-style `withContext`) still
    // yields a type. Only a positive answer counts; `unknown` falls through
    // to the syntactic checks below.
    if (self.type_resolver) |resolver| {
        if (self.module_path) |mod_path| {
            switch (resolver.typeOf(mod_path, init_node)) {
                .type_type => return true,
                else => {},
            }
        }
    }

    const tag = self.tree.nodeTag(init_node);
    return switch (tag) {
        .identifier => blk: {
            const token = self.tree.tokenSlice(self.tree.nodeMainToken(init_node));
            break :blk mem.eql(
                u8,
                token,
                "type",
            ) or isPascalCase(token) or isPrimitiveType(token);
        },
        .field_access => blk: {
            const data = self.tree.nodeData(init_node).node_and_token;
            const field_name = self.tree.tokenSlice(data[1]);
            break :blk isPascalCase(field_name);
        },
        .builtin_call_two, .builtin_call_two_comma, .builtin_call, .builtin_call_comma => blk: {
            const token = self.tree.tokenSlice(self.tree.nodeMainToken(init_node));
            break :blk mem.eql(
                u8,
                token,
                "@import",
            ) or TypeResolver.isTypeReturningBuiltin(token);
        },
        .call_one, .call_one_comma => blk: {
            // Check if calling a PascalCase function (type constructor)
            const callee = self.tree.nodeData(init_node).node_and_opt_node[0];
            const callee_tag = self.tree.nodeTag(callee);
            if (callee_tag == .identifier) {
                const fn_name = self.tree.tokenSlice(self.tree.nodeMainToken(callee));
                break :blk isPascalCase(fn_name);
            } else if (callee_tag == .field_access) {
                const data = self.tree.nodeData(callee).node_and_token;
                const field_name = self.tree.tokenSlice(data[1]);
                break :blk isPascalCase(field_name);
            }
            break :blk false;
        },
        .call, .call_comma => blk: {
            // Check if calling a PascalCase function (type constructor)
            const callee = self.tree.nodeData(init_node).node_and_extra[0];
            const callee_tag = self.tree.nodeTag(callee);
            if (callee_tag == .identifier) {
                const fn_name = self.tree.tokenSlice(self.tree.nodeMainToken(callee));
                break :blk isPascalCase(fn_name);
            } else if (callee_tag == .field_access) {
                const data = self.tree.nodeData(callee).node_and_token;
                const field_name = self.tree.tokenSlice(data[1]);
                break :blk isPascalCase(field_name);
            }
            break :blk false;
        },
        .container_decl,
        .container_decl_trailing,
        .container_decl_two,
        .container_decl_two_trailing,
        .container_decl_arg,
        .container_decl_arg_trailing,
        .tagged_union,
        .tagged_union_trailing,
        .tagged_union_two,
        .tagged_union_two_trailing,
        .tagged_union_enum_tag,
        .tagged_union_enum_tag_trailing,
        .error_set_decl,
        .merge_error_sets,
        // Type expressions
        .array_type,
        .array_type_sentinel,
        .ptr_type_aligned,
        .ptr_type_sentinel,
        .ptr_type,
        .ptr_type_bit_range,
        .optional_type,
        .error_union,
        .fn_proto,
        .fn_proto_multi,
        .fn_proto_one,
        .fn_proto_simple,
        => true,
        .block_two,
        .block_two_semicolon,
        .block,
        .block_semicolon,
        .@"if",
        .if_simple,
        .@"switch",
        .switch_comma,
        => blk: {
            // These expressions can return either types or values.
            // Use PascalCase name as heuristic for type alias.
            const name_token = var_decl.ast.mut_token + 1;
            const name = self.tree.tokenSlice(name_token);
            break :blk isPascalCase(name);
        },
        else => false,
    };
}

/// Checks if the variable declaration is a function alias (assigning a camelCase identifier).
/// Function aliases are allowed to use camelCase names.
fn isFunctionAlias(self: *Linter, var_decl: Ast.full.VarDecl) bool {
    const init_node = var_decl.ast.init_node.unwrap() orelse return false;
    const tag = self.tree.nodeTag(init_node);
    return switch (tag) {
        .identifier => blk: {
            const token = self.tree.tokenSlice(self.tree.nodeMainToken(init_node));
            break :blk isCamelCase(token);
        },
        .field_access => blk: {
            const data = self.tree.nodeData(init_node).node_and_token;
            const field_name = self.tree.tokenSlice(data[1]);
            break :blk isCamelCase(field_name);
        },
        else => false,
    };
}

fn isCamelCase(name: []const u8) bool {
    if (name.len == 0) return false;
    // Must start with lowercase letter
    if (name[0] < 'a' or name[0] > 'z') return false;
    // No underscores allowed
    for (name) |c| {
        if (c == '_') return false;
    }
    return true;
}

fn isIgnored(self: *Linter, line: usize, rule: rules.Rule) bool {
    const bit = ruleMask(rule);

    for (self.ignore_ranges.items) |range| {
        if (line >= range.start and line < range.end and (range.mask & bit) != 0) return true;
    }

    if (self.line_ignores.items.len == 0) return false;

    // Check inline directive on this line
    if (self.lineHasIgnore(line, bit)) return true;

    // Check preceding comment-only lines (walk back through consecutive comments)
    var check_line = line;
    while (check_line > 0) {
        check_line -= 1;
        const prev_line = self.getLineText(check_line);
        const trimmed = mem.trimStart(u8, prev_line, " \t");
        if (!mem.startsWith(u8, trimmed, "//")) break;
        if (self.lineHasIgnore(check_line, bit)) return true;
    }

    return false;
}

fn lineHasIgnore(self: *Linter, line: usize, bit: u64) bool {
    for (self.line_ignores.items) |entry| {
        if (entry.line == line and (entry.mask & bit) != 0) return true;
    }
    return false;
}

/// True when any single-line ignore directive covers `line`: one attached to
/// the line itself, or one in the contiguous comment block above it.
fn hasSingleLineIgnore(self: *Linter, line: usize) bool {
    if (self.line_ignores.items.len == 0) return false;
    if (self.lineHasAnyIgnore(line)) return true;

    var check_line = line;
    while (check_line > 0) {
        check_line -= 1;
        const prev_line = self.getLineText(check_line);
        const trimmed = mem.trimStart(u8, prev_line, " \t");
        if (!mem.startsWith(u8, trimmed, "//")) break;
        if (self.lineHasAnyIgnore(check_line)) return true;
    }
    return false;
}

fn lineHasAnyIgnore(self: *Linter, line: usize) bool {
    for (self.line_ignores.items) |entry| {
        if (entry.line == line and entry.mask != 0) return true;
    }
    return false;
}

/// Collects ignore directives once per lint. This walks comment text itself
/// rather than raw lines, so a `ziglint-ignore` inside a string literal is not
/// mistaken for a directive.
fn buildIgnores(self: *Linter) void {
    var line: u32 = 0;
    var line_start: usize = 0;
    const check_len = self.config.isRuleEnabled(.Z024);
    const max_len = self.config.getLineLength();
    // ziglint-ignore: Z026 -- the line index is an optimization, not correctness
    self.line_starts.append(self.allocator, 0) catch {};

    // Depth per rule so nested blocks behave, and the start line of the
    // outermost block for each rule.
    var depth: [max_rule_mask_bits]u32 = @splat(0);
    var start: [max_rule_mask_bits]?u32 = @splat(null);

    var i: usize = 0;
    while (i < self.source.len) {
        switch (self.source[i]) {
            '"' => i = skipQuoted(self.source, i, '"'),
            '\'' => i = skipQuoted(self.source, i, '\''),
            '\\' => {
                // A multiline string line is string content to the end of the
                // line, including any `//` in it.
                if (i + 1 < self.source.len and self.source[i + 1] == '\\') {
                    while (i < self.source.len and self.source[i] != '\n') i += 1;
                } else i += 1;
            },
            '/' => {
                if (i + 1 >= self.source.len or self.source[i + 1] != '/') {
                    i += 1;
                    continue;
                }
                const comment_start = i;
                while (i < self.source.len and self.source[i] != '\n') i += 1;
                const directive =
                    parseIgnoreDirective(self.source[comment_start..i]) orelse continue;
                switch (directive.kind) {
                    .line => {
                        const entry = LineIgnore{ .line = line, .mask = directive.mask };
                        // ziglint-ignore: Z026 -- a dropped directive reports more, never less
                        self.line_ignores.append(self.allocator, entry) catch {};
                    },
                    .start => openIgnoreBlock(&depth, &start, directive.mask, line),
                    .end => closeIgnoreBlock(self, &depth, &start, directive.mask, line),
                }
            },
            '\n' => {
                if (check_len) self.recordLongLine(line, line_start, i, max_len);
                line += 1;
                i += 1;
                line_start = i;
                // ziglint-ignore: Z026 -- the line index is an optimization, not correctness
                self.line_starts.append(self.allocator, i) catch {};
            },
            else => i += 1,
        }
    }

    if (check_len and line_start < self.source.len) {
        self.recordLongLine(line, line_start, self.source.len, max_len);
    }

    // A block that is never closed runs to the end of the file.
    closeIgnoreBlock(self, &depth, &start, all_rules_mask, line + 1);
}

/// Line and column of `token`, looked up in the line-start index instead of
/// scanning the source from byte zero on every diagnostic.
fn tokenLocation(self: *Linter, token: Ast.TokenIndex) Ast.Location {
    const token_start = self.tree.tokenStart(token);
    var lo: usize = 0;
    var hi: usize = self.line_starts.items.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        if (self.line_starts.items[mid] <= token_start) {
            lo = mid + 1;
        } else {
            hi = mid;
        }
    }
    const line = if (lo > 0) lo - 1 else 0;
    const line_start = self.line_starts.items[line];
    var line_end = line_start;
    while (line_end < self.source.len and self.source[line_end] != '\n') line_end += 1;
    return .{
        .line = line,
        .column = token_start - line_start,
        .line_start = line_start,
        .line_end = line_end,
    };
}

/// Advances past a quoted literal. An unterminated literal stops at the newline
/// so the caller's line count stays honest.
fn skipQuoted(source: []const u8, start: usize, quote: u8) usize {
    var i = start + 1;
    while (i < source.len) {
        switch (source[i]) {
            '\\' => i += 2,
            '\n' => return i,
            else => {
                if (source[i] == quote) return i + 1;
                i += 1;
            },
        }
    }
    return source.len;
}

fn openIgnoreBlock(
    depth: *[max_rule_mask_bits]u32,
    start: *[max_rule_mask_bits]?u32,
    mask: u64,
    line: u32,
) void {
    var bits = mask;
    while (bits != 0) {
        const i = @ctz(bits);
        bits &= bits - 1;
        if (depth[i] == 0) start[i] = line;
        depth[i] += 1;
    }
}

/// Closes the listed rules and records a range for each that reaches depth 0,
/// so a nested block only ends when its outermost start is matched.
fn closeIgnoreBlock(
    self: *Linter,
    depth: *[max_rule_mask_bits]u32,
    start: *[max_rule_mask_bits]?u32,
    mask: u64,
    line: u32,
) void {
    var bits = mask;
    while (bits != 0) {
        const i = @ctz(bits);
        bits &= bits - 1;
        if (depth[i] == 0) continue;
        depth[i] -= 1;
        if (depth[i] != 0) continue;
        const begin = start[i] orelse continue;
        start[i] = null;
        if (line <= begin) continue;
        self.ignore_ranges.append(self.allocator, .{
            .start = begin,
            .end = line,
            .mask = @as(u64, 1) << @intCast(i),
            // ziglint-ignore: Z026 -- a dropped directive reports more, never less
        }) catch {};
    }
}

/// Parses a comment token such as `// ziglint-ignore: Z024`.
/// Returns null for any comment that is not a directive.
fn parseIgnoreDirective(comment: []const u8) ?IgnoreDirective {
    var text = mem.trimStart(u8, comment, "/");
    text = mem.trimStart(u8, text, "!");
    text = mem.trimStart(u8, text, " \t");

    // A bare start or end marker, like `zig fmt: off`, covers every rule. A
    // list that names no known rule silences nothing, so a typo cannot turn
    // into a blanket ignore.
    if (directiveList(text, "ziglint-ignore-start")) |list| {
        const mask = parseRuleMask(list, all_rules_mask);
        if (mask == 0) return null;
        return .{ .kind = .start, .mask = mask };
    }
    if (directiveList(text, "ziglint-ignore-end")) |list| {
        const mask = parseRuleMask(list, all_rules_mask);
        if (mask == 0) return null;
        return .{ .kind = .end, .mask = mask };
    }
    if (directiveList(text, "ziglint-ignore")) |list| {
        const mask = parseRuleMask(list, 0);
        if (mask == 0) return null;
        return .{ .kind = .line, .mask = mask };
    }
    return null;
}

/// Returns the text after `name`, with the optional `:` removed. Null when the
/// comment does not start with that directive name.
fn directiveList(text: []const u8, name: []const u8) ?[]const u8 {
    if (!mem.startsWith(u8, text, name)) return null;
    var rest = text[name.len..];
    rest = mem.trimStart(u8, rest, " \t");
    if (rest.len > 0 and rest[0] == ':') rest = rest[1..];
    return rest;
}

/// Reads a rule list separated by commas or whitespace. `all` means every rule,
/// and unknown names are ignored so a typo silences nothing. An empty list
/// yields `empty_mask`.
fn parseRuleMask(text: []const u8, empty_mask: u64) u64 {
    const trimmed = mem.trim(u8, text, " \t\r");
    if (trimmed.len == 0) return empty_mask;

    var mask: u64 = 0;
    var words = mem.tokenizeAny(u8, text, ", \t\r");
    while (words.next()) |word| {
        if (ascii.eqlIgnoreCase(word, "all")) return all_rules_mask;
        if (stdx.enums.stringToEnum(rules.Rule, word)) |rule| mask |= ruleMask(rule);
    }
    return mask;
}

fn getLineText(self: *Linter, line: usize) []const u8 {
    if (line >= self.line_starts.items.len) return "";
    const line_start = self.line_starts.items[line];
    if (line_start >= self.source.len) return "";
    const line_end = if (line + 1 < self.line_starts.items.len)
        self.line_starts.items[line + 1] - 1
    else
        self.source.len;
    return self.source[line_start..line_end];
}

fn checkLineLength(self: *Linter) void {
    if (!self.config.isRuleEnabled(.Z024)) return;
    const max_len = self.config.getLineLength();
    for (self.long_lines.items) |long| {
        const line_len = long.end - long.start;
        const context = self.allocator.print("{}\x00{}", .{ line_len, max_len }) catch continue;
        self.allocated_contexts.append(self.allocator, context) catch {
            self.allocator.free(context);
            continue;
        };
        self.reportLineLength(long.line, context, max_len, long.start, long.end);
    }
}

/// `line_end` is exclusive and may include a trailing `\r`; CRLF terminators
/// are not counted against the limit.
fn isSpaceTab(byte: u8) bool {
    return byte == ' ' or byte == '\t';
}

fn recordLongLine(self: *Linter, line: u32, line_start: usize, line_end: usize, max_len: u32) void {
    const has_cr = line_end > line_start and self.source[line_end - 1] == '\r';
    const content_end = if (has_cr) line_end - 1 else line_end;
    if (content_end - line_start <= max_len) return;
    self.long_lines.append(self.allocator, .{
        .line = line,
        .start = line_start,
        .end = content_end,
        // ziglint-ignore: Z026 -- a dropped long-line record only loses a diagnostic
    }) catch {};
}

fn reportLineLength(
    self: *Linter,
    line: usize,
    context: []const u8,
    max_len: u32,
    line_start: usize,
    line_end: usize,
) void {
    if (self.isIgnored(line, .Z024)) return;
    // Wrapping splits the line, so any directive that covered it would no
    // longer cover the code after the first line. Leave such lines alone.
    const fixes: []const Fix = if (self.hasSingleLineIgnore(line))
        &.{}
    else
        self.lineWrapFixes(line_start, line_end, max_len);

    self.diagnostics.append(self.allocator, .{
        .path = self.path,
        .line = @intCast(line + 1),
        .column = @intCast(max_len + 1),
        .rule = .Z024,
        .context = context,
        .fixes = fixes,
        // ziglint-ignore: Z026 -- on OOM the diagnostic is dropped, not the pass
    }) catch {};
}

/// Nesting limits for `lineWrapFixes`. Real lines nest far below these; a line
/// that exceeds them is left alone rather than risking a bogus edit.
const max_wrap_groups = 64;
const max_wrap_depth = 32;
const max_wrap_commas = 64;

const LineGroup = struct {
    open: usize,
    close: ?usize = null,
};

const LineComma = struct {
    /// Bracket depth the comma sits at.
    depth: usize,
    /// Record index of the innermost enclosing group; null at depth 0.
    group: ?usize,
    offset: usize,
};

const LineScan = struct {
    /// Every group opened on the line, in order. Records are never reused, so
    /// a comma's `group` keeps pointing at its own opener even after the group
    /// closes and a sibling opens at the same depth.
    groups: [max_wrap_groups]LineGroup,
    /// Indices into `groups` for the currently open groups.
    stack: [max_wrap_depth]usize,
    commas: [max_wrap_commas]LineComma,
    group_count: usize = 0,
    depth: usize = 0,
    comma_count: usize = 0,
    /// Byte offset of a `//` comment, when the line ends in one.
    comment_start: ?usize = null,
    /// A `=>` at depth 0 means a switch prong. Breaking the case list at a
    /// top-level comma turns `3, 4 =>` into two prongs and stops parsing.
    has_prong_arrow: bool = false,
};

/// Splits one line at its brackets and commas. Returns null when the line
/// cannot be scanned safely: an unterminated string or char literal, or a
/// `\\` multiline-string token, whose value a wrap would change.
fn scanLineForBreaks(source: []const u8, start: usize, end: usize) ?LineScan {
    var result: LineScan = .{ .groups = undefined, .stack = undefined, .commas = undefined };
    var i = start;
    while (i < end) {
        switch (source[i]) {
            '"' => {
                i += 1;
                while (i < end) {
                    if (source[i] == '\\') {
                        i += 2;
                        continue;
                    }
                    if (source[i] == '"') break;
                    i += 1;
                }
                if (i >= end) return null;
                i += 1;
            },
            '\'' => {
                i += 1;
                while (i < end) {
                    if (source[i] == '\\') {
                        i += 2;
                        continue;
                    }
                    if (source[i] == '\'') break;
                    i += 1;
                }
                if (i >= end) return null;
                i += 1;
            },
            '/' => {
                if (i + 1 < end and source[i + 1] == '/') {
                    result.comment_start = i;
                    break;
                }
                i += 1;
            },
            '\\' => {
                if (i + 1 < end and source[i + 1] == '\\') return null;
                i += 1;
            },
            '(', '[', '{' => {
                if (result.group_count == max_wrap_groups) return null;
                if (result.depth == max_wrap_depth) return null;
                result.groups[result.group_count] = .{ .open = i };
                result.stack[result.depth] = result.group_count;
                result.group_count += 1;
                result.depth += 1;
                i += 1;
            },
            ')', ']', '}' => {
                if (result.depth > 0) {
                    result.depth -= 1;
                    result.groups[result.stack[result.depth]].close = i;
                }
                i += 1;
            },
            ',' => {
                if (result.comma_count == max_wrap_commas) return null;
                result.commas[result.comma_count] = .{
                    .depth = result.depth,
                    .group = if (result.depth > 0) result.stack[result.depth - 1] else null,
                    .offset = i,
                };
                result.comma_count += 1;
                i += 1;
            },
            '=' => {
                if (result.depth == 0 and i + 1 < end and source[i + 1] == '>') {
                    result.has_prong_arrow = true;
                }
                i += 1;
            },
            else => i += 1,
        }
    }
    return result;
}

/// Builds the edits that wrap one over-long line: break after the shallowest
/// enclosing opener, after each comma at that depth, and before the matching
/// closer. Deeper commas are handled by the next `--fix` pass.
///
/// A trailing comma is what makes `Ast.render` keep the construct multi-line;
/// without one it joins the arguments back onto a single line and the fix
/// undoes itself. So the closer edit usually inserts `,\n`, not just `\n`.
///
/// Edits insert bare newlines and indentation comes from re-rendering the
/// file, so no column arithmetic happens here.
fn lineWrapFixes(self: *Linter, line_start: usize, line_end: usize, max_len: u32) []const Fix {
    const scan = scanLineForBreaks(self.source, line_start, line_end) orelse return &.{};

    // A trailing comment can be the only thing over the limit. Wrapping the
    // code then churns it without making the line fit.
    const code_end = scan.comment_start orelse line_end;
    if (code_end - line_start <= max_len) return &.{};
    if (scan.comma_count == 0) return &.{};

    // Only commas that can grow a line break matter. A separator that ends the
    // line (`f(a, b),` inside a tuple) would break nothing, and counting it
    // would hide the real list one level down. A switch prong's case list is
    // never a candidate: see `has_prong_arrow`.
    var min_depth: usize = std.math.maxInt(usize);
    for (scan.commas[0..scan.comma_count]) |comma| {
        if (comma.offset + 1 >= code_end) continue;
        if (scan.has_prong_arrow and comma.depth == 0) continue;
        min_depth = @min(min_depth, comma.depth);
    }
    if (min_depth == std.math.maxInt(usize)) return &.{};

    var edits: [max_wrap_commas + 3]Fix = undefined;
    var edit_count: usize = 0;

    // The list to explode is the one holding the first breakable comma at the
    // shallowest depth. Any other list on the line is left to a later pass.
    var group: ?LineGroup = null;
    for (scan.commas[0..scan.comma_count]) |comma| {
        if (comma.depth != min_depth or comma.offset + 1 >= code_end) continue;
        if (scan.has_prong_arrow and comma.depth == 0) continue;
        if (comma.group) |record| group = scan.groups[record];
        break;
    }

    // Close the exploded group on its own line. When the text before the
    // closer is `,` followed by spaces, the edit swallows the spaces; otherwise
    // a stray blank line would survive re-rendering.
    var close_fix: ?Fix = null;
    if (group) |g| {
        if (g.close) |close| {
            if (close < code_end) {
                var last = close;
                while (last > line_start and isSpaceTab(self.source[last - 1])) last -= 1;
                if (last > line_start and self.source[last - 1] == ',') {
                    close_fix = .{
                        .start = @intCast(last),
                        .end = @intCast(close),
                        .replacement = "\n",
                    };
                } else {
                    close_fix = .{
                        .start = @intCast(close),
                        .end = @intCast(close),
                        .replacement = ",\n",
                    };
                }
            }
        }
    }

    if (group) |g| {
        const after_open = g.open + 1;
        if (after_open < code_end and (close_fix == null or after_open < close_fix.?.start)) {
            edits[edit_count] = .{
                .start = @intCast(after_open),
                .end = @intCast(after_open),
                .replacement = "\n",
            };
            edit_count += 1;
        }
    }

    for (scan.commas[0..scan.comma_count]) |comma| {
        if (comma.depth != min_depth) continue;
        if (scan.has_prong_arrow and comma.depth == 0) continue;
        const after = comma.offset + 1;
        if (after >= code_end) continue;
        if (close_fix) |fix| {
            if (after >= fix.start) continue;
        }
        edits[edit_count] = .{
            .start = @intCast(after),
            .end = @intCast(after),
            .replacement = "\n",
        };
        edit_count += 1;
    }

    if (close_fix) |fix| {
        edits[edit_count] = fix;
        edit_count += 1;
    }

    if (edit_count == 0) return &.{};

    mem.sort(Fix, edits[0..edit_count], {}, fixStartsBefore);

    return self.ownFixes(edits[0..edit_count]);
}

/// Copies a fix list into memory the linter frees at deinit.
fn ownFixes(self: *Linter, fixes: []const Fix) []const Fix {
    const owned = self.allocator.dupe(Fix, fixes) catch return &.{};
    self.allocated_fixes.append(self.allocator, owned) catch {
        self.allocator.free(owned);
        return &.{};
    };
    return owned;
}

/// Deletes a declaration that sits on its own lines, including the trailing
/// newline. A declaration that shares a line with other code gets no fix:
/// deleting part of a line is not a mechanical edit.
fn declarationDeletionFixes(self: *Linter, node: Ast.Node.Index) []const Fix {
    const first = self.tree.firstToken(node);
    const last = self.tree.lastToken(node);
    if (first > last) return &.{};

    const start = self.tree.tokenStart(first);
    var end = self.tree.tokenStart(last) + self.tree.tokenSlice(last).len;
    if (start >= end or end > self.source.len) return &.{};

    // For a variable declaration the last token is the initializer, so the
    // statement terminator sits just past it.
    var probe = end;
    while (probe < self.source.len and isSpaceTab(self.source[probe])) probe += 1;
    if (probe < self.source.len and self.source[probe] == ';') end = probe + 1;

    var line_start = start;
    while (line_start > 0 and self.source[line_start - 1] != '\n') line_start -= 1;

    var line_end = end;
    while (line_end < self.source.len and self.source[line_end] != '\n') line_end += 1;

    for (self.source[line_start..start]) |c| {
        if (c != ' ' and c != '\t') return &.{};
    }
    for (self.source[end..line_end]) |c| {
        if (c != ' ' and c != '\t' and c != '\r') return &.{};
    }
    if (line_end < self.source.len) line_end += 1;

    const edits = [1]Fix{.{
        .start = @intCast(line_start),
        .end = @intCast(line_end),
        .replacement = "",
    }};
    return self.ownFixes(&edits);
}

fn fixStartsBefore(_: void, lhs: Fix, rhs: Fix) bool {
    if (lhs.start != rhs.start) return lhs.start < rhs.start;
    return lhs.end < rhs.end;
}

pub fn diagnosticCount(self: *const Linter, rule: rules.Rule) usize {
    var count: usize = 0;
    for (self.diagnostics.items) |d| {
        if (d.rule == rule) count += 1;
    }
    return count;
}

/// Void-map bookkeeping (seen identifiers, public/imported types). The lint
/// pass must survive OOM, so put failures are swallowed here, once.
fn track(self: *Linter, map: *std.StringHashMapUnmanaged(void), key: []const u8) void {
    // ziglint-ignore: Z026 -- bookkeeping must survive OOM mid-lint
    map.put(self.allocator, key, {}) catch {};
}

/// Diagnostic-context strings are freed at deinit; registering one must
/// survive OOM the same way.
fn trackContext(self: *Linter, context: []const u8) void {
    // ziglint-ignore: Z026 -- bookkeeping must survive OOM mid-lint
    self.allocated_contexts.append(self.allocator, context) catch {};
}

fn report(self: *Linter, loc: Ast.Location, rule: rules.Rule, context: []const u8) void {
    self.reportWithFixes(loc, rule, context, &.{});
}

fn reportWithFixes(
    self: *Linter,
    loc: Ast.Location,
    rule: rules.Rule,
    context: []const u8,
    fixes: []const Fix,
) void {
    if (self.isIgnored(loc.line, rule)) return;

    const line: u32 = @intCast(loc.line + 1);
    const column: u32 = @intCast(loc.column + 1);

    // One diagnostic per rule, site, and subject. A signature that names the
    // same private type twice (`a: Hidden, b: Hidden`) reported the function
    // twice, which reads as two separate findings at one location.
    for (self.diagnostics.items) |existing| {
        if (existing.rule == rule and
            existing.line == line and
            existing.column == column and
            mem.eql(u8, existing.context, context)) return;
    }

    self.diagnostics.append(self.allocator, .{
        .path = self.path,
        .line = line,
        .column = column,
        .rule = rule,
        .context = context,
        .fixes = fixes,
        // ziglint-ignore: Z026 -- on OOM the diagnostic is dropped, not the pass
    }) catch {};
}

test "Z001: detect PascalCase function" {
    var linter: Linter = .init(testing.allocator, "fn MyFunc() void {}", "test.zig", null);
    defer linter.deinit();
    linter.lint();
    try testing.expectEqual(1, linter.diagnosticCount(.Z001));
}

test "Z001: allow camelCase function" {
    var linter: Linter = .init(testing.allocator, "fn myFunc() void {}", "test.zig", null);
    defer linter.deinit();
    linter.lint();
    try testing.expectEqual(0, linter.diagnosticCount(.Z001));
}

test "Z001: detect snake_case function" {
    var linter: Linter = .init(testing.allocator, "fn my_func() void {}", "test.zig", null);
    defer linter.deinit();
    linter.lint();
    try testing.expectEqual(1, linter.diagnosticCount(.Z001));
}

test "Z001: allow underscore prefix (private)" {
    var linter: Linter = .init(testing.allocator, "fn _privateFunc() void {}", "test.zig", null);
    defer linter.deinit();
    linter.lint();
    try testing.expectEqual(0, linter.diagnosticCount(.Z001));
}

test "Z001: allow single lowercase letter" {
    var linter: Linter = .init(testing.allocator, "fn f() void {}", "test.zig", null);
    defer linter.deinit();
    linter.lint();
    try testing.expectEqual(0, linter.diagnosticCount(.Z001));
}

test "Z002: detect initialized named discard" {
    var linter: Linter = .init(
        testing.allocator,
        "fn foo() void { const _x = 1; }",
        "test.zig",
        null,
    );
    defer linter.deinit();
    linter.lint();
    try testing.expectEqual(1, linter.diagnosticCount(.Z002));
}

test "Z002: allow plain discard _" {
    var linter: Linter = .init(testing.allocator, "fn foo() void { _ = bar(); }", "test.zig", null);
    defer linter.deinit();
    linter.lint();
    for (linter.diagnostics.items) |d| {
        try testing.expect(d.rule != rules.Rule.Z002);
    }
}

test "Z002: detect used initialized variable with underscore prefix" {
    var linter: Linter = .init(
        testing.allocator,
        "fn foo() u32 { const _x = 1; return _x; }",
        "test.zig",
        null,
    );
    defer linter.deinit();
    linter.lint();
    try testing.expectEqual(1, linter.diagnosticCount(.Z002));
}

test "Z002: allow double underscore __" {
    var linter: Linter = .init(
        testing.allocator,
        "fn foo() void { const __x = 1; }",
        "test.zig",
        null,
    );
    defer linter.deinit();
    linter.lint();
    for (linter.diagnostics.items) |d| {
        try testing.expect(d.rule != rules.Rule.Z002);
    }
}

test "Z003: detect parse error" {
    var linter: Linter = .init(testing.allocator, "const x = ", "test.zig", null);
    defer linter.deinit();
    linter.lint();
    try testing.expect(linter.diagnostics.items.len > 0);
    try testing.expectEqual(rules.Rule.Z003, linter.diagnostics.items[0].rule);
    try testing.expect(linter.diagnostics.items[0].context.len > 0);
}

test "Z003: valid code no parse error" {
    var linter: Linter = .init(testing.allocator, "const x: u32 = 42;", "test.zig", null);
    defer linter.deinit();
    linter.lint();
    try testing.expectEqual(0, linter.diagnosticCount(.Z003));
}

test "Z004: detect explicit struct init" {
    var linter: Linter = .init(
        testing.allocator,
        "const Foo = struct {}; fn bar() void { const x = Foo{}; _ = x; }",
        "test.zig",
        null,
    );
    defer linter.deinit();
    linter.lint();
    try testing.expectEqual(1, linter.diagnosticCount(.Z004));
}

test "Z004: detect explicit struct init with fields" {
    var linter: Linter = .init(
        testing.allocator,
        "const Foo = struct { x: u32 }; fn bar() void { const f = Foo{ .x = 1 }; _ = f; }",
        "test.zig",
        null,
    );
    defer linter.deinit();
    linter.lint();
    try testing.expectEqual(1, linter.diagnosticCount(.Z004));
}

test "Z004: diagnostic includes declaration name and actual type" {
    var linter: Linter = .init(
        testing.allocator,
        "const Foo = struct {}; fn bar() void { var item = Foo{}; _ = &item; }",
        "test.zig",
        null,
    );
    defer linter.deinit();
    linter.lint();
    for (linter.diagnostics.items) |diagnostic| {
        if (diagnostic.rule == .Z004) {
            try testing.expectEqualStrings("item\x00Foo", diagnostic.context);
        }
    }
}

test "Z004: allow anonymous struct init with type annotation" {
    var linter: Linter = .init(
        testing.allocator,
        "const Foo = struct {}; fn bar() void { const x: Foo = .{}; _ = x; }",
        "test.zig",
        null,
    );
    defer linter.deinit();
    linter.lint();
    try testing.expectEqual(0, linter.diagnosticCount(.Z004));
}

test "Z004: allow anonymous struct init with fields" {
    var linter: Linter = .init(
        testing.allocator,
        "const Foo = struct { x: u32 }; fn bar() void { const f: Foo = .{ .x = 1 }; _ = f; }",
        "test.zig",
        null,
    );
    defer linter.deinit();
    linter.lint();
    try testing.expectEqual(0, linter.diagnosticCount(.Z004));
}

test "Z005: detect lowercase type function" {
    var linter: Linter = .init(
        testing.allocator,
        "fn myType() type { return struct {}; }",
        "test.zig",
        null,
    );
    defer linter.deinit();
    linter.lint();
    try testing.expectEqual(1, linter.diagnosticCount(.Z005));
}

test "Z005: detect snake_case type function" {
    var linter: Linter = .init(
        testing.allocator,
        "fn my_type() type { return struct {}; }",
        "test.zig",
        null,
    );
    defer linter.deinit();
    linter.lint();
    try testing.expectEqual(1, linter.diagnosticCount(.Z005));
}

test "Z005: allow PascalCase type function" {
    var linter: Linter = .init(
        testing.allocator,
        "fn MyType() type { return struct {}; }",
        "test.zig",
        null,
    );
    defer linter.deinit();
    linter.lint();
    try testing.expectEqual(0, linter.diagnosticCount(.Z005));
}

test "Z005: allow PascalCase generic type function" {
    var linter: Linter = .init(
        testing.allocator,
        "fn ArrayList(comptime T: type) type { return struct {}; }",
        "test.zig",
        null,
    );
    defer linter.deinit();
    linter.lint();
    try testing.expectEqual(0, linter.diagnosticCount(.Z005));
}

test "Z006: detect camelCase variable" {
    var linter: Linter = .init(
        testing.allocator,
        "fn foo() void { const myVar = 1; _ = myVar; }",
        "test.zig",
        null,
    );
    defer linter.deinit();
    linter.lint();
    try testing.expectEqual(1, linter.diagnosticCount(.Z006));
}

test "Z006: allow @Vector type alias" {
    var linter: Linter = .init(testing.allocator,
        \\const chunk_bytes = 32;
        \\const Chunk = @Vector(chunk_bytes, u8);
    , "test.zig", null);
    defer linter.deinit();
    linter.lint();
    try testing.expectEqual(0, linter.diagnosticCount(.Z006));
}

test "Z012: member-of-module type alias is imported, not private" {
    // `const Action = @import("actions.zig").Action;` — a file-local alias
    // to a type that is pub at its definition. 0.6.0 resolved the member
    // access to unknown and treated that as an authoritative "not
    // imported", flagging every pub fn using the alias (115 hits across
    // one migration alone).
    var tmp_dir = testing.tmpDir(.{});
    defer tmp_dir.cleanup();
    try tmp_dir.dir.writeFile(testing.io, .{
        .sub_path = "actions.zig",
        .data =
        \\pub const Action = struct { kind: u32 };
        ,
    });
    try tmp_dir.dir.writeFile(testing.io, .{
        .sub_path = "reducers.zig",
        .data =
        \\const Action = @import("actions.zig").Action;
        \\pub fn apply(action: Action) Action {
        \\    return action;
        \\}
        ,
    });
    const path = try tmp_dir.dir.realPathFileAlloc(testing.io, "reducers.zig", testing.allocator);
    defer testing.allocator.free(path);

    var graph: ModuleGraph = try .init(testing.allocator, testing.io, path, null);
    defer graph.deinit();
    var resolver: TypeResolver = .init(testing.allocator, &graph);
    defer resolver.deinit();

    const source = try testing.allocator.dupeSentinel(u8, graph.getModule(path).?.source, 0);
    defer testing.allocator.free(source);

    var linter: Linter = .initWithSemantics(
        testing.allocator,
        source,
        path,
        &resolver,
        path,
        null,
    );
    defer linter.deinit();
    linter.lint();
    try testing.expectEqual(0, linter.diagnosticCount(.Z012));
}

test "Z012: bare module-name import falls back to syntax" {
    // `@import("runtime")` — a build-declared module name. The module
    // graph resolves only std, builtin, and relative .zig imports, so the
    // resolver answers unknown; the syntactic import check must still run.
    var tmp_dir = testing.tmpDir(.{});
    defer tmp_dir.cleanup();
    try tmp_dir.dir.writeFile(testing.io, .{
        .sub_path = "runtime.zig",
        .data =
        \\pub const address = struct {
        \\    pub const Address = struct { host: []const u8 };
        \\};
        ,
    });
    try tmp_dir.dir.writeFile(testing.io, .{
        .sub_path = "listen_port.zig",
        .data =
        \\const Address = @import("runtime").address.Address;
        \\pub fn reserve(address: *Address) void {
        \\    _ = address;
        \\}
        ,
    });
    const path = try tmp_dir.dir.realPathFileAlloc(
        testing.io,
        "listen_port.zig",
        testing.allocator,
    );
    defer testing.allocator.free(path);

    var graph: ModuleGraph = try .init(testing.allocator, testing.io, path, null);
    defer graph.deinit();
    var resolver: TypeResolver = .init(testing.allocator, &graph);
    defer resolver.deinit();

    const source = try testing.allocator.dupeSentinel(u8, graph.getModule(path).?.source, 0);
    defer testing.allocator.free(source);

    var linter: Linter = .initWithSemantics(
        testing.allocator,
        source,
        path,
        &resolver,
        path,
        null,
    );
    defer linter.deinit();
    linter.lint();
    try testing.expectEqual(0, linter.diagnosticCount(.Z012));
}

test "Z006: resolver sees camelCase type-fn call as type alias" {
    // `withContext` returns `type` but keeps a std.log-style camelCase name,
    // so the syntactic PascalCase-callee check cannot recognize the alias.
    // With a module graph the resolver must answer "is this a type?".
    var tmp_dir = testing.tmpDir(.{});
    defer tmp_dir.cleanup();
    try tmp_dir.dir.writeFile(testing.io, .{
        .sub_path = "log.zig",
        .data =
        \\pub const Logger = struct { pub fn info() void {} };
        \\pub fn withContext(comptime Ctx: type, comptime scope: anytype) type {
        \\    _ = Ctx;
        \\    _ = scope;
        \\    return Logger;
        \\}
        ,
    });
    try tmp_dir.dir.writeFile(testing.io, .{
        .sub_path = "main.zig",
        .data =
        \\const logging = @import("log.zig");
        \\const Ctx = struct { a: u32 };
        \\const ConnLog = logging.withContext(Ctx, .conn);
        ,
    });
    const main_path = try tmp_dir.dir.realPathFileAlloc(testing.io, "main.zig", testing.allocator);
    defer testing.allocator.free(main_path);

    var graph: ModuleGraph = try .init(testing.allocator, testing.io, main_path, null);
    defer graph.deinit();
    var resolver: TypeResolver = .init(testing.allocator, &graph);
    defer resolver.deinit();

    const source = try testing.allocator.dupeSentinel(u8, graph.getModule(main_path).?.source, 0);
    defer testing.allocator.free(source);

    var linter: Linter = .initWithSemantics(
        testing.allocator,
        source,
        main_path,
        &resolver,
        main_path,
        null,
    );
    defer linter.deinit();
    linter.lint();
    try testing.expectEqual(0, linter.diagnosticCount(.Z006));
}

test "Z006: allow @Frame type alias" {
    var linter: Linter = .init(testing.allocator,
        \\fn runner() void {}
        \\const Runner = @Frame(runner);
    , "test.zig", null);
    defer linter.deinit();
    linter.lint();
    try testing.expectEqual(0, linter.diagnosticCount(.Z006));
}

test "Z006: allow @Struct type alias" {
    var linter: Linter = .init(testing.allocator,
        \\const Fields = @Struct(.auto, null, &.{}, &.{}, &.{});
    , "test.zig", null);
    defer linter.deinit();
    linter.lint();
    try testing.expectEqual(0, linter.diagnosticCount(.Z006));
}

test "Z006: allow @Fn type alias" {
    var linter: Linter = .init(testing.allocator,
        \\fn cb(x: u32) void { _ = x; }
        \\const Callback = @Fn(.auto, .{}, cb, .{});
    , "test.zig", null);
    defer linter.deinit();
    linter.lint();
    try testing.expectEqual(0, linter.diagnosticCount(.Z006));
}

test "Z012: pub fn returning @Struct alias is ok" {
    var linter: Linter = .init(testing.allocator,
        \\pub const Fields = @Struct(.auto, null, &.{}, &.{}, &.{});
        \\pub fn get() Fields {}
    , "test.zig", null);
    defer linter.deinit();
    linter.lint();
    try testing.expectEqual(0, linter.diagnosticCount(.Z012));
}

test "Z012: pub fn returning @Vector alias is ok" {
    var linter: Linter = .init(testing.allocator,
        \\pub const Chunk = @Vector(4, u8);
        \\pub fn get() Chunk {}
    , "test.zig", null);
    defer linter.deinit();
    linter.lint();
    try testing.expectEqual(0, linter.diagnosticCount(.Z012));
}

test "Z012: pub fn returning Self = @This() is ok" {
    var linter: Linter = .init(testing.allocator,
        \\pub const Self = @This();
        \\pub fn get() Self {}
    , "test.zig", null);
    defer linter.deinit();
    linter.lint();
    try testing.expectEqual(0, linter.diagnosticCount(.Z012));
}

test "Z012: pub fn returning @TypeOf alias is ok" {
    var linter: Linter = .init(testing.allocator,
        \\fn probe() u32 { return 1; }
        \\pub const Ret = @TypeOf(probe());
        \\pub fn get() Ret {}
    , "test.zig", null);
    defer linter.deinit();
    linter.lint();
    try testing.expectEqual(0, linter.diagnosticCount(.Z012));
}

test "Z006: detect PascalCase variable (not type)" {
    var linter: Linter = .init(
        testing.allocator,
        "fn foo() void { const MyVar = 1; _ = MyVar; }",
        "test.zig",
        null,
    );
    defer linter.deinit();
    linter.lint();
    try testing.expectEqual(1, linter.diagnosticCount(.Z006));
}

test "Z006: allow snake_case variable" {
    var linter: Linter = .init(
        testing.allocator,
        "fn foo() void { const my_var = 1; _ = my_var; }",
        "test.zig",
        null,
    );
    defer linter.deinit();
    linter.lint();
    try testing.expectEqual(0, linter.diagnosticCount(.Z006));
}

test "Z006: allow single lowercase letter" {
    var linter: Linter = .init(
        testing.allocator,
        "fn foo() void { const x = 1; _ = x; }",
        "test.zig",
        null,
    );
    defer linter.deinit();
    linter.lint();
    try testing.expectEqual(0, linter.diagnosticCount(.Z006));
}

test "Z006: allow underscore prefix" {
    var linter: Linter = .init(
        testing.allocator,
        "fn foo() void { const _unused: u32 = undefined; _ = _unused; }",
        "test.zig",
        null,
    );
    defer linter.deinit();
    linter.lint();
    for (linter.diagnostics.items) |d| {
        try testing.expect(d.rule != rules.Rule.Z006);
    }
}

test "Z006: allow type alias with @This()" {
    var linter: Linter = .init(testing.allocator, "const MyType = @This();", "MyType.zig", null);
    defer linter.deinit();
    linter.lint();
    try testing.expectEqual(0, linter.diagnosticCount(.Z006));
}

test "Z006: allow type alias with @import()" {
    var linter: Linter = .init(
        testing.allocator,
        "const Foo = @import(\"foo.zig\");",
        "test.zig",
        null,
    );
    defer linter.deinit();
    linter.lint();
    for (linter.diagnostics.items) |d| {
        try testing.expect(d.rule != rules.Rule.Z006);
    }
}

test "Z006: allow type alias with @Type()" {
    var linter: Linter = .init(
        testing.allocator,
        "const MyType = @Type(.{ .int = .{ .signedness = .unsigned, .bits = 8 } });",
        "test.zig",
        null,
    );
    defer linter.deinit();
    linter.lint();
    try testing.expectEqual(0, linter.diagnosticCount(.Z006));
}

test "Z006: allow type alias with @TypeOf()" {
    var linter: Linter = .init(
        testing.allocator,
        "fn foo(value: anytype) void { const T = @TypeOf(value); _ = T; }",
        "test.zig",
        null,
    );
    defer linter.deinit();
    linter.lint();
    try testing.expectEqual(0, linter.diagnosticCount(.Z006));
}

test "Z006: allow type alias with @Int" {
    // 0.16 replaced @Type with fine-grained constructors; @Int is the one
    // real code hits most (e.g. a vector mask sized by a comptime constant).
    var linter: Linter = .init(testing.allocator,
        \\const vector_chunk_len = 32;
        \\const VectorMask = @Int(.unsigned, vector_chunk_len);
    , "test.zig", null);
    defer linter.deinit();
    linter.lint();
    try testing.expectEqual(0, linter.diagnosticCount(.Z006));
}

test "Z006: allow type alias with @Pointer, @Enum, @Union, @Fn" {
    // These take 3+ args, so they exercise the .builtin_call path, not just
    // .builtin_call_two.
    var linter: Linter = .init(testing.allocator,
        \\const attrs = .{};
        \\const SliceT = @Pointer(.slice, attrs, u8, null);
        \\const LevelT = @Enum(u8, .exhaustive, &.{ "info" }, &.{ 0 });
        \\const OptT = @Union(.auto, null, &.{ "a" }, &.{ u8 }, &@splat(.{}));
        \\const FnT = @Fn(.unspecified, .auto, &.{ u8 }, void);
    , "test.zig", null);
    defer linter.deinit();
    linter.lint();
    for (linter.diagnostics.items) |d| {
        try testing.expect(d.rule != rules.Rule.Z006);
    }
}

test "Z006: allow type alias with @Struct, @Tuple, @FieldType, @EnumLiteral" {
    var linter: Linter = .init(testing.allocator,
        \\const RecT = @Struct(.auto, null, &.{ "a" }, &.{ u8 }, &@splat(.{}));
        \\const PairT = @Tuple(&.{ u8, u16 });
        \\const base = struct { x: u32 };
        \\const XT = @FieldType(base, "x");
        \\const ScopeT = @EnumLiteral();
    , "test.zig", null);
    defer linter.deinit();
    linter.lint();
    for (linter.diagnostics.items) |d| {
        try testing.expect(d.rule != rules.Rule.Z006);
    }
}

test "Z006: flag PascalCase @typeInfo result" {
    // @typeInfo returns a std.builtin.Type value, not a type: a PascalCase
    // binding here is a misnamed variable, not a type alias.
    var linter: Linter = .init(testing.allocator, "const Info = @typeInfo(u8);", "test.zig", null);
    defer linter.deinit();
    linter.lint();
    try testing.expectEqual(1, linter.diagnosticCount(.Z006));
}

test "Z006: allow type alias with struct" {
    var linter: Linter = .init(
        testing.allocator,
        "const MyStruct = struct { x: u32 };",
        "test.zig",
        null,
    );
    defer linter.deinit();
    linter.lint();
    try testing.expectEqual(0, linter.diagnosticCount(.Z006));
}

test "Z006: allow type alias with enum" {
    var linter: Linter = .init(
        testing.allocator,
        "const MyEnum = enum { a, b, c };",
        "test.zig",
        null,
    );
    defer linter.deinit();
    linter.lint();
    try testing.expectEqual(0, linter.diagnosticCount(.Z006));
}

test "Z006: allow type alias with union" {
    var linter: Linter = .init(
        testing.allocator,
        "const MyUnion = union { x: u32, y: f32 };",
        "test.zig",
        null,
    );
    defer linter.deinit();
    linter.lint();
    try testing.expectEqual(0, linter.diagnosticCount(.Z006));
}

test "Z006: allow error set type" {
    var linter: Linter = .init(
        testing.allocator,
        "const Oom = error{OutOfMemory};",
        "test.zig",
        null,
    );
    defer linter.deinit();
    linter.lint();
    try testing.expectEqual(0, linter.diagnosticCount(.Z006));
}

test "Z006: allow type function call" {
    var linter: Linter = .init(
        testing.allocator,
        "fn GenericType(comptime T: type) type { return struct {}; } " ++
            "const MyType = GenericType(u32);",
        "test.zig",
        null,
    );
    defer linter.deinit();
    linter.lint();
    for (linter.diagnostics.items) |d| {
        try testing.expect(d.rule != rules.Rule.Z006);
    }
}

test "Z006: allow type alias with field access ending in PascalCase" {
    var linter: Linter = .init(
        testing.allocator,
        "const std = @import(\"std\"); const Ast = std.zig.Ast;",
        "test.zig",
        null,
    );
    defer linter.deinit();
    linter.lint();
    try testing.expectEqual(0, linter.diagnosticCount(.Z006));
}

test "Z006: detect field access ending in snake_case" {
    var linter: Linter = .init(
        testing.allocator,
        "const std = @import(\"std\"); const Thing = std.some_value;",
        "test.zig",
        null,
    );
    defer linter.deinit();
    linter.lint();
    try testing.expectEqual(1, linter.diagnosticCount(.Z006));
}

test "Z006: allow PascalCase identifier assignment" {
    var linter: Linter = .init(testing.allocator, "const MyType = SomeType;", "test.zig", null);
    defer linter.deinit();
    linter.lint();
    try testing.expectEqual(0, linter.diagnosticCount(.Z006));
}

test "Z006: allow type alias with primitive type" {
    var linter: Linter = .init(
        testing.allocator,
        "const Days = i32; const Nanoseconds = i128; const Float = f64;",
        "test.zig",
        null,
    );
    defer linter.deinit();
    linter.lint();
    try testing.expectEqual(0, linter.diagnosticCount(.Z006));
}

test "Z006: allow PascalCase labeled block type alias" {
    var linter: Linter = .init(testing.allocator,
        \\const Config = blk: {
        \\    break :blk @Type(.{ .@"struct" = .{
        \\        .layout = .auto,
        \\        .fields = &.{},
        \\        .decls = &.{},
        \\        .is_tuple = false,
        \\    } });
        \\};
    , "test.zig", null);
    defer linter.deinit();
    linter.lint();
    try testing.expectEqual(0, linter.diagnosticCount(.Z006));
}

test "Z006: detect camelCase labeled block (not type)" {
    var linter: Linter = .init(testing.allocator,
        \\const myValue = blk: {
        \\    break :blk 42;
        \\};
    , "test.zig", null);
    defer linter.deinit();
    linter.lint();
    try testing.expectEqual(1, linter.diagnosticCount(.Z006));
}

test "Z006: detect snake_case identifier assignment" {
    var linter: Linter = .init(testing.allocator, "const MyThing = some_value;", "test.zig", null);
    defer linter.deinit();
    linter.lint();
    try testing.expectEqual(1, linter.diagnosticCount(.Z006));
}

test "Z006: allow type alias with array type" {
    var linter: Linter = .init(testing.allocator, "const Buffer = [8192]u8;", "test.zig", null);
    defer linter.deinit();
    linter.lint();
    try testing.expectEqual(0, linter.diagnosticCount(.Z006));
}

test "Z006: allow type alias with sentinel array type" {
    var linter: Linter = .init(
        testing.allocator,
        "const CString = [*:0]const u8;",
        "test.zig",
        null,
    );
    defer linter.deinit();
    linter.lint();
    try testing.expectEqual(0, linter.diagnosticCount(.Z006));
}

test "Z006: allow type alias with pointer type" {
    var linter: Linter = .init(testing.allocator, "const BytePtr = *const u8;", "test.zig", null);
    defer linter.deinit();
    linter.lint();
    try testing.expectEqual(0, linter.diagnosticCount(.Z006));
}

test "Z006: allow type alias with optional type" {
    var linter: Linter = .init(testing.allocator, "const MaybeInt = ?i32;", "test.zig", null);
    defer linter.deinit();
    linter.lint();
    try testing.expectEqual(0, linter.diagnosticCount(.Z006));
}

test "Z006: allow type alias with error union type" {
    var linter: Linter = .init(testing.allocator, "const Result = anyerror!i32;", "test.zig", null);
    defer linter.deinit();
    linter.lint();
    try testing.expectEqual(0, linter.diagnosticCount(.Z006));
}

test "Z006: allow type alias with function pointer type" {
    var linter: Linter = .init(
        testing.allocator,
        "const Handler = *const fn (*u8) anyerror!void;",
        "test.zig",
        null,
    );
    defer linter.deinit();
    linter.lint();
    try testing.expectEqual(0, linter.diagnosticCount(.Z006));
}

test "Z006: allow type alias with bare function type" {
    var linter: Linter = .init(
        testing.allocator,
        "const Callback = fn (i32) void;",
        "test.zig",
        null,
    );
    defer linter.deinit();
    linter.lint();
    try testing.expectEqual(0, linter.diagnosticCount(.Z006));
}

test "Z006: allow PascalCase comptime if type alias" {
    var linter: Linter = .init(
        testing.allocator,
        "const ThreadPool = if (true) u32 else void;",
        "test.zig",
        null,
    );
    defer linter.deinit();
    linter.lint();
    try testing.expectEqual(0, linter.diagnosticCount(.Z006));
}

test "Z006: detect camelCase comptime if (not type)" {
    var linter: Linter = .init(
        testing.allocator,
        "const threadPool = if (true) u32 else void;",
        "test.zig",
        null,
    );
    defer linter.deinit();
    linter.lint();
    try testing.expectEqual(1, linter.diagnosticCount(.Z006));
}

test "Z006: allow PascalCase switch type alias" {
    var linter: Linter = .init(
        testing.allocator,
        "const MyType = switch (x) { .a => u32, .b => i32 };",
        "test.zig",
        null,
    );
    defer linter.deinit();
    linter.lint();
    try testing.expectEqual(0, linter.diagnosticCount(.Z006));
}

test "Z006: detect camelCase switch (not type)" {
    var linter: Linter = .init(
        testing.allocator,
        "const myValue = switch (x) { .a => 1, .b => 2 };",
        "test.zig",
        null,
    );
    defer linter.deinit();
    linter.lint();
    try testing.expectEqual(1, linter.diagnosticCount(.Z006));
}

test "Z006: allow camelCase function alias" {
    var linter: Linter = .init(
        testing.allocator,
        "fn fooBar() void {} const myAlias = fooBar;",
        "test.zig",
        null,
    );
    defer linter.deinit();
    linter.lint();
    try testing.expectEqual(0, linter.diagnosticCount(.Z006));
}

test "Z006: allow camelCase function alias with field access" {
    var linter: Linter = .init(
        testing.allocator,
        "const std = @import(\"std\"); const myAlias = std.someFunc;",
        "test.zig",
        null,
    );
    defer linter.deinit();
    linter.lint();
    try testing.expectEqual(0, linter.diagnosticCount(.Z006));
}

test "inline ignore: single rule" {
    var linter: Linter = .init(
        testing.allocator,
        "fn foo() void { const myVar = 1; _ = myVar; } // ziglint-ignore: Z006",
        "test.zig",
        null,
    );
    defer linter.deinit();
    linter.lint();
    try testing.expectEqual(0, linter.diagnosticCount(.Z006));
}

test "inline ignore: multiple rules" {
    var linter: Linter = .init(
        testing.allocator,
        "fn MyFunc() void { const myVar = 1; _ = myVar; } // ziglint-ignore: Z001 Z006",
        "test.zig",
        null,
    );
    defer linter.deinit();
    linter.lint();
    try testing.expectEqual(0, linter.diagnosticCount(.Z001));
    try testing.expectEqual(0, linter.diagnosticCount(.Z006));
}

test "inline ignore: only ignores specified rule" {
    var linter: Linter = .init(
        testing.allocator,
        "fn MyFunc() void {} // ziglint-ignore: Z006",
        "test.zig",
        null,
    );
    defer linter.deinit();
    linter.lint();
    try testing.expectEqual(1, linter.diagnosticCount(.Z001));
    try testing.expectEqual(0, linter.diagnosticCount(.Z006));
}

test "inline ignore: multiline - only affects that line" {
    var linter: Linter = .init(testing.allocator,
        \\fn MyFunc() void {} // ziglint-ignore: Z001
        \\fn AnotherBad() void {}
    , "test.zig", null);
    defer linter.deinit();
    linter.lint();
    try testing.expectEqual(1, linter.diagnosticCount(.Z001));
}

test "inline ignore: preceding line comment" {
    var linter: Linter = .init(testing.allocator,
        \\// ziglint-ignore: Z001
        \\fn MyFunc() void {}
    , "test.zig", null);
    defer linter.deinit();
    linter.lint();
    try testing.expectEqual(0, linter.diagnosticCount(.Z001));
}

test "inline ignore: preceding line only affects next line" {
    var linter: Linter = .init(testing.allocator,
        \\// ziglint-ignore: Z001
        \\fn MyFunc() void {}
        \\fn AnotherBad() void {}
    , "test.zig", null);
    defer linter.deinit();
    linter.lint();
    try testing.expectEqual(1, linter.diagnosticCount(.Z001));
}

test "inline ignore: multiple preceding comment lines" {
    var linter: Linter = .init(testing.allocator,
        \\// ziglint-ignore: Z001
        \\// ziglint-ignore: Z006
        \\fn MyFunc() void { const myVar = 1; _ = myVar; }
    , "test.zig", null);
    defer linter.deinit();
    linter.lint();
    try testing.expectEqual(0, linter.diagnosticCount(.Z001));
    try testing.expectEqual(0, linter.diagnosticCount(.Z006));
}

test "inline ignore: multiple preceding with other comments" {
    var linter: Linter = .init(testing.allocator,
        \\// ziglint-ignore: Z001
        \\// This function does something important
        \\// ziglint-ignore: Z006
        \\fn MyFunc() void { const myVar = 1; _ = myVar; }
    , "test.zig", null);
    defer linter.deinit();
    linter.lint();
    try testing.expectEqual(0, linter.diagnosticCount(.Z001));
    try testing.expectEqual(0, linter.diagnosticCount(.Z006));
}

test "inline ignore: block suppresses everything inside" {
    var linter: Linter = .init(testing.allocator,
        \\// ziglint-ignore-start: Z001
        \\fn BadOne() void {}
        \\fn BadTwo() void {}
        \\// ziglint-ignore-end: Z001
    , "test.zig", null);
    defer linter.deinit();
    linter.lint();
    try testing.expectEqual(0, linter.diagnosticCount(.Z001));
}

test "inline ignore: block does not extend past the end marker" {
    var linter: Linter = .init(testing.allocator,
        \\// ziglint-ignore-start: Z001
        \\fn BadOne() void {}
        \\// ziglint-ignore-end: Z001
        \\fn BadTwo() void {}
    , "test.zig", null);
    defer linter.deinit();
    linter.lint();
    try testing.expectEqual(1, linter.diagnosticCount(.Z001));
}

test "inline ignore: unterminated block runs to the end of the file" {
    var linter: Linter = .init(testing.allocator,
        \\fn fine() void {}
        \\// ziglint-ignore-start: Z001
        \\fn BadOne() void {}
        \\fn BadTwo() void {}
    , "test.zig", null);
    defer linter.deinit();
    linter.lint();
    try testing.expectEqual(0, linter.diagnosticCount(.Z001));
}

test "inline ignore: nested block closes only at the outer end" {
    var linter: Linter = .init(testing.allocator,
        \\// ziglint-ignore-start: Z001
        \\fn BadOne() void {}
        \\// ziglint-ignore-start: Z001
        \\fn BadTwo() void {}
        \\// ziglint-ignore-end: Z001
        \\fn BadThree() void {}
        \\// ziglint-ignore-end: Z001
        \\fn BadFour() void {}
    , "test.zig", null);
    defer linter.deinit();
    linter.lint();
    try testing.expectEqual(1, linter.diagnosticCount(.Z001));
}

test "inline ignore: block accepts a rule list and all" {
    var linter: Linter = .init(testing.allocator,
        \\// ziglint-ignore-start: Z001, Z006
        \\fn BadOne() void {}
        \\fn bad_two() void { const myVar = 1; _ = myVar; }
        \\// ziglint-ignore-end: Z001, Z006
        \\// ziglint-ignore-start: all
        \\fn BadThree() void {}
        \\// ziglint-ignore-end: all
    , "test.zig", null);
    defer linter.deinit();
    linter.lint();
    try testing.expectEqual(0, linter.diagnosticCount(.Z001));
    try testing.expectEqual(0, linter.diagnosticCount(.Z006));
}

test "inline ignore: block ignores Z024" {
    const long_line = "const x = \"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa" ++
        "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa" ++
        "aaaaaaaaaaaaaaaaaaaaaaaaaaaa" ++
        "\";";
    const source = try testing.allocator.printSentinel(
        "// ziglint-ignore-start: Z024\n{s}\n// ziglint-ignore-end: Z024\n",
        .{long_line},
        0,
    );
    defer testing.allocator.free(source);

    var linter: Linter = .init(testing.allocator, source, "test.zig", null);
    defer linter.deinit();
    linter.lint();
    try testing.expectEqual(0, linter.diagnosticCount(.Z024));
}

test "inline ignore: a directive inside a string is not a directive" {
    var linter: Linter = .init(testing.allocator,
        \\fn f() void {
        \\    const s = "// ziglint-ignore: Z001";
        \\    _ = s;
        \\}
        \\fn BadName() void {}
    , "test.zig", null);
    defer linter.deinit();
    linter.lint();
    try testing.expectEqual(1, linter.diagnosticCount(.Z001));
}

test "inline ignore: a directive inside a multiline string is not a directive" {
    var linter: Linter = .init(testing.allocator,
        \\fn f() void {
        \\    const s =
        \\        \\// ziglint-ignore: Z001
        \\    ;
        \\    _ = s;
        \\}
        \\fn BadName() void {}
    , "test.zig", null);
    defer linter.deinit();
    linter.lint();
    try testing.expectEqual(1, linter.diagnosticCount(.Z001));
}

test "inline ignore: bare markers ignore every rule" {
    var linter: Linter = .init(testing.allocator,
        \\// ziglint-ignore-start
        \\fn BadOne() void { const myVar = 1; _ = myVar; }
        \\// ziglint-ignore-end
        \\fn BadTwo() void {}
    , "test.zig", null);
    defer linter.deinit();
    linter.lint();
    try testing.expectEqual(1, linter.diagnosticCount(.Z001));
    try testing.expectEqual(0, linter.diagnosticCount(.Z006));
}

test "inline ignore: an unknown rule silences nothing" {
    var linter: Linter = .init(testing.allocator,
        \\// ziglint-ignore-start: Z999
        \\fn BadOne() void {}
        \\// ziglint-ignore-end: Z999
    , "test.zig", null);
    defer linter.deinit();
    linter.lint();
    try testing.expectEqual(1, linter.diagnosticCount(.Z001));
}

test "inline ignore: a bare single-line marker silences nothing" {
    var linter: Linter = .init(testing.allocator,
        \\fn BadOne() void {} // ziglint-ignore:
    , "test.zig", null);
    defer linter.deinit();
    linter.lint();
    try testing.expectEqual(1, linter.diagnosticCount(.Z001));
}

test "Z007: duplicate import" {
    var linter: Linter = .init(testing.allocator,
        \\const std = @import("std");
        \\const std2 = @import("std");
        \\const x = std;
        \\const y = std2;
    , "test.zig", null);
    defer linter.deinit();
    linter.lint();
    var z007_count: usize = 0;
    for (linter.diagnostics.items) |d| {
        if (d.rule == rules.Rule.Z007) z007_count += 1;
    }
    try testing.expectEqual(1, z007_count);
}

test "Z007: different imports allowed" {
    var linter: Linter = .init(testing.allocator,
        \\const std = @import("std");
        \\const foo = @import("foo.zig");
        \\const x = std;
        \\const y = foo;
    , "test.zig", null);
    defer linter.deinit();
    linter.lint();
    for (linter.diagnostics.items) |d| {
        try testing.expect(d.rule != rules.Rule.Z007);
    }
}

test "Z007: multiple duplicates" {
    var linter: Linter = .init(testing.allocator,
        \\const std = @import("std");
        \\const std2 = @import("std");
        \\const std3 = @import("std");
        \\const x = std;
        \\const y = std2;
        \\const z = std3;
    , "test.zig", null);
    defer linter.deinit();
    linter.lint();
    var z007_count: usize = 0;
    for (linter.diagnostics.items) |d| {
        if (d.rule == rules.Rule.Z007) z007_count += 1;
    }
    try testing.expectEqual(2, z007_count);
}

test "Z009: file with top-level fields needs PascalCase name" {
    var linter: Linter = .init(testing.allocator, "foo: u32 = 0,", "my_module.zig", null);
    defer linter.deinit();
    linter.lint();
    try testing.expectEqual(1, linter.diagnostics.items.len);
    try testing.expectEqual(rules.Rule.Z009, linter.diagnostics.items[0].rule);
}

test "Z009: file with top-level fields and PascalCase name is ok" {
    var linter: Linter = .init(testing.allocator, "foo: u32 = 0,", "MyModule.zig", null);
    defer linter.deinit();
    linter.lint();
    try testing.expectEqual(0, linter.diagnostics.items.len);
}

test "Z009: file without top-level fields can be lowercase" {
    var linter: Linter = .init(testing.allocator, "const x: u32 = 0;", "main.zig", null);
    defer linter.deinit();
    linter.lint();
    try testing.expectEqual(0, linter.diagnosticCount(.Z009));
    try testing.expectEqual(0, linter.diagnosticCount(.Z040));
}

test "Z009: aligned top-level field counts as a file struct" {
    var linter: Linter = .init(testing.allocator, "foo: u32 align(4) = 0,", "my_module.zig", null);
    defer linter.deinit();
    linter.lint();
    try testing.expectEqual(1, linter.diagnosticCount(.Z009));
}

test "Z040: PascalCase file without top-level fields needs lowercase" {
    var linter: Linter = .init(testing.allocator, "const x: u32 = 0;", "MyModule.zig", null);
    defer linter.deinit();
    linter.lint();
    try testing.expectEqual(1, linter.diagnosticCount(.Z040));
    try testing.expectEqual(0, linter.diagnosticCount(.Z009));
}

test "Z040: PascalCase file with top-level fields is ok" {
    var linter: Linter = .init(testing.allocator, "foo: u32 = 0,", "MyModule.zig", null);
    defer linter.deinit();
    linter.lint();
    try testing.expectEqual(0, linter.diagnosticCount(.Z040));
}

// The fixtures exercise the text scanner, so ignore their outer source only.
// ziglint-ignore-start: Z041
test "Z041: report every capitalized optimize mode literal" {
    try testing.expectEqual(4, try lintWithSemantics(.Z041,
        \\const std = @import("std");
        \\pub const a: std.lang.Optimize = .Debug;
        \\pub const b: std.lang.Optimize = .ReleaseSafe;
        \\pub const c: std.lang.Optimize = .ReleaseFast;
        \\pub const d: std.lang.Optimize = .ReleaseSmall;
    ));
}

test "Z041: report qualified deprecated optimize constants" {
    try testing.expectEqual(2, try lintWithSemantics(.Z041,
        \\const std = @import("std");
        \\pub const a = std.lang.Optimize.Debug;
        \\pub const b = std.builtin.OptimizeMode.ReleaseFast;
    ));
}

test "Z041: allow capitalized members of another enum" {
    try testing.expectEqual(0, try lintWithSemantics(.Z041,
        \\const Mode = enum { Debug, ReleaseFast };
        \\const Options = struct { optimize: Mode };
        \\fn createModule(options: Options) void { _ = options; }
        \\fn build() void { createModule(.{ .optimize = .Debug }); }
        \\pub const mode: Mode = .ReleaseFast;
    ));
}

test "Z041: report old names in comments and strings" {
    var linter: Linter = .init(testing.allocator,
        \\// zig build -Doptimize=Debug
        \\// ReleaseSafe and ReleaseFast and ReleaseSmall
        \\pub const description = "ReleaseFast";
        \\pub const command = "zig build -Doptimize=ReleaseSmall";
    , "test.zig", null);
    defer linter.deinit();
    linter.lint();
    try testing.expectEqual(6, linter.diagnosticCount(.Z041));
}

test "Z041: ignore unrelated names in prose and strings" {
    var linter: Linter = .init(testing.allocator,
        \\// Mode.Debug and Mode.ReleaseFast are names here.
        \\pub const debug_name = "Debug";
        \\pub const member_name = ".ReleaseFast";
    , "test.zig", null);
    defer linter.deinit();
    linter.lint();
    try testing.expectEqual(0, linter.diagnosticCount(.Z041));
}

test "Z041: honor an inline ignore in a comment" {
    var linter: Linter = .init(testing.allocator,
        \\// ziglint-ignore: Z041
        \\// zig build -Doptimize=ReleaseFast
        \\pub const answer = 42;
    , "test.zig", null);
    defer linter.deinit();
    linter.lint();
    try testing.expectEqual(0, linter.diagnosticCount(.Z041));
}

test "Z041: scan zon comments" {
    var linter: Linter = .init(
        testing.allocator,
        "// zig build -Doptimize=ReleaseSmall\n.{}\n",
        "build.zig.zon",
        null,
    );
    defer linter.deinit();
    linter.lint();
    try testing.expectEqual(1, linter.diagnosticCount(.Z041));
}

fn writeOptimizeStdlib(tmp_dir: *testing.TmpDir, modern: bool) ![:0]u8 {
    try tmp_dir.dir.createDirPath(testing.io, "lib/std/Build");
    try tmp_dir.dir.writeFile(testing.io, .{
        .sub_path = "lib/std/std.zig",
        .data =
        \\pub const lang = @import("lang.zig");
        \\pub const builtin = lang;
        \\pub const Build = @import("Build.zig");
        ,
    });
    const lang_source = if (modern)
        \\pub const Optimize = enum { debug, safe, fast, small };
        \\pub const OptimizeMode = Optimize;
        \\pub const mode: Optimize = .debug;
    else
        \\pub const OptimizeMode = enum { Debug, ReleaseSafe, ReleaseFast, ReleaseSmall };
        \\pub const Optimize = OptimizeMode;
        \\pub const mode: Optimize = .Debug;
    ;
    try tmp_dir.dir.writeFile(testing.io, .{
        .sub_path = "lib/std/lang.zig",
        .data = lang_source,
    });
    try tmp_dir.dir.writeFile(testing.io, .{
        .sub_path = "lib/std/Build.zig",
        .data =
        \\const std = @import("std.zig");
        \\pub const Module = @import("Build/Module.zig");
        \\pub const StandardOptimizeOptionOptions = struct {
        \\    preferred_optimize_mode: ?std.builtin.Optimize = null,
        \\};
        \\pub fn createModule(self: *@This(), options: Module.CreateOptions) void {
        \\    _ = .{ self, options };
        \\}
        \\pub fn standardOptimizeOption(
        \\    self: *@This(),
        \\    options: StandardOptimizeOptionOptions,
        \\) void {
        \\    _ = .{ self, options };
        \\}
        \\pub fn option(
        \\    self: *@This(),
        \\    comptime T: type,
        \\    name: []const u8,
        \\    description: []const u8,
        \\) ?T {
        \\    _ = .{ self, name, description };
        \\    return null;
        \\}
        \\pub fn dependency(self: *@This(), name: []const u8, options: anytype) void {
        \\    _ = .{ self, name, options };
        \\}
        ,
    });
    try tmp_dir.dir.writeFile(testing.io, .{
        .sub_path = "lib/std/Build/Module.zig",
        .data =
        \\const std = @import("std");
        \\pub const CreateOptions = struct { optimize: ?std.builtin.Optimize = null };
        ,
    });
    return tmp_dir.dir.realPathFileAlloc(testing.io, "lib", testing.allocator);
}

fn lintWithOptimizeStdlib(source: [:0]const u8, modern: bool) !usize {
    return lintWithOptimizeStdlibFile(source, modern, "test.zig");
}

fn lintWithOptimizeStdlibFile(
    source: [:0]const u8,
    modern: bool,
    filename: []const u8,
) !usize {
    var tmp_dir = testing.tmpDir(.{});
    defer tmp_dir.cleanup();
    const lib_path = try writeOptimizeStdlib(&tmp_dir, modern);
    defer testing.allocator.free(lib_path);

    try tmp_dir.dir.writeFile(testing.io, .{ .sub_path = filename, .data = source });
    const path = try tmp_dir.dir.realPathFileAlloc(testing.io, filename, testing.allocator);
    defer testing.allocator.free(path);
    var graph: ModuleGraph = try .init(testing.allocator, testing.io, path, lib_path);
    defer graph.deinit();
    var resolver: TypeResolver = .init(testing.allocator, &graph);
    defer resolver.deinit();
    var linter: Linter = .initWithSemantics(testing.allocator, source, path, &resolver, path, null);
    defer linter.deinit();
    linter.lint();
    return linter.diagnosticCount(.Z041);
}

test "Z041: resolve optimize fields in build options" {
    var tmp_dir = testing.tmpDir(.{});
    defer tmp_dir.cleanup();
    const lib_path = try writeOptimizeStdlib(&tmp_dir, true);
    defer testing.allocator.free(lib_path);

    const source =
        \\const std = @import("std");
        \\pub fn build(b: *std.Build) void {
        \\    _ = b.createModule(.{ .optimize = .ReleaseFast });
        \\    _ = b.createModule(.{ .optimize = .Debug });
        \\}
    ;
    try tmp_dir.dir.writeFile(testing.io, .{ .sub_path = "build.zig", .data = source });
    const path = try tmp_dir.dir.realPathFileAlloc(testing.io, "build.zig", testing.allocator);
    defer testing.allocator.free(path);

    var graph: ModuleGraph = try .init(testing.allocator, testing.io, path, lib_path);
    defer graph.deinit();
    var resolver: TypeResolver = .init(testing.allocator, &graph);
    defer resolver.deinit();
    var linter: Linter = .initWithSemantics(testing.allocator, source, path, &resolver, path, null);
    defer linter.deinit();
    linter.lint();

    try testing.expectEqual(2, linter.diagnosticCount(.Z041));
}

test "Z041: installed std supplies the optimize field type" {
    try testing.expectEqual(1, try lintWithInstalledStd(.Z041,
        \\const std = @import("std");
        \\pub fn build(b: *std.Build) void {
        \\    _ = b.createModule(.{ .optimize = .ReleaseFast });
        \\}
    ));
}

test "Z041: distinguish static calls from value receivers" {
    try testing.expectEqual(1, try lintWithSemantics(.Z041,
        \\const std = @import("std");
        \\const Color = enum { ReleaseFast };
        \\const Opt = std.lang.Optimize;
        \\const T = struct {
        \\    fn one(c: Color) void { _ = c; }
        \\    fn two(c: Color, o: Opt) void { _ = .{ c, o }; }
        \\    fn owt(o: Opt, c: Color) void { _ = .{ o, c }; }
        \\};
        \\fn f() void {
        \\    T.one(.ReleaseFast);
        \\    T.two(.ReleaseFast, .debug);
        \\    T.owt(.ReleaseFast, .debug);
        \\}
    ));
}

test "Z041: resolve orelse values" {
    try testing.expectEqual(2, try lintWithOptimizeStdlib(
        \\const std = @import("std");
        \\const OM = std.lang.Optimize;
        \\fn opt() ?OM { return null; }
        \\fn takes(mode: OM) void { _ = mode; }
        \\fn f(b: *std.Build) void {
        \\    const mode = b.option(OM, "mode", "") orelse .ReleaseFast;
        \\    takes(opt() orelse .ReleaseSafe);
        \\    _ = mode;
        \\}
    , true));
}

test "Z041: resolve if switch and labeled block values" {
    try testing.expectEqual(7, try lintWithOptimizeStdlib(
        \\const std = @import("std");
        \\const OM = std.lang.Optimize;
        \\fn f(builder: *std.Build, t: bool) void {
        \\    const a: OM = if (t) .Debug else .ReleaseSafe;
        \\    const b: OM = switch (t) { true => .ReleaseFast, false => .ReleaseSmall };
        \\    const c: OM = blk: { break :blk .Debug; };
        \\    _ = .{ a, b, c };
        \\    _ = builder.createModule(.{ .optimize = if (t) .Debug else .ReleaseSafe });
        \\}
    , true));
}

test "Z041: resolve switch case labels from builtin mode" {
    try testing.expectEqual(2, try lintWithOptimizeStdlib(
        \\const builtin = @import("builtin");
        \\fn f() void {
        \\    switch (builtin.mode) {
        \\        .Debug, .ReleaseSafe => {},
        \\        else => {},
        \\    }
        \\}
    , true));
}

test "Z041: resolve casts arrays and field defaults" {
    try testing.expectEqual(4, try lintWithOptimizeStdlib(
        \\const std = @import("std");
        \\const OM = std.lang.Optimize;
        \\pub const modes = [_]OM{ .Debug, .ReleaseFast };
        \\pub const cast = @as(OM, .ReleaseSmall);
        \\pub const Options = struct { mode: OM = .ReleaseSafe };
    , true));
}

test "Z041: resolve standard optimize options but not anytype" {
    try testing.expectEqual(1, try lintWithOptimizeStdlib(
        \\const std = @import("std");
        \\fn build(b: *std.Build) void {
        \\    _ = b.standardOptimizeOption(.{ .preferred_optimize_mode = .ReleaseSmall });
        \\    _ = b.dependency("foo", .{ .optimize = .ReleaseFast });
        \\}
    , true));
}

test "Z041: do not recommend lowercase names with a 0.16 std" {
    try testing.expectEqual(0, try lintWithOptimizeStdlib(
        \\// zig build -Doptimize=ReleaseFast
        \\const std = @import("std");
        \\const builtin = @import("builtin");
        \\pub const a: std.lang.OptimizeMode = .ReleaseFast;
        \\pub const b = std.lang.OptimizeMode.ReleaseSafe;
        \\pub const text = "ReleaseSmall";
        \\fn f() void {
        \\    switch (builtin.mode) {
        \\        .Debug, .ReleaseSafe => {},
        \\        else => {},
        \\    }
        \\}
    , false));
}

test "Z041: ignore zon with a 0.16 std" {
    try testing.expectEqual(0, try lintWithOptimizeStdlibFile(
        \\// zig build -Doptimize=ReleaseFast
        \\.{ .optimize = .ReleaseFast }
    , false, "build.zig.zon"));
}

test "Z041: scan zon optimize fields" {
    var linter: Linter = .init(testing.allocator,
        \\.{ .optimize = .ReleaseFast, .preferred_optimize_mode = .ReleaseSmall, .other = .Debug }
    , "build.zig.zon", null);
    defer linter.deinit();
    linter.lint();
    try testing.expectEqual(2, linter.diagnosticCount(.Z041));
}

test "Z041: skip imports quoted identifiers and ignored data" {
    var linter: Linter = .init(testing.allocator,
        \\pub const fast = @import("ReleaseFast.zig");
        \\pub const @"ReleaseFast" = 1;
        \\// zig test -OReleaseFast
        \\pub const data = "ReleaseFast"; // ziglint-ignore: Z041
    , "test.zig", null);
    defer linter.deinit();
    linter.lint();
    try testing.expectEqual(1, linter.diagnosticCount(.Z041));
}
// ziglint-ignore-end: Z041

test "Z010: detect explicit struct in return" {
    var linter: Linter = .init(
        testing.allocator,
        "fn foo() Foo { return Foo{}; }",
        "test.zig",
        null,
    );
    defer linter.deinit();
    linter.lint();
    try testing.expectEqual(1, linter.diagnosticCount(.Z010));
}

test "Z010: allow anonymous struct in return" {
    var linter: Linter = .init(testing.allocator, "fn foo() Foo { return .{}; }", "test.zig", null);
    defer linter.deinit();
    linter.lint();
    try testing.expectEqual(0, linter.diagnosticCount(.Z010));
}

test "Z010: detect explicit struct in function arg" {
    var linter: Linter = .init(
        testing.allocator,
        "fn bar(x: Foo) void {} fn foo() void { bar(Foo{}); }",
        "test.zig",
        null,
    );
    defer linter.deinit();
    linter.lint();
    try testing.expectEqual(1, linter.diagnosticCount(.Z010));
}

test "Z010: allow anonymous struct in function arg" {
    var linter: Linter = .init(
        testing.allocator,
        "fn bar(x: Foo) void {} fn foo() void { bar(.{}); }",
        "test.zig",
        null,
    );
    defer linter.deinit();
    linter.lint();
    try testing.expectEqual(0, linter.diagnosticCount(.Z010));
}

test "Z010: allow explicit struct in anytype function arg" {
    var linter: Linter = .init(testing.allocator,
        \\const Foo = struct {};
        \\fn consume(value: anytype) void { _ = value; }
        \\fn useFoo() void { consume(Foo{}); }
    , "test.zig", null);
    defer linter.deinit();
    linter.lint();
    try testing.expectEqual(0, linter.diagnosticCount(.Z010));
}

test "Z010: allow explicit struct in generic function arg" {
    var linter: Linter = .init(testing.allocator,
        \\const Foo = struct {};
        \\fn consume(comptime T: type, value: T) void { _ = value; }
        \\fn useFoo() void { consume(Foo, Foo{}); }
    , "test.zig", null);
    defer linter.deinit();
    linter.lint();
    try testing.expectEqual(0, linter.diagnosticCount(.Z010));
}

test "Z010: detect explicit enum in return" {
    var linter: Linter = .init(
        testing.allocator,
        "fn foo() Mode { return Mode.fast; }",
        "test.zig",
        null,
    );
    defer linter.deinit();
    linter.lint();
    try testing.expectEqual(1, linter.diagnosticCount(.Z010));
}

test "Z010: allow merged error set members in return" {
    const source =
        \\pub const E = error{Oops} || error{};
        \\pub fn main() E!void {
        \\    return E.Oops;
        \\}
    ;
    var tmp_dir = testing.tmpDir(.{});
    defer tmp_dir.cleanup();
    try tmp_dir.dir.writeFile(testing.io, .{ .sub_path = "test.zig", .data = source });
    const path = try tmp_dir.dir.realPathFileAlloc(testing.io, "test.zig", testing.allocator);
    defer testing.allocator.free(path);

    var graph: ModuleGraph = try .init(testing.allocator, testing.io, path, null);
    defer graph.deinit();
    var resolver: TypeResolver = .init(testing.allocator, &graph);
    defer resolver.deinit();

    var linter: Linter = .initWithSemantics(testing.allocator, source, path, &resolver, path, null);
    defer linter.deinit();
    linter.lint();
    try testing.expectEqual(0, linter.diagnosticCount(.Z010));
}

test "Z010: allow anonymous enum in return" {
    var linter: Linter = .init(
        testing.allocator,
        "fn foo() Mode { return .fast; }",
        "test.zig",
        null,
    );
    defer linter.deinit();
    linter.lint();
    try testing.expectEqual(0, linter.diagnosticCount(.Z010));
}

test "Z010: allow field access on non-type (self.field)" {
    var linter: Linter = .init(
        testing.allocator,
        "fn foo(self: *Self) u32 { return self.value; }",
        "test.zig",
        null,
    );
    defer linter.deinit();
    linter.lint();
    for (linter.diagnostics.items) |d| {
        try testing.expect(d.rule != rules.Rule.Z010);
    }
}

test "Z010: only enum values, not struct integer constants" {
    const source =
        \\const Ssa = struct {
        \\    pub const no_tie: u32 = 0;
        \\};
        \\const Mode = enum { fast, slow };
        \\pub fn limit() u32 {
        \\    return Ssa.no_tie;
        \\}
        \\pub fn mode() Mode {
        \\    return Mode.fast;
        \\}
    ;
    var tmp_dir = testing.tmpDir(.{});
    defer tmp_dir.cleanup();
    try tmp_dir.dir.writeFile(testing.io, .{ .sub_path = "test.zig", .data = source });
    const path = try tmp_dir.dir.realPathFileAlloc(testing.io, "test.zig", testing.allocator);
    defer testing.allocator.free(path);

    var graph: ModuleGraph = try .init(testing.allocator, testing.io, path, null);
    defer graph.deinit();
    var resolver: TypeResolver = .init(testing.allocator, &graph);
    defer resolver.deinit();

    var linter: Linter = .initWithSemantics(testing.allocator, source, path, &resolver, path, null);
    defer linter.deinit();
    linter.lint();
    try testing.expectEqual(1, linter.diagnosticCount(.Z010));
}

test "Z010: decl literal in an annotated declaration" {
    try testing.expectEqual(1, try lintWithSemantics(.Z010,
        \\const Rtt = struct {
        \\    x: u32,
        \\    pub const init: Rtt = .{ .x = 0 };
        \\};
        \\pub fn example() void {
        \\    var rtt: Rtt = Rtt.init;
        \\    _ = &rtt;
        \\}
    ));
}

test "Z010: decl literal in a return" {
    try testing.expectEqual(1, try lintWithSemantics(.Z010,
        \\const Rtt = struct {
        \\    x: u32,
        \\    pub const init: Rtt = .{ .x = 0 };
        \\};
        \\pub fn example() Rtt {
        \\    return Rtt.init;
        \\}
    ));
}

test "Z010: allow a struct constant of a different type" {
    try testing.expectEqual(0, try lintWithSemantics(.Z010,
        \\const Ssa = struct {
        \\    pub const no_tie: u32 = 0;
        \\};
        \\pub fn limit() u32 {
        \\    return Ssa.no_tie;
        \\}
    ));
}

test "Z010: decl literal fix removes the receiver path" {
    const source =
        \\const Rtt = struct {
        \\    x: u32,
        \\    pub const init: Rtt = .{ .x = 0 };
        \\};
        \\pub fn example() void {
        \\    var rtt: Rtt = Rtt.init;
        \\    _ = &rtt;
        \\}
    ;
    var tmp_dir = testing.tmpDir(.{});
    defer tmp_dir.cleanup();
    try tmp_dir.dir.writeFile(testing.io, .{ .sub_path = "test.zig", .data = source });
    const path = try tmp_dir.dir.realPathFileAlloc(testing.io, "test.zig", testing.allocator);
    defer testing.allocator.free(path);

    var graph: ModuleGraph = try .init(testing.allocator, testing.io, path, null);
    defer graph.deinit();
    var resolver: TypeResolver = .init(testing.allocator, &graph);
    defer resolver.deinit();

    var linter: Linter = .initWithSemantics(testing.allocator, source, path, &resolver, path, null);
    defer linter.deinit();
    linter.lint();

    for (linter.diagnostics.items) |diagnostic| {
        if (diagnostic.rule != .Z010) continue;
        try testing.expectEqual(1, diagnostic.fixes.len);
        try testing.expectEqualStrings(".", diagnostic.fixes[0].replacement);
        try testing.expectEqualStrings(
            "Rtt.",
            source[diagnostic.fixes[0].start..diagnostic.fixes[0].end],
        );
        return;
    }
    return error.MissingDiagnostic;
}

test "Z011: detect deprecated method call" {
    const source =
        \\const MyType = struct {
        \\    value: u32 = 0,
        \\    /// Deprecated: use newMethod instead
        \\    pub fn oldMethod(self: *@This()) void {
        \\        _ = self;
        \\    }
        \\};
        \\const instance: MyType = .{};
        \\pub fn main() void {
        \\    instance.oldMethod();
        \\}
    ;

    var tmp_dir = testing.tmpDir(.{});
    defer tmp_dir.cleanup();

    try tmp_dir.dir.writeFile(testing.io, .{ .sub_path = "test.zig", .data = source });
    const path = try tmp_dir.dir.realPathFileAlloc(testing.io, "test.zig", testing.allocator);
    defer testing.allocator.free(path);

    var graph: ModuleGraph = try .init(testing.allocator, testing.io, path, null);
    defer graph.deinit();

    var resolver: TypeResolver = .init(testing.allocator, &graph);
    defer resolver.deinit();

    var linter: Linter = .initWithSemantics(testing.allocator, source, path, &resolver, path, null);
    defer linter.deinit();

    linter.lint();

    var found_z011 = false;
    for (linter.diagnostics.items) |d| {
        if (d.rule == rules.Rule.Z011) {
            found_z011 = true;
            break;
        }
    }
    try testing.expect(found_z011);
}

test "Z011: no warning for non-deprecated method" {
    const source =
        \\const MyType = struct {
        \\    value: u32,
        \\    /// Does something useful
        \\    pub fn goodMethod(self: *@This()) void {
        \\        _ = self;
        \\    }
        \\};
        \\pub fn main() void {
        \\    var x: MyType = .{ .value = 0 };
        \\    x.goodMethod();
        \\}
    ;

    var tmp_dir = testing.tmpDir(.{});
    defer tmp_dir.cleanup();

    try tmp_dir.dir.writeFile(testing.io, .{ .sub_path = "test.zig", .data = source });
    const path = try tmp_dir.dir.realPathFileAlloc(testing.io, "test.zig", testing.allocator);
    defer testing.allocator.free(path);

    var graph: ModuleGraph = try .init(testing.allocator, testing.io, path, null);
    defer graph.deinit();

    var resolver: TypeResolver = .init(testing.allocator, &graph);
    defer resolver.deinit();

    var linter: Linter = .initWithSemantics(testing.allocator, source, path, &resolver, path, null);
    defer linter.deinit();

    linter.lint();

    for (linter.diagnostics.items) |d| {
        try testing.expect(d.rule != rules.Rule.Z011);
    }
}

test "Z011: without semantic context, no Z011 warnings" {
    const source =
        \\const MyType = struct {
        \\    /// Deprecated
        \\    pub fn oldMethod(self: *@This()) void { _ = self; }
        \\};
        \\pub fn main() void {
        \\    var x: MyType = .{};
        \\    x.oldMethod();
        \\}
    ;

    var linter: Linter = .init(testing.allocator, source, "test.zig", null);
    defer linter.deinit();
    linter.lint();

    for (linter.diagnostics.items) |d| {
        try testing.expect(d.rule != rules.Rule.Z011);
    }
}

test "Z011: detect deprecated direct function call" {
    const source =
        \\/// Deprecated: use newFunc instead
        \\pub fn oldFunc() void {}
        \\pub fn main() void {
        \\    oldFunc();
        \\}
    ;

    var tmp_dir = testing.tmpDir(.{});
    defer tmp_dir.cleanup();

    try tmp_dir.dir.writeFile(testing.io, .{ .sub_path = "test.zig", .data = source });
    const path = try tmp_dir.dir.realPathFileAlloc(testing.io, "test.zig", testing.allocator);
    defer testing.allocator.free(path);

    var graph: ModuleGraph = try .init(testing.allocator, testing.io, path, null);
    defer graph.deinit();

    var resolver: TypeResolver = .init(testing.allocator, &graph);
    defer resolver.deinit();

    var linter: Linter = .initWithSemantics(testing.allocator, source, path, &resolver, path, null);
    defer linter.deinit();

    linter.lint();

    var found_z011 = false;
    for (linter.diagnostics.items) |d| {
        if (d.rule == rules.Rule.Z011) {
            found_z011 = true;
            break;
        }
    }
    try testing.expect(found_z011);
}

test "Z011: detect deprecated function alias" {
    const source =
        \\/// Deprecated: use newFunc instead
        \\pub fn oldFunc() void {}
        \\pub const aliasFunc = oldFunc;
        \\pub fn main() void {
        \\    aliasFunc();
        \\}
    ;

    var tmp_dir = testing.tmpDir(.{});
    defer tmp_dir.cleanup();

    try tmp_dir.dir.writeFile(testing.io, .{ .sub_path = "test.zig", .data = source });
    const path = try tmp_dir.dir.realPathFileAlloc(testing.io, "test.zig", testing.allocator);
    defer testing.allocator.free(path);

    var graph: ModuleGraph = try .init(testing.allocator, testing.io, path, null);
    defer graph.deinit();

    var resolver: TypeResolver = .init(testing.allocator, &graph);
    defer resolver.deinit();

    var linter: Linter = .initWithSemantics(testing.allocator, source, path, &resolver, path, null);
    defer linter.deinit();

    linter.lint();

    var found_z011 = false;
    for (linter.diagnostics.items) |d| {
        if (d.rule == rules.Rule.Z011) {
            found_z011 = true;
            break;
        }
    }
    try testing.expect(found_z011);
}

test "Z011: detect deprecated type function" {
    const source =
        \\/// Deprecated: use NewList instead
        \\pub fn OldList(comptime T: type) type {
        \\    return struct { items: []T };
        \\}
        \\pub fn main() void {
        \\    _ = OldList(u8);
        \\}
    ;

    var tmp_dir = testing.tmpDir(.{});
    defer tmp_dir.cleanup();

    try tmp_dir.dir.writeFile(testing.io, .{ .sub_path = "test.zig", .data = source });
    const path = try tmp_dir.dir.realPathFileAlloc(testing.io, "test.zig", testing.allocator);
    defer testing.allocator.free(path);

    var graph: ModuleGraph = try .init(testing.allocator, testing.io, path, null);
    defer graph.deinit();

    var resolver: TypeResolver = .init(testing.allocator, &graph);
    defer resolver.deinit();

    var linter: Linter = .initWithSemantics(testing.allocator, source, path, &resolver, path, null);
    defer linter.deinit();

    linter.lint();

    var found_z011 = false;
    for (linter.diagnostics.items) |d| {
        if (d.rule == rules.Rule.Z011) {
            found_z011 = true;
            break;
        }
    }
    try testing.expect(found_z011);
}

test "Z011: detect deprecated type function alias" {
    const source =
        \\/// Deprecated: use NewList instead
        \\pub fn OldList(comptime T: type) type {
        \\    return struct { items: []T };
        \\}
        \\pub const DeprecatedAlias = OldList;
        \\pub fn main() void {
        \\    _ = DeprecatedAlias(u8);
        \\}
    ;

    var tmp_dir = testing.tmpDir(.{});
    defer tmp_dir.cleanup();

    try tmp_dir.dir.writeFile(testing.io, .{ .sub_path = "test.zig", .data = source });
    const path = try tmp_dir.dir.realPathFileAlloc(testing.io, "test.zig", testing.allocator);
    defer testing.allocator.free(path);

    var graph: ModuleGraph = try .init(testing.allocator, testing.io, path, null);
    defer graph.deinit();

    var resolver: TypeResolver = .init(testing.allocator, &graph);
    defer resolver.deinit();

    var linter: Linter = .initWithSemantics(testing.allocator, source, path, &resolver, path, null);
    defer linter.deinit();

    linter.lint();

    var found_z011 = false;
    for (linter.diagnostics.items) |d| {
        if (d.rule == rules.Rule.Z011) {
            found_z011 = true;
            break;
        }
    }
    try testing.expect(found_z011);
}

test "Z011: detect deprecated stdlib function (ArrayListUnmanaged)" {
    const zig_lib_path = (try zig_env.detect(testing.allocator, testing.io)) orelse
        return error.MissingZigLibDir;
    defer testing.allocator.free(zig_lib_path);

    const source =
        \\const std = @import("std");
        \\pub fn main() void {
        \\    _ = std.ArrayListUnmanaged(u8);
        \\}
    ;

    var tmp_dir = testing.tmpDir(.{});
    defer tmp_dir.cleanup();

    try tmp_dir.dir.writeFile(testing.io, .{ .sub_path = "test.zig", .data = source });
    const path = try tmp_dir.dir.realPathFileAlloc(testing.io, "test.zig", testing.allocator);
    defer testing.allocator.free(path);

    var graph: ModuleGraph = try .init(testing.allocator, testing.io, path, zig_lib_path);
    defer graph.deinit();

    var resolver: TypeResolver = .init(testing.allocator, &graph);
    defer resolver.deinit();

    var linter: Linter = .initWithSemantics(testing.allocator, source, path, &resolver, path, null);
    defer linter.deinit();

    linter.lint();

    var found_z011 = false;
    for (linter.diagnostics.items) |d| {
        if (d.rule == rules.Rule.Z011) {
            found_z011 = true;
            break;
        }
    }
    try testing.expect(found_z011);
}

test "Z011: detect deprecated stdlib namespace" {
    var tmp_dir = testing.tmpDir(.{});
    defer tmp_dir.cleanup();

    // Fake stdlib: the deprecation is on the `path` module declaration, not
    // on the function inside it.
    try tmp_dir.dir.createDirPath(testing.io, "lib/std/fs");
    try tmp_dir.dir.writeFile(testing.io, .{
        .sub_path = "lib/std/std.zig",
        .data =
        \\pub const fs = @import("fs.zig");
        ,
    });
    try tmp_dir.dir.writeFile(testing.io, .{
        .sub_path = "lib/std/fs.zig",
        .data =
        \\/// Deprecated, use `std.Io.Dir.path`.
        \\pub const path = @import("fs/path.zig");
        ,
    });
    try tmp_dir.dir.writeFile(testing.io, .{
        .sub_path = "lib/std/fs/path.zig",
        .data =
        \\pub fn basename(path: []const u8) []const u8 {
        \\    return path;
        \\}
        ,
    });

    const source =
        \\const std = @import("std");
        \\pub fn main() void {
        \\    _ = std.fs.path.basename("a/b");
        \\}
    ;
    try tmp_dir.dir.writeFile(testing.io, .{ .sub_path = "test.zig", .data = source });

    const path = try tmp_dir.dir.realPathFileAlloc(testing.io, "test.zig", testing.allocator);
    defer testing.allocator.free(path);
    const zig_lib_path = try tmp_dir.dir.realPathFileAlloc(testing.io, "lib", testing.allocator);
    defer testing.allocator.free(zig_lib_path);

    var graph: ModuleGraph = try .init(testing.allocator, testing.io, path, zig_lib_path);
    defer graph.deinit();

    var resolver: TypeResolver = .init(testing.allocator, &graph);
    defer resolver.deinit();

    var linter: Linter = .initWithSemantics(testing.allocator, source, path, &resolver, path, null);
    defer linter.deinit();
    linter.lint();

    try testing.expectEqual(1, linter.diagnosticCount(.Z011));
}

test "Z011: detect deprecated const field access" {
    // `std.debug.runtime_safety` is a deprecated const, not a call. The
    // initializer and the `if` condition must each report once.
    var tmp_dir = testing.tmpDir(.{});
    defer tmp_dir.cleanup();

    try tmp_dir.dir.createDirPath(testing.io, "lib/std");
    try tmp_dir.dir.writeFile(testing.io, .{
        .sub_path = "lib/std/std.zig",
        .data = "pub const debug = @import(\"debug.zig\");\n",
    });
    try tmp_dir.dir.writeFile(testing.io, .{
        .sub_path = "lib/std/debug.zig",
        .data =
        \\/// Deprecated in favor of `std.lang.Optimize.runtimeSafety`.
        \\pub const runtime_safety = true;
        ,
    });

    const source =
        \\const std = @import("std");
        \\
        \\pub fn example() void {
        \\    const runtime_safety = std.debug.runtime_safety;
        \\    _ = runtime_safety;
        \\    if (std.debug.runtime_safety) {}
        \\}
    ;
    try tmp_dir.dir.writeFile(testing.io, .{ .sub_path = "test.zig", .data = source });

    const path = try tmp_dir.dir.realPathFileAlloc(testing.io, "test.zig", testing.allocator);
    defer testing.allocator.free(path);
    const zig_lib_path = try tmp_dir.dir.realPathFileAlloc(testing.io, "lib", testing.allocator);
    defer testing.allocator.free(zig_lib_path);

    var graph: ModuleGraph = try .init(testing.allocator, testing.io, path, zig_lib_path);
    defer graph.deinit();

    var resolver: TypeResolver = .init(testing.allocator, &graph);
    defer resolver.deinit();

    var linter: Linter = .initWithSemantics(testing.allocator, source, path, &resolver, path, null);
    defer linter.deinit();
    linter.lint();

    try testing.expectEqual(2, linter.diagnosticCount(.Z011));
}

test "Z011: ignore the compiler builtin import" {
    // `@import("builtin")` is the compiler module, not the deprecated
    // `std.builtin` alias. Its fields must not report as std.builtin.
    var tmp_dir = testing.tmpDir(.{});
    defer tmp_dir.cleanup();

    try tmp_dir.dir.createDirPath(testing.io, "lib/std");
    try tmp_dir.dir.writeFile(testing.io, .{
        .sub_path = "lib/std/std.zig",
        .data =
        \\/// Deprecated; use `lang`.
        \\pub const builtin = struct {};
        ,
    });

    const source =
        \\const builtin = @import("builtin");
        \\pub fn example() void {
        \\    if (builtin.mode == .debug) {}
        \\}
    ;
    try tmp_dir.dir.writeFile(testing.io, .{ .sub_path = "test.zig", .data = source });

    const path = try tmp_dir.dir.realPathFileAlloc(testing.io, "test.zig", testing.allocator);
    defer testing.allocator.free(path);
    const zig_lib_path = try tmp_dir.dir.realPathFileAlloc(testing.io, "lib", testing.allocator);
    defer testing.allocator.free(zig_lib_path);

    var graph: ModuleGraph = try .init(testing.allocator, testing.io, path, zig_lib_path);
    defer graph.deinit();

    var resolver: TypeResolver = .init(testing.allocator, &graph);
    defer resolver.deinit();

    var linter: Linter = .initWithSemantics(testing.allocator, source, path, &resolver, path, null);
    defer linter.deinit();
    linter.lint();

    try testing.expectEqual(0, linter.diagnosticCount(.Z011));
}

test "Z011: detect deprecated const and type references" {
    try testing.expectEqual(3, try lintWithSemantics(.Z011,
        \\/// Deprecated: use NEW instead
        \\pub const OLD = 1;
        \\/// Deprecated: use NewType instead
        \\pub const OldType = struct {};
        \\const Holder = struct {
        \\    /// Deprecated: use newConst instead
        \\    pub const oldConst = 2;
        \\};
        \\pub fn example() void {
        \\    _ = OLD;
        \\    const value: OldType = .{};
        \\    _ = value;
        \\    _ = Holder.oldConst;
        \\}
    ));
}

test "Z011: deprecated alias reports at its use, not its declaration" {
    var tmp_dir = testing.tmpDir(.{});
    defer tmp_dir.cleanup();

    try tmp_dir.dir.createDirPath(testing.io, "lib/std");
    try tmp_dir.dir.writeFile(testing.io, .{
        .sub_path = "lib/std/std.zig",
        .data = "pub const mem = @import(\"mem.zig\");\n",
    });
    try tmp_dir.dir.writeFile(testing.io, .{
        .sub_path = "lib/std/mem.zig",
        .data =
        \\/// Deprecated: use overwrite instead
        \\pub fn copyForwards(dest: []u8, source: []const u8) void {
        \\    _ = dest;
        \\    _ = source;
        \\}
        ,
    });

    const source =
        \\const std = @import("std");
        \\const copy = std.mem.copyForwards;
        \\pub fn main() void {
        \\    _ = copy;
        \\}
    ;
    try tmp_dir.dir.writeFile(testing.io, .{ .sub_path = "test.zig", .data = source });

    const path = try tmp_dir.dir.realPathFileAlloc(testing.io, "test.zig", testing.allocator);
    defer testing.allocator.free(path);
    const zig_lib_path = try tmp_dir.dir.realPathFileAlloc(testing.io, "lib", testing.allocator);
    defer testing.allocator.free(zig_lib_path);

    var graph: ModuleGraph = try .init(testing.allocator, testing.io, path, zig_lib_path);
    defer graph.deinit();

    var resolver: TypeResolver = .init(testing.allocator, &graph);
    defer resolver.deinit();

    var linter: Linter = .initWithSemantics(testing.allocator, source, path, &resolver, path, null);
    defer linter.deinit();
    linter.lint();

    try testing.expectEqual(1, linter.diagnosticCount(.Z011));
}

test "Z011: detect deprecated method on a parameter receiver" {
    // `b.lazyDependency(...)` in a build.zig: the receiver is a parameter
    // (`b: *std.Build`), which the resolver does not answer from the module
    // scope. The linter maps it through the enclosing function.
    var tmp_dir = testing.tmpDir(.{});
    defer tmp_dir.cleanup();

    try tmp_dir.dir.createDirPath(testing.io, "lib/std");
    try tmp_dir.dir.writeFile(testing.io, .{
        .sub_path = "lib/std/std.zig",
        .data =
        \\pub const Build = @import("Build.zig");
        ,
    });
    try tmp_dir.dir.writeFile(testing.io, .{
        .sub_path = "lib/std/Build.zig",
        .data =
        \\pub const Build = @This();
        \\
        \\/// Deprecated in favor of `dependencyLazy`.
        \\pub fn lazyDependency(b: *Build, name: []const u8) void {
        \\    _ = b;
        \\    _ = name;
        \\}
        ,
    });

    const source =
        \\const std = @import("std");
        \\pub fn build(b: *std.Build) void {
        \\    b.lazyDependency("tls", .{});
        \\}
    ;
    try tmp_dir.dir.writeFile(testing.io, .{ .sub_path = "test.zig", .data = source });

    const path = try tmp_dir.dir.realPathFileAlloc(testing.io, "test.zig", testing.allocator);
    defer testing.allocator.free(path);
    const zig_lib_path = try tmp_dir.dir.realPathFileAlloc(testing.io, "lib", testing.allocator);
    defer testing.allocator.free(zig_lib_path);

    var graph: ModuleGraph = try .init(testing.allocator, testing.io, path, zig_lib_path);
    defer graph.deinit();

    var resolver: TypeResolver = .init(testing.allocator, &graph);
    defer resolver.deinit();

    var linter: Linter = .initWithSemantics(testing.allocator, source, path, &resolver, path, null);
    defer linter.deinit();
    linter.lint();

    try testing.expectEqual(1, linter.diagnosticCount(.Z011));
}

test "Z011: detect deprecated method through a pointer receiver" {
    // `self: *Foo` is the usual receiver shape; the pointee has to be
    // resolved or method lookup sees a pointer with nothing inside.
    try testing.expectEqual(1, try lintWithSemantics(.Z011,
        \\const Foo = struct {
        \\    /// Deprecated: use newMethod instead
        \\    pub fn oldMethod(self: *Foo) void { _ = self; }
        \\};
        \\fn useIt(f: *Foo) void { f.oldMethod(); }
    ));
}

test "Z011: detect deprecated method on pointer-typed const" {
    try testing.expectEqual(1, try lintWithSemantics(.Z011,
        \\const Foo = struct {
        \\    /// Deprecated: use newMethod instead
        \\    pub fn oldMethod(self: *Foo) void { _ = self; }
        \\};
        \\const instance: *Foo = undefined;
        \\pub fn main() void { instance.oldMethod(); }
    ));
}

test "Z011: detect deprecated method behind orelse" {
    // The parent map had no edge for `orelse`, so the receiver could not walk
    // to its enclosing function and `const x = f.old() orelse return;` went
    // unreported. build.zig's `b.lazyDependency(...) orelse return` is this.
    try testing.expectEqual(1, try lintWithSemantics(.Z011,
        \\const Foo = struct {
        \\    /// Deprecated: use newMethod instead
        \\    pub fn oldMethod(self: *Foo) ?*Foo {
        \\        _ = self;
        \\        return null;
        \\    }
        \\};
        \\fn useIt(f: *Foo) void {
        \\    const x = f.oldMethod() orelse return;
        \\    _ = x;
        \\}
    ));
}

test "Z011: detect deprecated method behind a binary operator" {
    try testing.expectEqual(1, try lintWithSemantics(.Z011,
        \\const Foo = struct {
        \\    /// Deprecated: use newMethod instead
        \\    pub fn check(self: *Foo) bool {
        \\        _ = self;
        \\        return true;
        \\    }
        \\};
        \\fn useIt(f: *Foo, cond: bool) void {
        \\    _ = cond and f.check();
        \\}
    ));
}

test "Z011: detect deprecated stdlib function alias" {
    var tmp_dir = testing.tmpDir(.{});
    defer tmp_dir.cleanup();

    try tmp_dir.dir.createDirPath(testing.io, "lib/std");
    try tmp_dir.dir.writeFile(testing.io, .{
        .sub_path = "lib/std/std.zig",
        .data =
        \\pub const mem = @import("mem.zig");
        ,
    });
    try tmp_dir.dir.writeFile(testing.io, .{
        .sub_path = "lib/std/mem.zig",
        .data =
        \\/// Deprecated: use overwrite instead
        \\pub fn copyForwards(dest: []u8, source: []const u8) void {
        \\    _ = dest;
        \\    _ = source;
        \\}
        ,
    });

    const source =
        \\const std = @import("std");
        \\const copy = std.mem.copyForwards;
        \\pub fn main() void {
        \\    var dest: [2]u8 = undefined;
        \\    copy(&dest, &.{ 1, 2 });
        \\}
    ;
    try tmp_dir.dir.writeFile(testing.io, .{ .sub_path = "test.zig", .data = source });

    const path = try tmp_dir.dir.realPathFileAlloc(testing.io, "test.zig", testing.allocator);
    defer testing.allocator.free(path);
    const zig_lib_path = try tmp_dir.dir.realPathFileAlloc(testing.io, "lib", testing.allocator);
    defer testing.allocator.free(zig_lib_path);

    var graph: ModuleGraph = try .init(testing.allocator, testing.io, path, zig_lib_path);
    defer graph.deinit();

    var resolver: TypeResolver = .init(testing.allocator, &graph);
    defer resolver.deinit();

    var linter: Linter = .initWithSemantics(testing.allocator, source, path, &resolver, path, null);
    defer linter.deinit();
    linter.lint();

    try testing.expectEqual(1, linter.diagnosticCount(.Z011));
}

test "Z011: detect deprecated method on a stdlib type declared in an imported module" {
    // `std.zig.Color` is declared inside zig.zig, which the resolver reaches by
    // following an import from std.zig. The method's definition must name
    // zig.zig through memory the module graph owns: the resolver frees its
    // copy of that path when the lookup returns, and the arena reuses those
    // bytes, so the release binary looked the definition up in the wrong
    // module and read past its node array.
    var tmp_dir = testing.tmpDir(.{});
    defer tmp_dir.cleanup();

    try tmp_dir.dir.createDirPath(testing.io, "lib/std");
    try tmp_dir.dir.writeFile(testing.io, .{
        .sub_path = "lib/std/std.zig",
        .data =
        \\pub const zig = @import("zig.zig");
        ,
    });
    try tmp_dir.dir.writeFile(testing.io, .{
        .sub_path = "lib/std/zig.zig",
        .data =
        \\pub const Color = enum {
        \\    auto,
        \\
        \\    /// Deprecated: use fromEnvironment instead
        \\    pub fn get() Color {
        \\        return .auto;
        \\    }
        \\};
        ,
    });

    const source =
        \\const std = @import("std");
        \\pub fn main() void {
        \\    _ = std.zig.Color.get();
        \\}
    ;
    try tmp_dir.dir.writeFile(testing.io, .{ .sub_path = "test.zig", .data = source });

    const path = try tmp_dir.dir.realPathFileAlloc(testing.io, "test.zig", testing.allocator);
    defer testing.allocator.free(path);
    const zig_lib_path = try tmp_dir.dir.realPathFileAlloc(testing.io, "lib", testing.allocator);
    defer testing.allocator.free(zig_lib_path);

    var graph: ModuleGraph = try .init(testing.allocator, testing.io, path, zig_lib_path);
    defer graph.deinit();

    var resolver: TypeResolver = .init(testing.allocator, &graph);
    defer resolver.deinit();

    var linter: Linter = .initWithSemantics(testing.allocator, source, path, &resolver, path, null);
    defer linter.deinit();
    linter.lint();

    try testing.expectEqual(1, linter.diagnosticCount(.Z011));
}

test "Z011: detect deprecated type function in type positions" {
    // The recursive visitor stops at function signatures, container fields,
    // and type wrappers. The rule must still report calls in those positions,
    // including calls on stdlib declarations like `std.meta.Int`.
    var tmp_dir = testing.tmpDir(.{});
    defer tmp_dir.cleanup();

    try tmp_dir.dir.createDirPath(testing.io, "lib/std");
    try tmp_dir.dir.writeFile(testing.io, .{
        .sub_path = "lib/std/std.zig",
        .data =
        \\pub const meta = @import("meta.zig");
        ,
    });
    try tmp_dir.dir.writeFile(testing.io, .{
        .sub_path = "lib/std/meta.zig",
        .data =
        \\/// Deprecated: use @Int instead
        \\pub fn Int(comptime signedness: u8, comptime bits: u16) type {
        \\    _ = signedness;
        \\    _ = bits;
        \\    return u32;
        \\}
        ,
    });

    const source =
        \\const std = @import("std");
        \\/// Deprecated: use New instead
        \\pub fn Old(comptime T: type) type {
        \\    return struct { items: []T };
        \\}
        \\const S = struct {
        \\    field: Old(u8),
        \\    other: std.meta.Int(.unsigned, 32),
        \\};
        \\pub fn f(x: Old(u8)) std.meta.Int(.signed, 32) {
        \\    _ = x;
        \\    return 0;
        \\}
        \\pub fn g() ?Old(u8) {
        \\    return null;
        \\}
        \\pub fn h() void {
        \\    const arr = [_]type{Old(u8)};
        \\    _ = arr;
        \\}
    ;

    try tmp_dir.dir.writeFile(testing.io, .{ .sub_path = "test.zig", .data = source });
    const path = try tmp_dir.dir.realPathFileAlloc(testing.io, "test.zig", testing.allocator);
    defer testing.allocator.free(path);
    const zig_lib_path = try tmp_dir.dir.realPathFileAlloc(testing.io, "lib", testing.allocator);
    defer testing.allocator.free(zig_lib_path);

    var graph: ModuleGraph = try .init(testing.allocator, testing.io, path, zig_lib_path);
    defer graph.deinit();

    var resolver: TypeResolver = .init(testing.allocator, &graph);
    defer resolver.deinit();

    var linter: Linter = .initWithSemantics(testing.allocator, source, path, &resolver, path, null);
    defer linter.deinit();
    linter.lint();

    // struct field, stdlib struct field, param type, stdlib return type,
    // optional return type, array element
    try testing.expectEqual(6, linter.diagnosticCount(.Z011));
}

test "Z011: deprecated stdlib corpus - real Zig 0.17.1 deprecations" {
    const zig_lib_path = (try zig_env.detect(testing.allocator, testing.io)) orelse
        return error.MissingZigLibDir;
    defer testing.allocator.free(zig_lib_path);

    // Each case uses a real deprecated declaration in the installed Zig 0.17
    // standard library. The installed standard library is the corpus: the
    // test must fail if these declarations stop reporting.
    const test_cases = [_]struct {
        name: []const u8,
        source: [:0]const u8,
        expected_count: usize,
    }{
        .{
            .name = "std.mem.copyBackwards",
            .source =
            \\const std = @import("std");
            \\pub fn main() void {
            \\    var dest: [5]u8 = undefined;
            \\    const src = [_]u8{ 1, 2, 3, 4, 5 };
            \\    std.mem.copyBackwards(u8, &dest, &src);
            \\}
            ,
            .expected_count = 1,
        },
        .{
            .name = "std.mem.indexOf",
            .source =
            \\const std = @import("std");
            \\pub fn main() void {
            \\    _ = std.mem.indexOf(u8, "abc", "b");
            \\}
            ,
            .expected_count = 1,
        },
        .{
            .name = "std.meta.fieldInfo",
            .source =
            \\const std = @import("std");
            \\const Point = struct { x: u8 };
            \\pub fn main() void {
            \\    _ = std.meta.fieldInfo(Point, .x);
            \\}
            ,
            .expected_count = 1,
        },
        .{
            .name = "std.unicode.utf8Decode",
            .source =
            \\const std = @import("std");
            \\pub fn main() !void {
            \\    const bytes = "x";
            \\    _ = try std.unicode.utf8Decode(bytes);
            \\}
            ,
            .expected_count = 1,
        },
        .{
            .name = "std.ArrayListAligned",
            .source =
            \\const std = @import("std");
            \\pub fn main() void {
            \\    _ = std.ArrayListAligned(u8, 8);
            \\}
            ,
            .expected_count = 1,
        },
        .{
            .name = "std.debug.runtime_safety",
            .source =
            \\const std = @import("std");
            \\pub fn main() void {
            \\    _ = std.debug.runtime_safety;
            \\}
            ,
            .expected_count = 1,
        },
        .{
            .name = "std.fs.path.basename",
            .source =
            \\const std = @import("std");
            \\pub fn main() void {
            \\    _ = std.fs.path.basename("a/b");
            \\}
            ,
            .expected_count = 1,
        },
        .{
            .name = "std.fmt.bufPrint",
            .source =
            \\const std = @import("std");
            \\pub fn main() void {
            \\    var buf: [8]u8 = undefined;
            \\    _ = std.fmt.bufPrint(&buf, "x", .{});
            \\}
            ,
            .expected_count = 1,
        },
    };

    var tmp_dir = testing.tmpDir(.{});
    defer tmp_dir.cleanup();

    for (test_cases) |tc| {
        try tmp_dir.dir.writeFile(testing.io, .{ .sub_path = "test.zig", .data = tc.source });
        const path = try tmp_dir.dir.realPathFileAlloc(testing.io, "test.zig", testing.allocator);
        defer testing.allocator.free(path);

        var graph: ModuleGraph = try .init(testing.allocator, testing.io, path, zig_lib_path);
        defer graph.deinit();

        var resolver: TypeResolver = .init(testing.allocator, &graph);
        defer resolver.deinit();

        var linter: Linter = .initWithSemantics(
            testing.allocator,
            tc.source,
            path,
            &resolver,
            path,
            null,
        );
        defer linter.deinit();

        linter.lint();

        var z011_count: usize = 0;
        for (linter.diagnostics.items) |d| {
            if (d.rule == rules.Rule.Z011) {
                z011_count += 1;
            }
        }

        print(
            "Test case '{s}': expected {d}, got {d} ",
            .{ tc.name, tc.expected_count, z011_count },
        );
        if (z011_count != tc.expected_count) {
            print("FAIL\n", .{});
            print("  All diagnostics:\n", .{});
            for (linter.diagnostics.items) |d| {
                print("    {s}: line {d}\n", .{ d.rule.code(), d.line });
            }
        } else {
            print("PASS\n", .{});
        }
        try testing.expectEqual(tc.expected_count, z011_count);
    }
}

test "deprecationSummary keeps a diagnostic to one line" {
    // `std.mem.Allocator.dupeZ` carries a second line of description; the
    // message must not spill onto the next output line.
    const doc = "Deprecated in favor of `dupeSentinel`\nCopies `m` to newly allocated memory.";
    try testing.expectEqualStrings(
        "Deprecated in favor of `dupeSentinel`",
        deprecationSummary(doc),
    );
    // The announcement is not always the first line.
    try testing.expectEqualStrings(
        "Deprecated in favor of X",
        deprecationSummary("Summary\nDeprecated in favor of X\nMore."),
    );
    try testing.expectEqualStrings("Plain summary", deprecationSummary("Plain summary"));
}

test "containsDeprecated" {
    try testing.expect(containsDeprecated("Deprecated: use X instead"));
    try testing.expect(containsDeprecated("deprecated; use X instead"));
    try testing.expect(containsDeprecated("Deprecated, use X instead"));
    try testing.expect(containsDeprecated("Summary\nDeprecated in favor of X"));
    try testing.expect(containsDeprecated("This function is deprecated; use X"));
    try testing.expect(!containsDeprecated("This function is useful"));
    try testing.expect(!containsDeprecated("This function is not deprecated"));
    try testing.expect(!containsDeprecated("Handles deprecated data formats"));
    try testing.expect(!containsDeprecated("deprecation details"));
}

test "Z012: pub fn returning private type" {
    var linter: Linter = .init(testing.allocator,
        \\const Private = struct {};
        \\pub fn getPrivate() Private { return .{}; }
    , "test.zig", null);
    defer linter.deinit();
    linter.lint();
    try testing.expectEqual(1, linter.diagnostics.items.len);
    try testing.expectEqual(rules.Rule.Z012, linter.diagnostics.items[0].rule);
}

test "Z012: pub fn accepting private type parameter" {
    var linter: Linter = .init(testing.allocator,
        \\const Private = struct {};
        \\pub fn usePrivate(p: Private) void { _ = p; }
    , "test.zig", null);
    defer linter.deinit();
    linter.lint();
    try testing.expectEqual(1, linter.diagnostics.items.len);
    try testing.expectEqual(rules.Rule.Z012, linter.diagnostics.items[0].rule);
}

test "Z012: pub fn returning optional private type" {
    var linter: Linter = .init(testing.allocator,
        \\const Private = struct {};
        \\pub fn maybePrivate() ?Private { return null; }
    , "test.zig", null);
    defer linter.deinit();
    linter.lint();
    try testing.expectEqual(1, linter.diagnostics.items.len);
    try testing.expectEqual(rules.Rule.Z012, linter.diagnostics.items[0].rule);
}

test "Z012: pub fn returning error union with private type" {
    var linter: Linter = .init(testing.allocator,
        \\const Private = struct {};
        \\pub fn getPrivateOrError() !Private {
        \\    if (false) return error.Fail;
        \\    return .{};
        \\}
    , "test.zig", null);
    defer linter.deinit();
    linter.lint();
    try testing.expectEqual(1, linter.diagnostics.items.len);
    try testing.expectEqual(rules.Rule.Z012, linter.diagnostics.items[0].rule);
}

test "Z015: pub fn returning private error set" {
    var linter: Linter = .init(testing.allocator,
        \\const Oom = error{OutOfMemory};
        \\pub fn doThing() Oom!void {
        \\    return error.OutOfMemory;
        \\}
    , "test.zig", null);
    defer linter.deinit();
    linter.lint();
    try testing.expectEqual(1, linter.diagnostics.items.len);
    try testing.expectEqual(rules.Rule.Z015, linter.diagnostics.items[0].rule);
}

test "Z015: pub error set merged with || is public" {
    // Composed error sets (`A || B || error{...}`) are pub const type decls;
    // they were never added to public_types, so every use read as private.
    var linter: Linter = .init(testing.allocator,
        \\const frame = @import("frame.zig");
        \\pub const ParseError = frame.EncodeError || error{ Unexpected };
        \\pub fn parse() ParseError!void {}
    , "test.zig", null);
    defer linter.deinit();
    linter.lint();
    try testing.expectEqual(0, linter.diagnosticCount(.Z015));
}

test "Z015: pub error set merged from named aliases is public" {
    var linter: Linter = .init(testing.allocator,
        \\pub const AcceptError = error{ Bad };
        \\pub const FlightError = error{ Worse };
        \\pub const HandleError = AcceptError || FlightError;
        \\pub fn handle() HandleError!void {}
    , "test.zig", null);
    defer linter.deinit();
    linter.lint();
    try testing.expectEqual(0, linter.diagnosticCount(.Z015));
}

test "Z015: runtime boolean || is not a type decl" {
    // A non-pub `||` expression of runtime values must not sneak into
    // public_types; the exposed set below is still private.
    var linter: Linter = .init(testing.allocator,
        \\const ready = true;
        \\const done = ready || false;
        \\const Set = error{Bad};
        \\pub fn f() Set!void {}
    , "test.zig", null);
    defer linter.deinit();
    linter.lint();
    try testing.expectEqual(1, linter.diagnosticCount(.Z015));
}

test "Z012: pub fn returning public type is ok" {
    var linter: Linter = .init(testing.allocator,
        \\pub const Public = struct {};
        \\pub fn getPublic() Public { return .{}; }
    , "test.zig", null);
    defer linter.deinit();
    linter.lint();
    for (linter.diagnostics.items) |d| {
        try testing.expect(d.rule != rules.Rule.Z012);
    }
}

test "Z012: pub fn using pub type from enclosing struct is ok" {
    var linter: Linter = .init(testing.allocator,
        \\const Foo = struct {
        \\    pub const Inner = struct {};
        \\    pub fn a(i: Inner) void { _ = i; }
        \\    pub fn getInner() Inner { return .{}; }
        \\};
    , "test.zig", null);
    defer linter.deinit();
    linter.lint();
    for (linter.diagnostics.items) |d| {
        try testing.expect(d.rule != rules.Rule.Z012);
    }
}

test "Z012: pub fn using non-pub type from enclosing struct is error" {
    var linter: Linter = .init(testing.allocator,
        \\pub const Foo = struct {
        \\    const Inner = struct {};
        \\    pub fn a(i: Inner) void { _ = i; }
        \\};
    , "test.zig", null);
    defer linter.deinit();
    linter.lint();
    try testing.expectEqual(1, linter.diagnostics.items.len);
    try testing.expectEqual(rules.Rule.Z012, linter.diagnostics.items[0].rule);
}

test "Z012: pub fn in nested container using outer pub types is ok" {
    // Methods of Connection.Io reference types pub in the *outer* container
    // (Connection, and Io itself); only the immediate container was searched.
    var linter: Linter = .init(testing.allocator,
        \\pub const Connection = struct {
        \\    pub const Config = struct { retries: u32 };
        \\    pub const Io = struct {
        \\        pub fn get(self: Io, cfg: Config) Config {
        \\            _ = self;
        \\            return cfg;
        \\        }
        \\    };
        \\};
    , "test.zig", null);
    defer linter.deinit();
    linter.lint();
    try testing.expectEqual(0, linter.diagnosticCount(.Z012));
}

test "Z012: pub fn in nested container using outer non-pub type is error" {
    var linter: Linter = .init(testing.allocator,
        \\pub const Connection = struct {
        \\    const Hidden = struct {};
        \\    pub const Io = struct {
        \\        pub fn get(h: Hidden) Hidden {
        \\            return h;
        \\        }
        \\    };
        \\};
    , "test.zig", null);
    defer linter.deinit();
    linter.lint();
    // One diagnostic: the return and the parameter name the same type at the
    // same site, and reporting both reads as two separate findings.
    try testing.expectEqual(1, linter.diagnosticCount(.Z012));
}

test "Z012: pub fn exposing private type through pointer is error" {
    var linter: Linter = .init(testing.allocator,
        \\const Hidden = struct {};
        \\pub fn take(h: *Hidden) void { _ = h; }
    , "test.zig", null);
    defer linter.deinit();
    linter.lint();
    try testing.expectEqual(1, linter.diagnosticCount(.Z012));
}

test "Z012: pub fn exposing private type through slice and array is error" {
    var linter: Linter = .init(testing.allocator,
        \\const Hidden = struct {};
        \\pub fn take(h: []Hidden) void { _ = h; }
        \\pub fn takeArr(h: [4]Hidden) void { _ = h; }
    , "test.zig", null);
    defer linter.deinit();
    linter.lint();
    try testing.expectEqual(2, linter.diagnosticCount(.Z012));
}

test "Z012: self receiver pointer in non-pub container is ok" {
    var linter: Linter = .init(testing.allocator,
        \\const Foo = struct {
        \\    pub fn bar(self: *Foo) void { _ = self; }
        \\};
    , "test.zig", null);
    defer linter.deinit();
    linter.lint();
    try testing.expectEqual(0, linter.diagnosticCount(.Z012));
}

test "Z012: non-pub container self reference by value is ok" {
    var linter: Linter = .init(testing.allocator,
        \\const Foo = struct {
        \\    pub fn bar(s: Foo) Foo { return s; }
        \\};
    , "test.zig", null);
    defer linter.deinit();
    linter.lint();
    try testing.expectEqual(0, linter.diagnosticCount(.Z012));
}

test "Z012: pub fn in tagged union using sibling pub type is ok" {
    // getContainerMembers only handled struct-shaped containers, so types
    // pub inside a union(enum) were invisible to the ancestor search.
    var linter: Linter = .init(testing.allocator,
        \\pub const State = union(enum) {
        \\    idle,
        \\    pub const Close = struct { backend: bool = false };
        \\    pub fn extract(self: *const State) Close {
        \\        _ = self;
        \\        return .{};
        \\    }
        \\};
    , "test.zig", null);
    defer linter.deinit();
    linter.lint();
    try testing.expectEqual(0, linter.diagnosticCount(.Z012));
}

test "Z012: Self alias of @This() in enclosing container is ok" {
    var linter: Linter = .init(testing.allocator,
        \\const Addr = struct {
        \\    const Self = @This();
        \\    port: u16,
        \\    pub fn format(self: Self) void { _ = self; }
        \\};
    , "test.zig", null);
    defer linter.deinit();
    linter.lint();
    try testing.expectEqual(0, linter.diagnosticCount(.Z012));
}

test "getContainerMembers: members outlive the call" {
    // Regression: getContainerMembers kept the [2]Index buffer in its own
    // frame and returned a slice into it — a dangling slice once the frame
    // died. FullContainerDecl only backs <=2-member containers with the
    // caller's buffer, so this read garbage node indices on stacks where
    // the region was reused (CI crashed in nodeTag). Callers now own the
    // buffer; this test clobbers the callee's dead region and then reads
    // the members.
    var linter: Linter = .init(testing.allocator,
        \\const Foo = struct {
        \\    const Inner = struct {};
        \\    pub fn a(i: Inner) void { _ = i; }
        \\};
    , "test.zig", null);
    defer linter.deinit();
    linter.lint();

    // Foo's container is the root var decl's init node.
    const root_decl = linter.tree.rootDecls()[0];
    const var_decl = linter.tree.fullVarDecl(root_decl) orelse
        return error.TestUnexpectedResult;
    const container = var_decl.ast.init_node.unwrap() orelse
        return error.TestUnexpectedResult;

    var buf: [2]Ast.Node.Index = undefined;
    const members = linter.getContainerMembers(container, &buf) orelse
        return error.TestUnexpectedResult;
    try testing.expectEqual(@as(usize, 2), members.len);

    // Reuse the stack the callee's dead frame occupied.
    const junk: [4096]u8 = @splat(0xAA);
    mem.doNotOptimizeAway(junk[0]);

    for (members) |member| {
        // Must stay a real node: garbage reads panic out of bounds here.
        _ = linter.tree.nodeTag(member);
    }
    const first = linter.tree.fullVarDecl(members[0]) orelse
        return error.TestUnexpectedResult;
    try testing.expectEqualStrings(
        "Inner",
        linter.tree.tokenSlice(first.ast.mut_token + 1),
    );
}

test "Z012: pub fn returning builtin type is ok" {
    var linter: Linter = .init(testing.allocator,
        \\pub fn getValue() u32 { return 42; }
    , "test.zig", null);
    defer linter.deinit();
    linter.lint();
    for (linter.diagnostics.items) |d| {
        try testing.expect(d.rule != rules.Rule.Z012);
    }
}

test "Z012: pub fn returning pub alias of arbitrary-width int is ok" {
    // Zig integers take any width; `u40` is a primitive, so `Code` is a type
    // decl, not a private type the caller cannot name.
    var linter: Linter = .init(testing.allocator,
        \\pub const Code = u40;
        \\pub const Wire = [5]u8;
        \\pub fn pack(code: *const Wire) Code {
        \\    var value: u40 = 0;
        \\    for (code) |byte| value = (value << 8) | byte;
        \\    return value;
        \\}
    , "test.zig", null);
    defer linter.deinit();
    linter.lint();
    try testing.expectEqual(0, linter.diagnosticCount(.Z012));
}

test "Z012: private alias of primitive is ok" {
    // Aliases are transparent: callers write `u7` and `f64` directly, so a
    // non-pub alias exposes nothing private.
    var linter: Linter = .init(testing.allocator,
        \\const Code = u40;
        \\const Wid = u7;
        \\const Real = f64;
        \\pub fn code() Code { return 0; }
        \\pub fn width() Wid { return 1; }
        \\pub fn scale() Real { return 1; }
    , "test.zig", null);
    defer linter.deinit();
    linter.lint();
    try testing.expectEqual(0, linter.diagnosticCount(.Z012));
}

test "Z012: private alias wrapping a primitive is ok" {
    var linter: Linter = .init(testing.allocator,
        \\const Bytes = []const u8;
        \\const MaybeCode = ?u40;
        \\const Wire = *const [5]u8;
        \\pub fn read(b: Bytes) MaybeCode { _ = b; return 0; }
        \\pub fn wire() Wire { return undefined; }
    , "test.zig", null);
    defer linter.deinit();
    linter.lint();
    try testing.expectEqual(0, linter.diagnosticCount(.Z012));
}

test "Z012: private alias of alias of primitive is ok" {
    var linter: Linter = .init(testing.allocator,
        \\const Code = u40;
        \\const Short = Code;
        \\pub fn code() Short { return 0; }
    , "test.zig", null);
    defer linter.deinit();
    linter.lint();
    try testing.expectEqual(0, linter.diagnosticCount(.Z012));
}

test "Z012: alias inside struct to primitive is ok" {
    var linter: Linter = .init(testing.allocator,
        \\pub const Proto = struct {
        \\    const Wire = [5]u8;
        \\    const Code = u40;
        \\    pub fn pack(code: *const Wire) Code {
        \\        _ = code;
        \\        return 0;
        \\    }
        \\};
    , "test.zig", null);
    defer linter.deinit();
    linter.lint();
    try testing.expectEqual(0, linter.diagnosticCount(.Z012));
}

test "Z012: private alias wrapping a private type is error" {
    // The wrapper is builtin-shaped, but the element type is not nameable by
    // callers, so the exposure is still real.
    var linter: Linter = .init(testing.allocator,
        \\const Hidden = struct {};
        \\const Wrapped = [2]Hidden;
        \\pub fn getWrapped() Wrapped { return undefined; }
    , "test.zig", null);
    defer linter.deinit();
    linter.lint();
    try testing.expectEqual(1, linter.diagnosticCount(.Z012));
}

test "isArbitraryWidthInt recognises Zig integer spellings" {
    try testing.expect(isArbitraryWidthInt("u1"));
    try testing.expect(isArbitraryWidthInt("u40"));
    try testing.expect(isArbitraryWidthInt("i127"));
    try testing.expect(!isArbitraryWidthInt("u"));
    try testing.expect(!isArbitraryWidthInt("usize"));
    try testing.expect(!isArbitraryWidthInt("u8x"));
    try testing.expect(!isArbitraryWidthInt("f64"));
}

/// Lint `source` as `test.zig` with a module graph behind it, matching what
/// the CLI does. The semantic path answers differently from the syntactic
/// fallback for local aliases, so Z012 needs coverage on both.
fn lintWithSemantics(rule: rules.Rule, source: [:0]const u8) !usize {
    return lintWithLibPath(rule, source, null);
}

fn lintWithInstalledStd(rule: rules.Rule, source: [:0]const u8) !usize {
    const lib_path = (try zig_env.detect(testing.allocator, testing.io)) orelse
        return error.MissingZigLibDir;
    defer testing.allocator.free(lib_path);
    return lintWithLibPath(rule, source, lib_path);
}

fn lintWithLibPath(rule: rules.Rule, source: [:0]const u8, lib_path: ?[]const u8) !usize {
    var tmp_dir = testing.tmpDir(.{});
    defer tmp_dir.cleanup();

    try tmp_dir.dir.writeFile(testing.io, .{ .sub_path = "test.zig", .data = source });
    const path = try tmp_dir.dir.realPathFileAlloc(testing.io, "test.zig", testing.allocator);
    defer testing.allocator.free(path);

    var graph: ModuleGraph = try .init(testing.allocator, testing.io, path, lib_path);
    defer graph.deinit();
    var resolver: TypeResolver = .init(testing.allocator, &graph);
    defer resolver.deinit();

    var config: Config = .{};
    config.setRuleEnabled(rule, true);
    var linter: Linter = .initWithSemantics(
        testing.allocator,
        source,
        path,
        &resolver,
        path,
        &config,
    );
    defer linter.deinit();
    linter.lint();
    return linter.diagnosticCount(rule);
}

// Each case needs a declaration from the installed std, not just a path named `std`.
test "Z010: installed std supplies the createModule parameter type" {
    try testing.expectEqual(1, try lintWithInstalledStd(.Z010,
        \\const std = @import("std");
        \\const Module = std.Build.Module;
        \\pub fn build(b: *std.Build) void {
        \\    _ = b.createModule(Module.CreateOptions{ .optimize = .fast });
        \\}
    ));
}

test "Z029: installed std supplies the assert parameter type" {
    try testing.expectEqual(1, try lintWithInstalledStd(.Z029,
        \\const std = @import("std");
        \\fn check(ok: bool) void { std.debug.assert(@as(bool, ok)); }
    ));
}

test "Z038: installed std supplies the Timestamp constructor return type" {
    try testing.expectEqual(1, try lintWithInstalledStd(.Z038,
        \\const std = @import("std");
        \\const Io = std.Io;
        \\pub const start = Io.Timestamp.fromNanoseconds(0);
    ));
}

test "Z045: installed std declares ArrayList as a type function" {
    try testing.expectEqual(1, try lintWithInstalledStd(.Z045,
        \\const std = @import("std");
        \\fn example() void { _ = comptime std.ArrayList(u8); }
    ));
}

test "Z012: local alias of private type is flagged with semantics" {
    // The resolver answers `user_type` with this module's own path for a local
    // container decl. Reading that as an import excused every such alias.
    try testing.expectEqual(1, try lintWithSemantics(.Z012,
        \\const Hidden = struct {};
        \\const Alias = Hidden;
        \\pub fn getAlias() Alias { return .{}; }
    ));
}

test "Z012: local alias of pub type is ok with semantics" {
    try testing.expectEqual(0, try lintWithSemantics(.Z012,
        \\pub const Bar = struct { v: u8 };
        \\const Foo = Bar;
        \\pub fn getFoo() Foo { return .{ .v = 0 }; }
    ));
}

test "Z012: local alias of primitive is ok with semantics" {
    try testing.expectEqual(0, try lintWithSemantics(.Z012,
        \\const Code = u40;
        \\pub fn pack() Code { return 0; }
    ));
}

test "Z012: alias of nested private type is flagged with semantics" {
    // The resolver answers a field access on a user type as a std_type path,
    // which read as an import and excused the alias.
    try testing.expectEqual(1, try lintWithSemantics(.Z012,
        \\pub const Outer = struct {
        \\    const Inner = struct { v: u8 };
        \\};
        \\const Hidden = Outer.Inner;
        \\pub fn make() Hidden { return .{ .v = 0 }; }
    ));
}

test "Z012: alias of nested pub type is ok" {
    var linter: Linter = .init(testing.allocator,
        \\pub const Outer = struct {
        \\    pub const Pub = struct { v: u8 };
        \\};
        \\const Shown = Outer.Pub;
        \\pub fn make() Shown { return .{ .v = 0 }; }
    , "test.zig", null);
    defer linter.deinit();
    linter.lint();
    try testing.expectEqual(0, linter.diagnosticCount(.Z012));
}

test "Z012: alias of nested private type is flagged" {
    var linter: Linter = .init(testing.allocator,
        \\pub const Outer = struct {
        \\    const Inner = struct { v: u8 };
        \\};
        \\const Hidden = Outer.Inner;
        \\pub fn make() Hidden { return .{ .v = 0 }; }
    , "test.zig", null);
    defer linter.deinit();
    linter.lint();
    try testing.expectEqual(1, linter.diagnosticCount(.Z012));
}

test "Z012: nested private type in signature is flagged" {
    var linter: Linter = .init(testing.allocator,
        \\pub const Outer = struct {
        \\    const Inner = struct { v: u8 };
        \\};
        \\pub fn make() Outer.Inner { return .{ .v = 0 }; }
    , "test.zig", null);
    defer linter.deinit();
    linter.lint();
    try testing.expectEqual(1, linter.diagnosticCount(.Z012));
}

test "Z012: nested pub type in signature is ok" {
    var linter: Linter = .init(testing.allocator,
        \\pub const Outer = struct {
        \\    pub const Pub = struct { v: u8 };
        \\};
        \\pub fn make() Outer.Pub { return .{ .v = 0 }; }
    , "test.zig", null);
    defer linter.deinit();
    linter.lint();
    try testing.expectEqual(0, linter.diagnosticCount(.Z012));
}

test "Z012: nested pub type under a private root is flagged" {
    var linter: Linter = .init(testing.allocator,
        \\const Priv = struct {
        \\    pub const Pub = struct { v: u8 };
        \\};
        \\pub fn make() Priv.Pub { return .{ .v = 0 }; }
    , "test.zig", null);
    defer linter.deinit();
    linter.lint();
    try testing.expectEqual(1, linter.diagnosticCount(.Z012));
}

test "Z012: qualified std path in signature stays clean" {
    var linter: Linter = .init(testing.allocator,
        \\const std = @import("std");
        \\pub fn dump(writer: std.fs.File.Writer) void { _ = writer; }
    , "test.zig", null);
    defer linter.deinit();
    linter.lint();
    try testing.expectEqual(0, linter.diagnosticCount(.Z012));
}

test "Z012: alias of C ABI primitive is ok" {
    // `c_uint` is a primitive, so `UINT` names nothing private.
    var linter: Linter = .init(testing.allocator,
        \\pub const UINT = c_uint;
        \\pub fn setCp(cp: UINT) void { _ = cp; }
    , "test.zig", null);
    defer linter.deinit();
    linter.lint();
    try testing.expectEqual(0, linter.diagnosticCount(.Z012));
}

test "Z012: one diagnostic per function, not per mention" {
    var linter: Linter = .init(testing.allocator,
        \\const Hidden = struct {};
        \\pub fn f(a: Hidden, b: Hidden) void { _ = a; _ = b; }
    , "test.zig", null);
    defer linter.deinit();
    linter.lint();
    try testing.expectEqual(1, linter.diagnosticCount(.Z012));
}

test "Z012: non-pub fn returning private type is ok" {
    var linter: Linter = .init(testing.allocator,
        \\const Private = struct {};
        \\fn getPrivate() Private { return .{}; }
    , "test.zig", null);
    defer linter.deinit();
    linter.lint();
    for (linter.diagnostics.items) |d| {
        try testing.expect(d.rule != rules.Rule.Z012);
    }
}

test "Z012: generic parameter with comptime T: type is ok" {
    var linter: Linter = .init(testing.allocator,
        \\pub fn genericFn(comptime T: type) T { return undefined; }
    , "test.zig", null);
    defer linter.deinit();
    linter.lint();
    for (linter.diagnostics.items) |d| {
        try testing.expect(d.rule != rules.Rule.Z012);
    }
}

test "Z012: pub fn returning public pointer type alias is ok" {
    var linter: Linter = .init(testing.allocator,
        \\pub const Queue = *anyopaque;
        \\pub fn getMain() Queue { return undefined; }
    , "test.zig", null);
    defer linter.deinit();
    linter.lint();
    for (linter.diagnostics.items) |d| {
        try testing.expect(d.rule != rules.Rule.Z012);
    }
}

test "Z012: pub fn returning public comptime block type is ok" {
    var linter: Linter = .init(testing.allocator,
        \\pub const Key = key: { break :key u32; };
        \\pub fn getKey() Key { return 0; }
    , "test.zig", null);
    defer linter.deinit();
    linter.lint();
    for (linter.diagnostics.items) |d| {
        try testing.expect(d.rule != rules.Rule.Z012);
    }
}

test "Z012: pub fn returning public switch type alias is ok" {
    var linter: Linter = .init(testing.allocator,
        \\pub const MyType = switch (true) { true => u32, false => i32 };
        \\pub fn getValue() MyType { return 0; }
    , "test.zig", null);
    defer linter.deinit();
    linter.lint();
    for (linter.diagnostics.items) |d| {
        try testing.expect(d.rule != rules.Rule.Z012);
    }
}

test "Z012: pub fn returning public generic type instantiation is ok" {
    var linter: Linter = .init(testing.allocator,
        \\const std = @import("std");
        \\pub const MyList = std.ArrayList(u32);
        \\pub fn getList() MyList { return undefined; }
    , "test.zig", null);
    defer linter.deinit();
    linter.lint();
    for (linter.diagnostics.items) |d| {
        try testing.expect(d.rule != rules.Rule.Z012);
    }
}

test "Z012: pub fn returning public field access type alias is ok" {
    var linter: Linter = .init(testing.allocator,
        \\const std = @import("std");
        \\pub const Allocator = std.mem.Allocator;
        \\pub fn getAllocator() Allocator { return undefined; }
    , "test.zig", null);
    defer linter.deinit();
    linter.lint();
    for (linter.diagnostics.items) |d| {
        try testing.expect(d.rule != rules.Rule.Z012);
    }
}

test "Z012: pub fn returning public error set is ok" {
    var linter: Linter = .init(testing.allocator,
        \\pub const MyError = error{ OutOfMemory, InvalidInput };
        \\pub fn toInt(err: MyError) u32 { _ = err; return 0; }
    , "test.zig", null);
    defer linter.deinit();
    linter.lint();
    for (linter.diagnostics.items) |d| {
        try testing.expect(d.rule != rules.Rule.Z012);
    }
}

test "Z012: pub fn returning public if expression type is ok" {
    var linter: Linter = .init(testing.allocator,
        \\pub const MyType = if (true) u32 else i32;
        \\pub fn getValue() MyType { return 0; }
    , "test.zig", null);
    defer linter.deinit();
    linter.lint();
    for (linter.diagnostics.items) |d| {
        try testing.expect(d.rule != rules.Rule.Z012);
    }
}

test "Z013: detect unused import" {
    var linter: Linter = .init(testing.allocator,
        \\const foo = @import("foo.zig");
    , "test.zig", null);
    defer linter.deinit();
    linter.lint();
    try testing.expectEqual(1, linter.diagnostics.items.len);
    try testing.expectEqual(rules.Rule.Z013, linter.diagnostics.items[0].rule);
}

test "Z013: import used via field access is ok" {
    var linter: Linter = .init(testing.allocator,
        \\const std = @import("std");
        \\const mem = std.mem;
    , "test.zig", null);
    defer linter.deinit();
    linter.lint();
    for (linter.diagnostics.items) |d| {
        try testing.expect(d.rule != rules.Rule.Z013);
    }
}

test "Z013: discarded import at root should warn" {
    var linter: Linter = .init(testing.allocator,
        \\const _ = @import("foo.zig");
    , "test.zig", null);
    defer linter.deinit();
    linter.lint();
    try testing.expectEqual(1, linter.diagnostics.items.len);
    try testing.expectEqual(rules.Rule.Z013, linter.diagnostics.items[0].rule);
}

test "Z013: discarded import in test block is ok" {
    var linter: Linter = .init(testing.allocator,
        \\test {
        \\    _ = @import("foo.zig");
        \\}
    , "test.zig", null);
    defer linter.deinit();
    linter.lint();
    for (linter.diagnostics.items) |d| {
        try testing.expect(d.rule != rules.Rule.Z013);
    }
}

test "Z013: pub re-export is not unused" {
    var linter: Linter = .init(testing.allocator,
        \\pub const foo = @import("foo.zig");
    , "test.zig", null);
    defer linter.deinit();
    linter.lint();
    for (linter.diagnostics.items) |d| {
        try testing.expect(d.rule != rules.Rule.Z013);
    }
}

test "Z013: import used as identifier is ok" {
    var linter: Linter = .init(testing.allocator,
        \\const foo = @import("foo.zig");
        \\const bar = foo;
    , "test.zig", null);
    defer linter.deinit();
    linter.lint();
    for (linter.diagnostics.items) |d| {
        try testing.expect(d.rule != rules.Rule.Z013);
    }
}

test "Z035: flag qualified use when alias is used elsewhere" {
    var linter: Linter = .init(testing.allocator,
        \\const std = @import("std");
        \\const testing = std.testing;
        \\
        \\test "uses alias" {
        \\    try testing.expect(true);
        \\}
        \\
        \\test "uses long form" {
        \\    try std.testing.expect(true);
        \\}
    , "test.zig", null);
    defer linter.deinit();
    linter.lint();

    try testing.expectEqual(1, linter.diagnosticCount(.Z035));
    var found = false;
    for (linter.diagnostics.items) |diag| {
        if (diag.rule != .Z035) continue;
        found = true;
        try testing.expectEqual(9, diag.line);
        try testing.expectEqualStrings("testing\x00std.testing", diag.context);
    }
    try testing.expect(found);
}

test "Z035: runtime aliases are not collected" {
    var linter: Linter = .init(testing.allocator,
        \\const List = struct { items: []const u8 };
        \\
        \\fn grow(list: *List, other: []const u8) usize {
        \\    const start_len = list.items.len;
        \\    list.items = other;
        \\    return list.items.len - start_len;
        \\}
    , "test.zig", null);
    defer linter.deinit();
    linter.lint();

    try testing.expectEqual(0, linter.diagnosticCount(.Z035));
}

test "Z035: assignment target is not reported" {
    var linter: Linter = .init(testing.allocator,
        \\fn Cache(comptime K: type, comptime V: type) type {
        \\    return struct {
        \\        const Self = @This();
        \\        const Entry = struct { value: V };
        \\        const Node = struct { entry: Entry };
        \\
        \\        fn get(self: *Self, key: K) *Node {
        \\            _ = self;
        \\            _ = key;
        \\            unreachable;
        \\        }
        \\
        \\        pub fn put(self: *Self, key: K, value: V) V {
        \\            const node = self.get(key);
        \\            const old = node.entry.value;
        \\            node.entry.value = value;
        \\            _ = key;
        \\            return old;
        \\        }
        \\    };
        \\}
    , "test.zig", null);
    defer linter.deinit();
    linter.lint();

    try testing.expectEqual(0, linter.diagnosticCount(.Z035));
}

test "Z035: alias declaration is not reported" {
    var linter: Linter = .init(testing.allocator,
        \\const std = @import("std");
        \\const testing = std.testing;
    , "test.zig", null);
    defer linter.deinit();
    linter.lint();
    try testing.expectEqual(0, linter.diagnosticCount(.Z035));
}

test "Z035: alias used by name is ok" {
    var linter: Linter = .init(testing.allocator,
        \\const std = @import("std");
        \\const testing = std.testing;
        \\
        \\test "example" {
        \\    try testing.expect(true);
        \\}
    , "test.zig", null);
    defer linter.deinit();
    linter.lint();
    try testing.expectEqual(0, linter.diagnosticCount(.Z035));
}

test "Z035: no alias means no diagnostic" {
    var linter: Linter = .init(testing.allocator,
        \\const std = @import("std");
        \\
        \\test "example" {
        \\    try std.testing.expect(true);
        \\}
    , "test.zig", null);
    defer linter.deinit();
    linter.lint();
    try testing.expectEqual(0, linter.diagnosticCount(.Z035));
}

test "Z035: alias of a function is matched at full path" {
    var linter: Linter = .init(testing.allocator,
        \\const std = @import("std");
        \\const expect = std.testing.expect;
        \\
        \\test "example" {
        \\    try std.testing.expect(true);
        \\}
    , "test.zig", null);
    defer linter.deinit();
    linter.lint();

    try testing.expectEqual(1, linter.diagnosticCount(.Z035));
    try testing.expectEqualStrings(
        "expect\x00std.testing.expect",
        linter.diagnostics.items[0].context,
    );
}

test "Z035: nested aliases produce one diagnostic" {
    var linter: Linter = .init(testing.allocator,
        \\const std = @import("std");
        \\const testing = std.testing;
        \\const expect = std.testing.expect;
        \\
        \\test "example" {
        \\    try std.testing.expect(true);
        \\}
    , "test.zig", null);
    defer linter.deinit();
    linter.lint();

    try testing.expectEqual(1, linter.diagnosticCount(.Z035));
    try testing.expectEqualStrings(
        "expect\x00std.testing.expect",
        linter.diagnostics.items[0].context,
    );
}

test "Z035: skip alias-vs-source comparisons in a call" {
    var linter: Linter = .init(testing.allocator,
        \\const std = @import("std");
        \\const Allocator = std.mem.Allocator;
        \\
        \\test "alias matches source" {
        \\    try std.testing.expect(Allocator == std.mem.Allocator);
        \\}
    , "test.zig", null);
    defer linter.deinit();
    linter.lint();
    try testing.expectEqual(0, linter.diagnosticCount(.Z035));
}

test "Z035: skip alias-vs-source equality outside a call" {
    var linter: Linter = .init(testing.allocator,
        \\const std = @import("std");
        \\const Allocator = std.mem.Allocator;
        \\const same = Allocator == std.mem.Allocator;
    , "test.zig", null);
    defer linter.deinit();
    linter.lint();
    try testing.expectEqual(0, linter.diagnosticCount(.Z035));
}

test "Z035: skip comparisons nested inside an assertion call" {
    var linter: Linter = .init(testing.allocator,
        \\const std = @import("std");
        \\const testing = std.testing;
        \\
        \\test "alias matches source" {
        \\    compare(@tagName(std.testing), @tagName(testing));
        \\}
    , "test.zig", null);
    defer linter.deinit();
    linter.lint();
    try testing.expectEqual(0, linter.diagnosticCount(.Z035));
}

test "Z035: mixed use in a call is still reported" {
    var linter: Linter = .init(testing.allocator,
        \\const std = @import("std");
        \\const testing = std.testing;
        \\
        \\fn example() void {
        \\    consume(std.testing.expect);
        \\}
    , "test.zig", null);
    defer linter.deinit();
    linter.lint();
    try testing.expectEqual(1, linter.diagnosticCount(.Z035));
}

test "Z035: mixed use in a declaration is still reported" {
    var linter: Linter = .init(testing.allocator,
        \\const std = @import("std");
        \\const testing = std.testing;
        \\
        \\fn example() void {
        \\    var failing: std.testing.FailingAllocator = .init(testing.allocator, .{});
        \\    _ = failing;
        \\}
    , "test.zig", null);
    defer linter.deinit();
    linter.lint();
    try testing.expectEqual(1, linter.diagnosticCount(.Z035));
}

test "Z035: namespace alias in a type position" {
    var linter: Linter = .init(testing.allocator,
        \\const std = @import("std");
        \\const mem = std.mem;
        \\
        \\pub fn clone(allocator: std.mem.Allocator) void {
        \\    _ = allocator;
        \\}
    , "test.zig", null);
    defer linter.deinit();
    linter.lint();

    try testing.expectEqual(1, linter.diagnosticCount(.Z035));
    try testing.expectEqualStrings("mem\x00std.mem", linter.diagnostics.items[0].context);
}

test "Z035: pub alias is still usable" {
    var linter: Linter = .init(testing.allocator,
        \\const std = @import("std");
        \\pub const testing = std.testing;
        \\
        \\test "example" {
        \\    try std.testing.expect(true);
        \\}
    , "test.zig", null);
    defer linter.deinit();
    linter.lint();
    try testing.expectEqual(1, linter.diagnosticCount(.Z035));
}

test "Z035: local aliases are tracked" {
    var linter: Linter = .init(testing.allocator,
        \\const std = @import("std");
        \\
        \\test "example" {
        \\    const testing = std.testing;
        \\    try testing.expect(true);
        \\    try std.testing.expect(true);
        \\}
    , "test.zig", null);
    defer linter.deinit();
    linter.lint();
    try testing.expectEqual(1, linter.diagnosticCount(.Z035));
    try testing.expectEqualStrings("testing\x00std.testing", linter.diagnostics.items[0].context);
}

test "Z035: shadowed alias is not used" {
    var linter: Linter = .init(testing.allocator,
        \\const std = @import("std");
        \\const testing = std.testing;
        \\
        \\test "example" {
        \\    const testing = struct {};
        \\    try std.testing.expect(true);
        \\}
    , "test.zig", null);
    defer linter.deinit();
    linter.lint();
    try testing.expectEqual(0, linter.diagnosticCount(.Z035));
}

test "Z035: shadowed path root does not match alias" {
    var linter: Linter = .init(testing.allocator,
        \\const std = @import("std");
        \\const testing = std.testing;
        \\
        \\test "example" {
        \\    const std = struct {};
        \\    try std.testing.expect(true);
        \\}
    , "test.zig", null);
    defer linter.deinit();
    linter.lint();
    try testing.expectEqual(0, linter.diagnosticCount(.Z035));
}

const TestSourceFile = struct {
    name: []const u8,
    data: []const u8,
};

fn lintZ035WithFiles(files: []const TestSourceFile, main_name: []const u8) !usize {
    var tmp_dir = testing.tmpDir(.{});
    defer tmp_dir.cleanup();
    for (files) |file| {
        try tmp_dir.dir.writeFile(testing.io, .{ .sub_path = file.name, .data = file.data });
    }
    const path = try tmp_dir.dir.realPathFileAlloc(testing.io, main_name, testing.allocator);
    defer testing.allocator.free(path);

    var graph: ModuleGraph = try .init(testing.allocator, testing.io, path, null);
    defer graph.deinit();
    var resolver: TypeResolver = .init(testing.allocator, &graph);
    defer resolver.deinit();

    const source = graph.getModule(path).?.source;
    var linter: Linter = .initWithSemantics(
        testing.allocator,
        source,
        path,
        &resolver,
        path,
        null,
    );
    defer linter.deinit();
    linter.lint();
    return linter.diagnosticCount(.Z035);
}

fn lintZ035WithImport(lib_source: []const u8, source: []const u8) !usize {
    return lintZ035WithFiles(&.{
        .{ .name = "lib.zig", .data = lib_source },
        .{ .name = "test.zig", .data = source },
    }, "test.zig");
}

fn longAliasPathSource(allocator: Allocator, field_count: usize) ![]u8 {
    var path: std.ArrayList(u8) = .empty;
    defer path.deinit(allocator);
    try path.appendSlice(allocator, "g");
    var i: usize = 1;
    while (i < field_count) : (i += 1) try path.appendSlice(allocator, ".n");
    try path.appendSlice(allocator, ".x");

    var source: std.ArrayList(u8) = .empty;
    errdefer source.deinit(allocator);
    try source.appendSlice(allocator, "const g = @import(\"generated\");\nfn f() u8 {\n");
    try source.appendSlice(allocator, "    const old = ");
    try source.appendSlice(allocator, path.items);
    try source.appendSlice(allocator, ";\n    ");
    try source.appendSlice(allocator, path.items);
    try source.appendSlice(allocator, " = 2;\n    return old +% ");
    try source.appendSlice(allocator, path.items);
    try source.appendSlice(allocator, ";\n}\n");
    return source.toOwnedSlice(allocator);
}

test "Z035: overlong alias paths are not suggested" {
    for ([_]usize{ 16, 17 }) |field_count| {
        const source = try longAliasPathSource(testing.allocator, field_count);
        defer testing.allocator.free(source);
        try testing.expectEqual(0, try lintZ035WithFiles(&.{
            .{ .name = "test.zig", .data = source },
        }, "test.zig"));
    }
}

test "Z035: mutable alias target is not suggested" {
    const lib_source =
        \\pub const c = struct {
        \\    pub var fmgr_hook: ?*const fn (u32) void = null;
        \\};
    ;
    const source =
        \\const pguana = @import("lib.zig");
        \\const handler = struct {
        \\    fn f(_: u32) void {}
        \\}.f;
        \\
        \\test "x" {
        \\    const c = pguana.c;
        \\    const old = c.fmgr_hook;
        \\    defer c.fmgr_hook = old;
        \\    c.fmgr_hook = &handler;
        \\    _ = old;
        \\    c.fmgr_hook.?(1);
        \\}
    ;
    try testing.expectEqual(0, try lintZ035WithImport(lib_source, source));
}

test "Z035: var prefix suppresses alias suggestion" {
    const lib_source =
        \\pub const Handler = struct { tag: u8 };
        \\pub var current: Handler = .{ .tag = 0 };
        \\pub const state = struct {
        \\    pub var hook: u8 = 0;
        \\};
        \\pub const holder = struct {
        \\    pub var current: Handler = .{ .tag = 0 };
        \\};
    ;
    const source =
        \\const lib = @import("lib.zig");
        \\
        \\fn useMutablePrefix() void {
        \\    const old = lib.current.tag;
        \\    _ = old;
        \\    _ = lib.current.tag;
        \\}
        \\
        \\fn useNestedVar() void {
        \\    const old = lib.state.hook;
        \\    _ = old;
        \\    _ = lib.state.hook;
        \\}
        \\
        \\fn useDeepPrefix() void {
        \\    const old = lib.holder.current.tag;
        \\    _ = old;
        \\    _ = lib.holder.current.tag;
        \\}
    ;
    try testing.expectEqual(0, try lintZ035WithImport(lib_source, source));
}

test "Z035: alias initializer resolves shadowing at declaration" {
    const lib_source =
        \\pub const c = struct {
        \\    pub var fmgr_hook: ?*const fn (u32) void = null;
        \\};
    ;
    const source =
        \\const pguana = @import("lib.zig");
        \\const handler = struct {
        \\    fn f(_: u32) void {}
        \\}.f;
        \\
        \\test "x" {
        \\    const c = pguana.c;
        \\    {
        \\        const pguana = struct {};
        \\        const old = c.fmgr_hook;
        \\        defer c.fmgr_hook = old;
        \\        c.fmgr_hook = &handler;
        \\        _ = old;
        \\        c.fmgr_hook.?(1);
        \\    }
        \\}
    ;
    try testing.expectEqual(0, try lintZ035WithImport(lib_source, source));
}

test "Z035: cyclic const aliases terminate" {
    const lib_source =
        \\pub const a = b;
        \\pub const b = a;
    ;
    const source =
        \\const lib = @import("lib.zig");
        \\const old = lib.a.value;
        \\
        \\fn use() void {
        \\    _ = old;
        \\    _ = lib.a.value;
        \\}
    ;
    try testing.expectEqual(1, try lintZ035WithImport(lib_source, source));
}

test "Z035: nested namespace alias keeps container scope" {
    const lib_source =
        \\pub const ns = struct {
        \\    const Inner = struct {
        \\        pub var hook: u8 = 0;
        \\    };
        \\    pub const c = Inner;
        \\};
    ;
    const source =
        \\const lib = @import("lib.zig");
        \\const old = lib.ns.c.hook;
        \\
        \\fn use() void {
        \\    _ = old;
        \\    _ = lib.ns.c.hook;
        \\}
    ;
    try testing.expectEqual(0, try lintZ035WithImport(lib_source, source));
}

test "Z035: unresolved import with a write suppresses alias" {
    const source =
        \\const pguana = @import("pguana_c");
        \\const old = pguana.c.fmgr_hook;
        \\
        \\fn use() void {
        \\    pguana.c.fmgr_hook = null;
        \\    _ = old;
        \\    _ = pguana.c.fmgr_hook;
        \\}
    ;
    try testing.expectEqual(0, try lintZ035WithImport("", source));
}

test "Z035: unresolved prefix write suppresses alias" {
    const source =
        \\const pguana = @import("pguana_c");
        \\const old = pguana.c.fmgr_hook;
        \\
        \\fn use() void {
        \\    pguana.c = undefined;
        \\    _ = old;
        \\    _ = pguana.c.fmgr_hook;
        \\}
    ;
    try testing.expectEqual(0, try lintZ035WithImport("", source));
}

test "Z035: unresolved write keeps namespace and skips index expressions" {
    const source =
        \\const pguana = @import("pguana_c");
        \\const c = pguana.c;
        \\
        \\fn use(buf: []u8) void {
        \\    buf[pguana.c.indexOf(0) orelse 0] = 1;
        \\    c.fmgr_hook = null;
        \\    _ = pguana.c;
        \\}
    ;
    try testing.expectEqual(1, try lintZ035WithImport("", source));
}

test "Z035: unresolved re-export write suppresses alias" {
    const lib_source = "pub const c = @import(\"generated\").c;\n";
    const source =
        \\const lib = @import("lib.zig");
        \\const old = lib.c.x;
        \\fn use() void {
        \\    lib.c.x = 2;
        \\    _ = old;
        \\    _ = lib.c.x;
        \\}
    ;
    try testing.expectEqual(0, try lintZ035WithImport(lib_source, source));
}

test "Z035: unresolved local compound write suppresses alias" {
    const source =
        \\fn f() u8 {
        \\    const c = @import("generated");
        \\    const old = c.x;
        \\    c.x += 1;
        \\    return old +% c.x;
        \\}
    ;
    try testing.expectEqual(0, try lintZ035WithImport("", source));
}

test "Z035: compound assignment target is not reported" {
    var linter: Linter = .init(testing.allocator,
        \\const lib = @import("lib.zig");
        \\const old = lib.value;
        \\fn use() void {
        \\    lib.value += 1;
        \\    _ = old;
        \\}
    , "test.zig", null);
    defer linter.deinit();
    linter.lint();
    try testing.expectEqual(0, linter.diagnosticCount(.Z035));
}

test "Z035: alias name collision does not root a parameter snapshot" {
    const lib_source = "pub var hook: u8 = 1;\n";
    const source =
        \\const lib = @import("lib.zig");
        \\fn a() u8 {
        \\    const old = lib.hook;
        \\    return old;
        \\}
        \\fn b(ptr: *struct { tag: u8 }) u8 {
        \\    const p = ptr;
        \\    const old = p.tag;
        \\    p.tag = 2;
        \\    return old +% p.tag;
        \\}
    ;
    try testing.expectEqual(0, try lintZ035WithImport(lib_source, source));
}

test "Z035: unresolved import without a write still reports" {
    const source =
        \\const pguana = @import("pguana_c");
        \\const old = pguana.c.fmgr_hook;
        \\
        \\fn use() void {
        \\    _ = old;
        \\    _ = pguana.c.fmgr_hook;
        \\}
    ;
    try testing.expectEqual(1, try lintZ035WithImport("", source));
}

test "Z035: duplicate import names in different scopes are distinct" {
    var linter: Linter = .init(testing.allocator,
        \\fn a() u8 {
        \\    const x = @import("a.zig");
        \\    const y = x.v;
        \\    return y +% x.v;
        \\}
        \\fn b() u8 {
        \\    const x = @import("b.zig");
        \\    return x.v;
        \\}
    , "test.zig", null);
    defer linter.deinit();
    linter.lint();
    try testing.expectEqual(1, linter.diagnosticCount(.Z035));
}

test "Z035: re-export import cycle keeps module root scope" {
    const a_source =
        \\pub var hook: u8 = 0;
        \\const b = @import("b.zig");
        \\pub fn f() u8 {
        \\    const old = b.api.hook;
        \\    return old +% b.api.hook;
        \\}
    ;
    const b_source =
        \\pub const Other = struct {};
        \\pub const more = 1;
        \\pub const api = @import("a.zig");
    ;
    try testing.expectEqual(0, try lintZ035WithFiles(&.{
        .{ .name = "a.zig", .data = a_source },
        .{ .name = "b.zig", .data = b_source },
    }, "a.zig"));
}

test "Z035: immutable const paths still report" {
    const lib_source =
        \\pub const Handler = struct { tag: u8 };
        \\pub const current: Handler = .{ .tag = 0 };
        \\pub const c = struct {
        \\    pub const stable: u8 = 1;
        \\};
        \\pub const state = struct {
        \\    pub const stable: u8 = 1;
        \\};
    ;
    const source =
        \\const lib = @import("lib.zig");
        \\const c = lib.c;
        \\
        \\fn immutablePath() void {
        \\    const tag = lib.current.tag;
        \\    _ = tag;
        \\    _ = lib.current.tag;
        \\}
        \\
        \\fn constMember() void {
        \\    const stable = lib.state.stable;
        \\    _ = stable;
        \\    _ = lib.state.stable;
        \\}
        \\
        \\fn namespace() void {
        \\    _ = lib.c.stable;
        \\}
    ;
    try testing.expectEqual(3, try lintZ035WithImport(lib_source, source));
}

test "Z014: detect snake_case error set" {
    var linter: Linter = .init(
        testing.allocator,
        "const my_error = error{OutOfMemory};",
        "test.zig",
        null,
    );
    defer linter.deinit();
    linter.lint();
    try testing.expectEqual(1, linter.diagnosticCount(.Z014));
}

test "Z014: allow PascalCase error set" {
    var linter: Linter = .init(
        testing.allocator,
        "const Oom = error{OutOfMemory};",
        "test.zig",
        null,
    );
    defer linter.deinit();
    linter.lint();
    for (linter.diagnostics.items) |d| {
        try testing.expect(d.rule != rules.Rule.Z014);
    }
}

test "Z016: detect compound assert with and" {
    var linter: Linter = .init(testing.allocator,
        \\const std = @import("std");
        \\fn foo() void {
        \\    std.debug.assert(a and b);
        \\}
    , "test.zig", null);
    defer linter.deinit();
    linter.lint();
    var found = false;
    for (linter.diagnostics.items) |d| {
        if (d.rule == rules.Rule.Z016) {
            found = true;
            try testing.expectEqualStrings("and", d.context);
        }
    }
    try testing.expect(found);
}

test "Z016: assert with or is ok (different semantics)" {
    var linter: Linter = .init(testing.allocator,
        \\const assert = @import("std").debug.assert;
        \\fn foo() void {
        \\    assert(x or y);
        \\}
    , "test.zig", null);
    defer linter.deinit();
    linter.lint();
    for (linter.diagnostics.items) |d| {
        try testing.expect(d.rule != rules.Rule.Z016);
    }
}

test "Z016: simple assert is ok" {
    var linter: Linter = .init(testing.allocator,
        \\const std = @import("std");
        \\fn foo() void {
        \\    std.debug.assert(a);
        \\}
    , "test.zig", null);
    defer linter.deinit();
    linter.lint();
    for (linter.diagnostics.items) |d| {
        try testing.expect(d.rule != rules.Rule.Z016);
    }
}

test "Z016: user-defined assert is not rewritten" {
    var linter: Linter = .init(testing.allocator,
        \\fn assert(value: bool) void { _ = value; }
        \\fn check(a: bool, b: bool) void { assert(a and b); }
    , "test.zig", null);
    defer linter.deinit();
    linter.lint();
    try testing.expectEqual(0, linter.diagnosticCount(.Z016));
}

test "Z016: user-defined assert method is not rewritten" {
    var linter: Linter = .init(testing.allocator,
        \\const Recorder = struct { fn assert(value: bool) void { _ = value; } };
        \\fn check(a: bool, b: bool) void { Recorder.assert(a and b); }
    , "test.zig", null);
    defer linter.deinit();
    linter.lint();
    try testing.expectEqual(0, linter.diagnosticCount(.Z016));
}

test "Z016: detect std debug assert alias" {
    var linter: Linter = .init(testing.allocator,
        \\const assert = @import("std").debug.assert;
        \\fn check(a: bool, b: bool) void { assert(a and b); }
    , "test.zig", null);
    defer linter.deinit();
    linter.lint();
    try testing.expectEqual(1, linter.diagnosticCount(.Z016));
}

test "Z017: detect try in return" {
    var linter: Linter = .init(testing.allocator,
        \\fn bar() !u32 {
        \\    return 1;
        \\}
        \\fn foo() !u32 {
        \\    return try bar();
        \\}
    , "test.zig", null);
    defer linter.deinit();
    linter.lint();
    try testing.expectEqual(1, linter.diagnosticCount(.Z017));
}

test "Z017: advise hoisting try when optional return payload may need coercion" {
    var linter: Linter = .init(testing.allocator,
        \\const Thing = struct {};
        \\fn allocThing() !Thing {
        \\    return .{};
        \\}
        \\fn foo() !?Thing {
        \\    return try allocThing();
        \\}
    , "test.zig", null);
    defer linter.deinit();
    linter.lint();
    try testing.expectEqual(1, linter.diagnosticCount(.Z017));
    for (linter.diagnostics.items) |diagnostic| {
        if (diagnostic.rule == .Z017) {
            try testing.expectEqualStrings("allocThing()", diagnostic.context);
        }
    }
}

test "Z019: @This() in named struct should warn" {
    var linter: Linter = .init(testing.allocator,
        \\const Foo = struct {
        \\    const Self = @This();
        \\};
    , "test.zig", null);
    defer linter.deinit();
    linter.lint();
    var found = false;
    for (linter.diagnostics.items) |d| {
        if (d.rule == rules.Rule.Z019) {
            found = true;
            try testing.expectEqualStrings("Foo", d.context);
        }
    }
    try testing.expect(found);
}

test "Z019: @This() in anonymous struct is ok" {
    var linter: Linter = .init(testing.allocator,
        \\fn Generic(comptime T: type) type {
        \\    _ = T;
        \\    return struct {
        \\        const Self = @This();
        \\    };
        \\}
    , "test.zig", null);
    defer linter.deinit();
    linter.lint();
    for (linter.diagnostics.items) |d| {
        try testing.expect(d.rule != rules.Rule.Z019);
    }
}

test "Z019: nested named struct should warn" {
    var linter: Linter = .init(testing.allocator,
        \\const Outer = struct {
        \\    const Inner = struct {
        \\        const Self = @This();
        \\    };
        \\};
    , "test.zig", null);
    defer linter.deinit();
    linter.lint();
    var found = false;
    for (linter.diagnostics.items) |d| {
        if (d.rule == rules.Rule.Z019) {
            found = true;
            try testing.expectEqualStrings("Inner", d.context);
        }
    }
    try testing.expect(found);
}

test "Z019: @This() in local struct (inside fn) is ok" {
    var linter: Linter = .init(testing.allocator,
        \\fn foo() void {
        \\    const Local = struct {
        \\        const Self = @This();
        \\    };
        \\    _ = Local;
        \\}
    , "test.zig", null);
    defer linter.deinit();
    linter.lint();
    for (linter.diagnostics.items) |d| {
        try testing.expect(d.rule != rules.Rule.Z019);
    }
}

test "Z019: @This() in local struct (inside test) is ok" {
    var linter: Linter = .init(testing.allocator,
        \\test {
        \\    const Local = struct {
        \\        const Self = @This();
        \\    };
        \\    _ = Local;
        \\}
    , "test.zig", null);
    defer linter.deinit();
    linter.lint();
    for (linter.diagnostics.items) |d| {
        try testing.expect(d.rule != rules.Rule.Z019);
    }
}

test "Z019: @This() in local struct inside nested if blocks is ok" {
    var linter: Linter = .init(testing.allocator,
        \\fn foo() void {
        \\    if (true) {
        \\        if (true) {
        \\            if (true) {
        \\                const Local = struct {
        \\                    const Self = @This();
        \\                };
        \\                _ = Local;
        \\            }
        \\        }
        \\    }
        \\}
    , "test.zig", null);
    defer linter.deinit();
    linter.lint();
    for (linter.diagnostics.items) |d| {
        try testing.expect(d.rule != rules.Rule.Z019);
    }
}

test "Z020: inline @This() should warn" {
    var linter: Linter = .init(testing.allocator,
        \\const Foo = struct {
        \\    fn method() @This() { return undefined; }
        \\};
    , "test.zig", null);
    defer linter.deinit();
    linter.lint();
    var found = false;
    for (linter.diagnostics.items) |d| {
        if (d.rule == rules.Rule.Z020) {
            found = true;
            try testing.expectEqualStrings("Foo", d.context);
        }
    }
    try testing.expect(found);
}

test "Z020: inline @This() in anonymous struct recommends Self" {
    var linter: Linter = .init(testing.allocator,
        \\fn Wrapper() type {
        \\    return struct { fn method() @This() { return undefined; } };
        \\}
    , "test.zig", null);
    defer linter.deinit();
    linter.lint();
    try testing.expectEqual(1, linter.diagnosticCount(.Z020));
    for (linter.diagnostics.items) |diagnostic| {
        if (diagnostic.rule == .Z020) {
            try testing.expectEqualStrings("", diagnostic.context);
        }
    }
}

test "Z020: @This() as function argument is ok" {
    var linter: Linter = .init(testing.allocator,
        \\const std = @import("std");
        \\test {
        \\    std.testing.refAllDecls(@This());
        \\}
    , "test.zig", null);
    defer linter.deinit();
    linter.lint();
    for (linter.diagnostics.items) |d| {
        try testing.expect(d.rule != rules.Rule.Z020);
    }
}

test "Z021: file-struct @This() alias should match filename or Self" {
    var linter: Linter = .init(testing.allocator,
        \\const SelfType = @This();
        \\value: u32,
    , "Writer.zig", null);
    defer linter.deinit();
    linter.lint();
    var found = false;
    for (linter.diagnostics.items) |d| {
        if (d.rule == rules.Rule.Z021) found = true;
    }
    try testing.expect(found);
}

test "Z021: file-struct @This() alias matching filename is ok" {
    var linter: Linter = .init(testing.allocator,
        \\const Writer = @This();
        \\value: u32,
    , "Writer.zig", null);
    defer linter.deinit();
    linter.lint();
    for (linter.diagnostics.items) |d| {
        try testing.expect(d.rule != rules.Rule.Z021);
    }
}

test "Z021: file-struct @This() alias Self is ok" {
    var linter: Linter = .init(testing.allocator,
        \\const Self = @This();
        \\value: u32,
    , "Writer.zig", null);
    defer linter.deinit();
    linter.lint();
    for (linter.diagnostics.items) |d| {
        try testing.expect(d.rule != rules.Rule.Z021);
    }
}

test "Z022: anonymous struct @This() alias should be Self" {
    var linter: Linter = .init(testing.allocator,
        \\fn Generic(comptime T: type) type {
        \\    _ = T;
        \\    return struct {
        \\        const This = @This();
        \\    };
        \\}
    , "test.zig", null);
    defer linter.deinit();
    linter.lint();
    var found = false;
    for (linter.diagnostics.items) |d| {
        if (d.rule == rules.Rule.Z022) {
            found = true;
            try testing.expectEqualStrings("This", d.context);
        }
    }
    try testing.expect(found);
}

test "Z022: anonymous struct @This() alias Self is ok" {
    var linter: Linter = .init(testing.allocator,
        \\fn Generic(comptime T: type) type {
        \\    _ = T;
        \\    return struct {
        \\        const Self = @This();
        \\    };
        \\}
    , "test.zig", null);
    defer linter.deinit();
    linter.lint();
    for (linter.diagnostics.items) |d| {
        try testing.expect(d.rule != rules.Rule.Z022);
    }
}

test "Z022: local struct @This() alias should be Self" {
    var linter: Linter = .init(testing.allocator,
        \\fn foo() void {
        \\    const Local = struct {
        \\        const This = @This();
        \\    };
        \\    _ = Local;
        \\}
    , "test.zig", null);
    defer linter.deinit();
    linter.lint();
    var found = false;
    for (linter.diagnostics.items) |d| {
        if (d.rule == rules.Rule.Z022) found = true;
    }
    try testing.expect(found);
}

test "Z023: argument order - allocator before type param" {
    var linter: Linter = .init(testing.allocator,
        \\const std = @import("std");
        \\fn bad(allocator: std.mem.Allocator, comptime T: type) void {
        \\    _ = .{ allocator, T };
        \\}
    , "test.zig", null);
    defer linter.deinit();
    linter.lint();
    var found = false;
    for (linter.diagnostics.items) |d| {
        if (d.rule == rules.Rule.Z023) found = true;
    }
    try testing.expect(found);
}

test "Z023: argument order - io before allocator" {
    var linter: Linter = .init(testing.allocator,
        \\const std = @import("std");
        \\fn bad(io: std.Io, allocator: std.mem.Allocator) void {
        \\    _ = .{ io, allocator };
        \\}
    , "test.zig", null);
    defer linter.deinit();
    linter.lint();
    var found = false;
    for (linter.diagnostics.items) |d| {
        if (d.rule == rules.Rule.Z023) found = true;
    }
    try testing.expect(found);
}

test "Z023: argument order - correct order is ok" {
    var linter: Linter = .init(testing.allocator,
        \\const std = @import("std");
        \\fn good(comptime T: type, comptime size: usize, allocator: std.mem.Allocator,
        \\    io: std.Io, value: u32) void {
        \\    _ = .{ T, size, allocator, io, value };
        \\}
    , "test.zig", null);
    defer linter.deinit();
    linter.lint();
    for (linter.diagnostics.items) |d| {
        try testing.expect(d.rule != rules.Rule.Z023);
    }
}

test "Z023: argument order - aliased Allocator" {
    const source =
        \\const std = @import("std");
        \\const Alloc = std.mem.Allocator;
        \\fn bad(alloc: Alloc, comptime size: usize) void {
        \\    _ = .{ alloc, size };
        \\}
    ;

    var tmp_dir = testing.tmpDir(.{});
    defer tmp_dir.cleanup();

    try tmp_dir.dir.writeFile(testing.io, .{ .sub_path = "test.zig", .data = source });
    const path = try tmp_dir.dir.realPathFileAlloc(testing.io, "test.zig", testing.allocator);
    defer testing.allocator.free(path);

    var graph: ModuleGraph = try .init(testing.allocator, testing.io, path, null);
    defer graph.deinit();

    var resolver: TypeResolver = .init(testing.allocator, &graph);
    defer resolver.deinit();

    var linter: Linter = .initWithSemantics(testing.allocator, source, path, &resolver, path, null);
    defer linter.deinit();
    linter.lint();

    var found = false;
    for (linter.diagnostics.items) |d| {
        if (d.rule == rules.Rule.Z023) found = true;
    }
    try testing.expect(found);
}

test "Z023: argument order - aliased Io" {
    const source =
        \\const std = @import("std");
        \\const MyIo = std.Io;
        \\fn bad(io: MyIo, gpa: std.mem.Allocator) void {
        \\    _ = .{ io, gpa };
        \\}
    ;

    var tmp_dir = testing.tmpDir(.{});
    defer tmp_dir.cleanup();

    try tmp_dir.dir.writeFile(testing.io, .{ .sub_path = "test.zig", .data = source });
    const path = try tmp_dir.dir.realPathFileAlloc(testing.io, "test.zig", testing.allocator);
    defer testing.allocator.free(path);

    var graph: ModuleGraph = try .init(testing.allocator, testing.io, path, null);
    defer graph.deinit();

    var resolver: TypeResolver = .init(testing.allocator, &graph);
    defer resolver.deinit();

    var linter: Linter = .initWithSemantics(testing.allocator, source, path, &resolver, path, null);
    defer linter.deinit();
    linter.lint();

    var found = false;
    for (linter.diagnostics.items) |d| {
        if (d.rule == rules.Rule.Z023) found = true;
    }
    try testing.expect(found);
}

test "Z023: receiver param with @This() is ok" {
    var linter: Linter = .init(testing.allocator,
        \\const std = @import("std");
        \\const Foo = struct {
        \\    pub fn bar(self: *@This(), alloc: std.mem.Allocator) void {
        \\        _ = .{ self, alloc };
        \\    }
        \\};
    , "test.zig", null);
    defer linter.deinit();
    linter.lint();
    for (linter.diagnostics.items) |d| {
        try testing.expect(d.rule != rules.Rule.Z023);
    }
}

test "Z023: receiver param with Self is ok" {
    var linter: Linter = .init(testing.allocator,
        \\const std = @import("std");
        \\const Foo = struct {
        \\    const Self = @This();
        \\    pub fn bar(self: *Self, alloc: std.mem.Allocator) void {
        \\        _ = .{ self, alloc };
        \\    }
        \\};
    , "test.zig", null);
    defer linter.deinit();
    linter.lint();
    for (linter.diagnostics.items) |d| {
        try testing.expect(d.rule != rules.Rule.Z023);
    }
}

test "Z023: receiver param with struct name is ok (semantic)" {
    const source =
        \\const std = @import("std");
        \\const Foo = struct {
        \\    pub fn bar(self: *Foo, alloc: std.mem.Allocator) void {
        \\        _ = .{ self, alloc };
        \\    }
        \\};
    ;

    var tmp_dir = testing.tmpDir(.{});
    defer tmp_dir.cleanup();

    try tmp_dir.dir.writeFile(testing.io, .{ .sub_path = "test.zig", .data = source });
    const path = try tmp_dir.dir.realPathFileAlloc(testing.io, "test.zig", testing.allocator);
    defer testing.allocator.free(path);

    var graph: ModuleGraph = try .init(testing.allocator, testing.io, path, null);
    defer graph.deinit();

    var resolver: TypeResolver = .init(testing.allocator, &graph);
    defer resolver.deinit();

    var linter: Linter = .initWithSemantics(testing.allocator, source, path, &resolver, path, null);
    defer linter.deinit();
    linter.lint();

    for (linter.diagnostics.items) |d| {
        try testing.expect(d.rule != rules.Rule.Z023);
    }
}

test "Z023: file-as-struct receiver is ok (semantic)" {
    const source =
        \\const std = @import("std");
        \\const Terminal = @This();
        \\pub fn deinit(self: *Terminal, alloc: std.mem.Allocator) void {
        \\    _ = .{ self, alloc };
        \\}
    ;

    var tmp_dir = testing.tmpDir(.{});
    defer tmp_dir.cleanup();

    try tmp_dir.dir.writeFile(testing.io, .{ .sub_path = "Terminal.zig", .data = source });
    const path = try tmp_dir.dir.realPathFileAlloc(testing.io, "Terminal.zig", testing.allocator);
    defer testing.allocator.free(path);

    var graph: ModuleGraph = try .init(testing.allocator, testing.io, path, null);
    defer graph.deinit();

    var resolver: TypeResolver = .init(testing.allocator, &graph);
    defer resolver.deinit();

    var linter: Linter = .initWithSemantics(testing.allocator, source, path, &resolver, path, null);
    defer linter.deinit();
    linter.lint();

    for (linter.diagnostics.items) |d| {
        try testing.expect(d.rule != rules.Rule.Z023);
    }
}

test "Z023: non-receiver first param still checked" {
    // A non-receiver first param does not disable checking of the rest;
    // the runtime value is position-free, the structural inversion is not.
    var linter: Linter = .init(testing.allocator,
        \\const std = @import("std");
        \\fn bad(value: u32, io: std.Io, gpa: std.mem.Allocator) void {
        \\    _ = .{ value, io, gpa };
        \\}
    , "test.zig", null);
    defer linter.deinit();
    linter.lint();
    var found = false;
    for (linter.diagnostics.items) |d| {
        if (d.rule == rules.Rule.Z023) found = true;
    }
    try testing.expect(found);
}

test "Z023: multiple violations reported" {
    var linter: Linter = .init(testing.allocator,
        \\const std = @import("std");
        \\fn bad(io: std.Io, comptime T: type, alloc: std.mem.Allocator) void {
        \\    _ = .{ io, T, alloc };
        \\}
    , "test.zig", null);
    defer linter.deinit();
    linter.lint();
    var count: usize = 0;
    for (linter.diagnostics.items) |d| {
        if (d.rule == rules.Rule.Z023) count += 1;
    }
    try testing.expect(count >= 2);
}

test "Z023: comptime value after allocator is bad" {
    var linter: Linter = .init(testing.allocator,
        \\const std = @import("std");
        \\fn bad(alloc: std.mem.Allocator, comptime size: usize) void {
        \\    _ = .{ alloc, size };
        \\}
    , "test.zig", null);
    defer linter.deinit();
    linter.lint();
    try testing.expectEqual(1, linter.diagnosticCount(.Z023));
}

test "Z023: format string after allocator is ok" {
    var linter: Linter = .init(testing.allocator,
        \\const std = @import("std");
        \\fn print(gpa: std.mem.Allocator, comptime fmt: []const u8, args: anytype) void {
        \\    _ = .{ gpa, fmt, args };
        \\}
    , "test.zig", null);
    defer linter.deinit();
    linter.lint();
    try testing.expectEqual(0, linter.diagnosticCount(.Z023));
}

test "Z023: comptime string after allocator without args is bad" {
    var linter: Linter = .init(testing.allocator,
        \\const std = @import("std");
        \\fn bad(gpa: std.mem.Allocator, comptime name: []const u8) void {
        \\    _ = .{ gpa, name };
        \\}
    , "test.zig", null);
    defer linter.deinit();
    linter.lint();
    try testing.expectEqual(1, linter.diagnosticCount(.Z023));
}

test "Z023: type param after allocator before format string is bad" {
    var linter: Linter = .init(testing.allocator,
        \\const std = @import("std");
        \\fn bad(gpa: std.mem.Allocator, comptime T: type, comptime fmt: []const u8,
        \\    args: anytype) T {
        \\    _ = .{ gpa, fmt, args };
        \\}
    , "test.zig", null);
    defer linter.deinit();
    linter.lint();
    try testing.expectEqual(1, linter.diagnosticCount(.Z023));
}

test "Z023: comptime value before allocator is ok" {
    var linter: Linter = .init(testing.allocator,
        \\const std = @import("std");
        \\fn good(comptime size: usize, alloc: std.mem.Allocator) void {
        \\    _ = .{ size, alloc };
        \\}
    , "test.zig", null);
    defer linter.deinit();
    linter.lint();
    for (linter.diagnostics.items) |d| {
        try testing.expect(d.rule != rules.Rule.Z023);
    }
}

test "Z023: runtime value before comptime param is ok" {
    // Writer.print(w, comptime fmt, args): runtime value params take
    // any position; the rule orders structural params, not prose.
    var linter: Linter = .init(testing.allocator,
        \\fn writeMetric(writer: u32, comptime name: []const u8) void {
        \\    _ = .{ writer, name };
        \\}
    , "test.zig", null);
    defer linter.deinit();
    linter.lint();
    try testing.expectEqual(0, linter.diagnosticCount(.Z023));
}

test "Z023: ctx before comptime callback is ok" {
    // Registration APIs read best as (ctx, comptime cb); the rule must not
    // force the callback before the context it closes over.
    var linter: Linter = .init(testing.allocator,
        \\fn watch(ctx: anytype, comptime cb: fn (@TypeOf(ctx)) void) void {
        \\    _ = .{ ctx, cb };
        \\}
    , "test.zig", null);
    defer linter.deinit();
    linter.lint();
    try testing.expectEqual(0, linter.diagnosticCount(.Z023));
}

test "Z023: io param after runtime value is ok" {
    var linter: Linter = .init(testing.allocator,
        \\const std = @import("std");
        \\fn good(path: []const u8, io: std.Io) void {
        \\    _ = .{ path, io };
        \\}
    , "test.zig", null);
    defer linter.deinit();
    linter.lint();
    try testing.expectEqual(0, linter.diagnosticCount(.Z023));
}

test "Z024: detect line exceeding 120 bytes" {
    // Line with 121 bytes (11 + 108 + 2)
    var linter: Linter = .init(
        testing.allocator,
        "const x = \"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa" ++
            "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa" ++
            "aaaaaaaaaaaaaaaaaaaaaaaaaaaa" ++
            "\";\n",
        "test.zig",
        null,
    );
    defer linter.deinit();
    linter.lint();
    var found = false;
    for (linter.diagnostics.items) |d| {
        if (d.rule == rules.Rule.Z024) found = true;
    }
    try testing.expect(found);
}

test "Z024: allow line with exactly 120 bytes" {
    // Line with exactly 120 bytes (11 + 107 + 2)
    var linter: Linter = .init(
        testing.allocator,
        "const x = \"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa" ++
            "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa" ++
            "aaaaaaaaaaaaaaaaaaaaaaaaaaa" ++
            "\";\n",
        "test.zig",
        null,
    );
    defer linter.deinit();
    linter.lint();
    for (linter.diagnostics.items) |d| {
        if (d.rule == rules.Rule.Z024) {
            // Should not find Z024 for exactly 120 bytes
            try testing.expect(false);
        }
    }
}

test "Z024: do not count CRLF terminator" {
    var linter: Linter = .init(
        testing.allocator,
        "const x = \"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa" ++
            "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa" ++
            "aaaaaaaaaaaaaaaaaaaaaaaaaaa" ++
            "\";\r\n",
        "test.zig",
        null,
    );
    defer linter.deinit();
    linter.lint();
    try testing.expectEqual(0, linter.diagnosticCount(.Z024));
}

test "Z024: allow short line" {
    var linter: Linter = .init(testing.allocator, "const x = 1;\n", "test.zig", null);
    defer linter.deinit();
    linter.lint();
    for (linter.diagnostics.items) |d| {
        if (d.rule == rules.Rule.Z024) {
            try testing.expect(false);
        }
    }
}

test "Z025: detect catch return" {
    var linter: Linter = .init(testing.allocator,
        \\fn foo() !u32 {
        \\    return bar() catch |err| return err;
        \\}
    , "test.zig", null);
    defer linter.deinit();
    linter.lint();
    var found = false;
    for (linter.diagnostics.items) |d| {
        if (d.rule == rules.Rule.Z025) found = true;
    }
    try testing.expect(found);
}

test "Z025: allow catch with different body" {
    var linter: Linter = .init(testing.allocator,
        \\fn foo() !u32 {
        \\    return bar() catch |err| {
        \\        log.err("{}", .{err});
        \\        return err;
        \\    };
        \\}
    , "test.zig", null);
    defer linter.deinit();
    linter.lint();
    for (linter.diagnostics.items) |d| {
        if (d.rule == rules.Rule.Z025) {
            try testing.expect(false);
        }
    }
}

test "Z025: allow catch without payload" {
    var linter: Linter = .init(testing.allocator,
        \\fn foo() !u32 {
        \\    return bar() catch return;
        \\}
    , "test.zig", null);
    defer linter.deinit();
    linter.lint();
    for (linter.diagnostics.items) |d| {
        if (d.rule == rules.Rule.Z025) {
            try testing.expect(false);
        }
    }
}

test "Z025: allow catch returning different value" {
    var linter: Linter = .init(testing.allocator,
        \\fn foo() !u32 {
        \\    return bar() catch |err| return error.Other;
        \\}
    , "test.zig", null);
    defer linter.deinit();
    linter.lint();
    for (linter.diagnostics.items) |d| {
        if (d.rule == rules.Rule.Z025) {
            try testing.expect(false);
        }
    }
}

test "Z025: detect catch return in assignment context" {
    var linter: Linter = .init(testing.allocator,
        \\fn foo() !u32 {
        \\    const x = bar() catch |err| return err;
        \\    return x;
        \\}
    , "test.zig", null);
    defer linter.deinit();
    linter.lint();
    try testing.expectEqual(1, linter.diagnosticCount(.Z025));
}

test "Z025: allow catch with discard payload" {
    var linter: Linter = .init(testing.allocator,
        \\fn foo() !u32 {
        \\    return bar() catch |_| return error.Other;
        \\}
    , "test.zig", null);
    defer linter.deinit();
    linter.lint();
    try testing.expectEqual(0, linter.diagnosticCount(.Z025));
}

test "Z025: no false positive on clean code" {
    var linter: Linter = .init(testing.allocator,
        \\fn foo() !u32 {
        \\    return try bar();
        \\}
    , "test.zig", null);
    defer linter.deinit();
    linter.lint();
    try testing.expectEqual(0, linter.diagnosticCount(.Z025));
}

test "Z025: detect catch switch returning each error" {
    var linter: Linter = .init(testing.allocator,
        \\fn foo() !u32 {
        \\    const a = bar() catch |err| switch (err) {
        \\        error.Foo => return error.Foo,
        \\        error.Bar => return error.Bar,
        \\    };
        \\    return a;
        \\}
    , "test.zig", null);
    defer linter.deinit();
    linter.lint();
    try testing.expectEqual(1, linter.diagnosticCount(.Z025));
}

test "Z025: detect catch switch with else returning the payload" {
    var linter: Linter = .init(testing.allocator,
        \\fn foo() !u32 {
        \\    const a = bar() catch |err| switch (err) {
        \\        error.Foo => return error.Foo,
        \\        else => return err,
        \\    };
        \\    return a;
        \\}
    , "test.zig", null);
    defer linter.deinit();
    linter.lint();
    try testing.expectEqual(1, linter.diagnosticCount(.Z025));
}

test "Z025: detect catch return switch returning each error" {
    var linter: Linter = .init(testing.allocator,
        \\fn foo() !u32 {
        \\    const a = bar() catch |err| return switch (err) {
        \\        error.Foo => error.Foo,
        \\        error.Bar => error.Bar,
        \\    };
        \\    return a;
        \\}
    , "test.zig", null);
    defer linter.deinit();
    linter.lint();
    try testing.expectEqual(1, linter.diagnosticCount(.Z025));
}

test "Z025: allow catch return switch mapping to a different error" {
    var linter: Linter = .init(testing.allocator,
        \\fn foo() !u32 {
        \\    const a = bar() catch |err| return switch (err) {
        \\        error.Foo => error.Other,
        \\        error.Bar => error.Bar,
        \\    };
        \\    return a;
        \\}
    , "test.zig", null);
    defer linter.deinit();
    linter.lint();
    try testing.expectEqual(0, linter.diagnosticCount(.Z025));
}

test "Z025: allow catch switch mapping to a different error" {
    var linter: Linter = .init(testing.allocator,
        \\fn foo() !u32 {
        \\    const a = bar() catch |err| switch (err) {
        \\        error.Foo => return error.Other,
        \\        error.Bar => return error.Bar,
        \\    };
        \\    return a;
        \\}
    , "test.zig", null);
    defer linter.deinit();
    linter.lint();
    try testing.expectEqual(0, linter.diagnosticCount(.Z025));
}

test "Z025: allow catch switch with side effects" {
    var linter: Linter = .init(testing.allocator,
        \\fn foo() !u32 {
        \\    const a = bar() catch |err| switch (err) {
        \\        error.Foo => {
        \\            log.err("failed: {}", .{err});
        \\            return error.Foo;
        \\        },
        \\        error.Bar => return error.Bar,
        \\    };
        \\    return a;
        \\}
    , "test.zig", null);
    defer linter.deinit();
    linter.lint();
    try testing.expectEqual(0, linter.diagnosticCount(.Z025));
}

test "Z025: allow catch switch with one arm returning another error" {
    var linter: Linter = .init(testing.allocator,
        \\fn foo() !u32 {
        \\    const a = bar() catch |err| switch (err) {
        \\        error.Foo => return error.Foo,
        \\        else => return error.Other,
        \\    };
        \\    return a;
        \\}
    , "test.zig", null);
    defer linter.deinit();
    linter.lint();
    try testing.expectEqual(0, linter.diagnosticCount(.Z025));
}

test "Z025: allow catch switch on a different value" {
    var linter: Linter = .init(testing.allocator,
        \\fn foo() !u32 {
        \\    const a = bar() catch |err| switch (baz()) {
        \\        error.Foo => return error.Foo,
        \\        error.Bar => return error.Bar,
        \\    };
        \\    return a;
        \\}
    , "test.zig", null);
    defer linter.deinit();
    linter.lint();
    try testing.expectEqual(0, linter.diagnosticCount(.Z025));
}

test "Z026: detect empty catch block" {
    var linter: Linter = .init(testing.allocator,
        \\fn foo() void {
        \\    bar() catch {};
        \\}
    , "test.zig", null);
    defer linter.deinit();
    linter.lint();
    var found = false;
    for (linter.diagnostics.items) |d| {
        if (d.rule == rules.Rule.Z026) found = true;
    }
    try testing.expect(found);
}

test "Z026: detect empty catch with payload" {
    var linter: Linter = .init(testing.allocator,
        \\fn foo() void {
        \\    bar() catch |_| {};
        \\}
    , "test.zig", null);
    defer linter.deinit();
    linter.lint();
    var found = false;
    for (linter.diagnostics.items) |d| {
        if (d.rule == rules.Rule.Z026) found = true;
    }
    try testing.expect(found);
}

test "Z026: allow catch in defer" {
    var linter: Linter = .init(testing.allocator,
        \\fn foo() void {
        \\    defer writer.flush() catch {};
        \\}
    , "test.zig", null);
    defer linter.deinit();
    linter.lint();
    for (linter.diagnostics.items) |d| {
        if (d.rule == rules.Rule.Z026) {
            try testing.expect(false);
        }
    }
}

test "parent map: every argument of a wide call has the call as its parent" {
    var linter: Linter = .init(testing.allocator,
        \\fn f() void {
        \\    g(1, 2, 3, 4, 5, 6, 7, 8, 9, 10);
        \\}
    , "test.zig", null);
    defer linter.deinit();
    linter.lint();

    var call: ?Ast.Node.Index = null;
    for (0..linter.tree.nodes.len) |i| {
        const candidate: Ast.Node.Index = @fromBackingInt(@intCast(i));
        switch (linter.tree.nodeTag(candidate)) {
            .call, .call_comma => call = candidate,
            else => {},
        }
    }
    const call_node = call orelse return error.NoCallInSource;

    var buf: [1]Ast.Node.Index = undefined;
    const full = linter.tree.fullCall(&buf, call_node).?;
    try testing.expectEqual(@as(usize, 10), full.ast.params.len);

    // The ninth and tenth arguments used to be dropped: ChildList held eight
    // and refused the rest without saying so.
    for (full.ast.params) |param| {
        try testing.expectEqual(call_node, linter.parent_map[@backingInt(param)].unwrap().?);
    }
}

test "Z026: allow catch in errdefer" {
    var linter: Linter = .init(testing.allocator,
        \\fn foo() void {
        \\    errdefer writer.flush() catch {};
        \\}
    , "test.zig", null);
    defer linter.deinit();
    linter.lint();
    for (linter.diagnostics.items) |d| {
        if (d.rule == rules.Rule.Z026) {
            try testing.expect(false);
        }
    }
}

test "Z026: allow non-empty catch" {
    var linter: Linter = .init(testing.allocator,
        \\fn foo() void {
        \\    bar() catch |err| {
        \\        log.err("{}", .{err});
        \\    };
        \\}
    , "test.zig", null);
    defer linter.deinit();
    linter.lint();
    for (linter.diagnostics.items) |d| {
        if (d.rule == rules.Rule.Z026) {
            try testing.expect(false);
        }
    }
}

test "Z026: allow catch with @panic" {
    var linter: Linter = .init(testing.allocator,
        \\fn foo() void {
        \\    bar() catch |err| {
        \\        @panic("unexpected");
        \\    };
        \\}
    , "test.zig", null);
    defer linter.deinit();
    linter.lint();
    try testing.expectEqual(0, linter.diagnosticCount(.Z026));
}

test "Z026: allow catch with unreachable" {
    var linter: Linter = .init(testing.allocator,
        \\fn foo() void {
        \\    bar() catch |err| {
        \\        unreachable;
        \\    };
        \\}
    , "test.zig", null);
    defer linter.deinit();
    linter.lint();
    try testing.expectEqual(0, linter.diagnosticCount(.Z026));
}

test "Z026: no false positive on clean code" {
    var linter: Linter = .init(testing.allocator,
        \\fn foo() void {
        \\    try bar();
        \\}
    , "test.zig", null);
    defer linter.deinit();
    linter.lint();
    try testing.expectEqual(0, linter.diagnosticCount(.Z026));
}

test "Z026: detect multiple empty catches" {
    var linter: Linter = .init(testing.allocator,
        \\fn foo() void {
        \\    bar() catch {};
        \\    baz() catch {};
        \\}
    , "test.zig", null);
    defer linter.deinit();
    linter.lint();
    try testing.expectEqual(2, linter.diagnosticCount(.Z026));
}

test "Z027: flag instance accessing const" {
    const source =
        \\const Foo = struct {
        \\    field: u32,
        \\    const bar = 42;
        \\};
        \\const instance: Foo = .{ .field = 0 };
        \\pub fn main() void {
        \\    _ = instance.bar;
        \\}
    ;

    var tmp_dir = testing.tmpDir(.{});
    defer tmp_dir.cleanup();

    try tmp_dir.dir.writeFile(testing.io, .{ .sub_path = "test.zig", .data = source });
    const path = try tmp_dir.dir.realPathFileAlloc(testing.io, "test.zig", testing.allocator);
    defer testing.allocator.free(path);

    var graph: ModuleGraph = try .init(testing.allocator, testing.io, path, null);
    defer graph.deinit();

    var resolver: TypeResolver = .init(testing.allocator, &graph);
    defer resolver.deinit();

    var linter: Linter = .initWithSemantics(testing.allocator, source, path, &resolver, path, null);
    defer linter.deinit();

    linter.lint();

    var found = false;
    for (linter.diagnostics.items) |d| {
        if (d.rule == rules.Rule.Z027) {
            found = true;
            break;
        }
    }
    try testing.expect(found);
}

test "Z027: flag instance accessing static fn" {
    const source =
        \\const Foo = struct {
        \\    field: u32,
        \\    fn staticFn() void {}
        \\};
        \\const instance: Foo = .{ .field = 0 };
        \\pub fn main() void {
        \\    instance.staticFn();
        \\}
    ;

    var tmp_dir = testing.tmpDir(.{});
    defer tmp_dir.cleanup();

    try tmp_dir.dir.writeFile(testing.io, .{ .sub_path = "test.zig", .data = source });
    const path = try tmp_dir.dir.realPathFileAlloc(testing.io, "test.zig", testing.allocator);
    defer testing.allocator.free(path);

    var graph: ModuleGraph = try .init(testing.allocator, testing.io, path, null);
    defer graph.deinit();

    var resolver: TypeResolver = .init(testing.allocator, &graph);
    defer resolver.deinit();

    var linter: Linter = .initWithSemantics(testing.allocator, source, path, &resolver, path, null);
    defer linter.deinit();

    linter.lint();

    var found = false;
    for (linter.diagnostics.items) |d| {
        if (d.rule == rules.Rule.Z027) {
            found = true;
            break;
        }
    }
    try testing.expect(found);
}

test "Z027: allow instance method call" {
    const source =
        \\const Foo = struct {
        \\    field: u32,
        \\    fn getField(self: *@This()) u32 {
        \\        return self.field;
        \\    }
        \\};
        \\const instance: Foo = .{ .field = 0 };
        \\pub fn main() void {
        \\    _ = instance.getField();
        \\}
    ;

    var tmp_dir = testing.tmpDir(.{});
    defer tmp_dir.cleanup();

    try tmp_dir.dir.writeFile(testing.io, .{ .sub_path = "test.zig", .data = source });
    const path = try tmp_dir.dir.realPathFileAlloc(testing.io, "test.zig", testing.allocator);
    defer testing.allocator.free(path);

    var graph: ModuleGraph = try .init(testing.allocator, testing.io, path, null);
    defer graph.deinit();

    var resolver: TypeResolver = .init(testing.allocator, &graph);
    defer resolver.deinit();

    var linter: Linter = .initWithSemantics(testing.allocator, source, path, &resolver, path, null);
    defer linter.deinit();

    linter.lint();

    for (linter.diagnostics.items) |d| {
        if (d.rule == rules.Rule.Z027) {
            try testing.expect(false);
        }
    }
}

test "Z027: allow field access" {
    const source =
        \\const Foo = struct {
        \\    field: u32,
        \\};
        \\const instance: Foo = .{ .field = 0 };
        \\pub fn main() void {
        \\    _ = instance.field;
        \\}
    ;

    var tmp_dir = testing.tmpDir(.{});
    defer tmp_dir.cleanup();

    try tmp_dir.dir.writeFile(testing.io, .{ .sub_path = "test.zig", .data = source });
    const path = try tmp_dir.dir.realPathFileAlloc(testing.io, "test.zig", testing.allocator);
    defer testing.allocator.free(path);

    var graph: ModuleGraph = try .init(testing.allocator, testing.io, path, null);
    defer graph.deinit();

    var resolver: TypeResolver = .init(testing.allocator, &graph);
    defer resolver.deinit();

    var linter: Linter = .initWithSemantics(testing.allocator, source, path, &resolver, path, null);
    defer linter.deinit();

    linter.lint();

    for (linter.diagnostics.items) |d| {
        if (d.rule == rules.Rule.Z027) {
            try testing.expect(false);
        }
    }
}

test "Z027: allow type-level access" {
    const source =
        \\const Foo = struct {
        \\    field: u32,
        \\    const bar = 42;
        \\};
        \\pub fn main() void {
        \\    _ = Foo.bar;
        \\}
    ;

    var tmp_dir = testing.tmpDir(.{});
    defer tmp_dir.cleanup();

    try tmp_dir.dir.writeFile(testing.io, .{ .sub_path = "test.zig", .data = source });
    const path = try tmp_dir.dir.realPathFileAlloc(testing.io, "test.zig", testing.allocator);
    defer testing.allocator.free(path);

    var graph: ModuleGraph = try .init(testing.allocator, testing.io, path, null);
    defer graph.deinit();

    var resolver: TypeResolver = .init(testing.allocator, &graph);
    defer resolver.deinit();

    var linter: Linter = .initWithSemantics(testing.allocator, source, path, &resolver, path, null);
    defer linter.deinit();

    linter.lint();

    for (linter.diagnostics.items) |d| {
        if (d.rule == rules.Rule.Z027) {
            try testing.expect(false);
        }
    }
}

test "Z027: no warning without semantic context" {
    var linter: Linter = .init(testing.allocator,
        \\const Foo = struct {
        \\    const bar = 42;
        \\};
        \\const instance: Foo = .{};
        \\pub fn main() void {
        \\    _ = instance.bar;
        \\}
    , "test.zig", null);
    defer linter.deinit();
    linter.lint();
    for (linter.diagnostics.items) |d| {
        if (d.rule == rules.Rule.Z027) {
            try testing.expect(false);
        }
    }
}

test "Z027: allow method with Self receiver" {
    const source =
        \\const Foo = struct {
        \\    const Self = @This();
        \\    field: u32,
        \\    fn getField(self: *Self) u32 {
        \\        return self.field;
        \\    }
        \\};
        \\const instance: Foo = .{ .field = 0 };
        \\pub fn main() void {
        \\    _ = instance.getField();
        \\}
    ;

    var tmp_dir = testing.tmpDir(.{});
    defer tmp_dir.cleanup();

    try tmp_dir.dir.writeFile(testing.io, .{ .sub_path = "test.zig", .data = source });
    const path = try tmp_dir.dir.realPathFileAlloc(testing.io, "test.zig", testing.allocator);
    defer testing.allocator.free(path);

    var graph: ModuleGraph = try .init(testing.allocator, testing.io, path, null);
    defer graph.deinit();

    var resolver: TypeResolver = .init(testing.allocator, &graph);
    defer resolver.deinit();

    var linter: Linter = .initWithSemantics(testing.allocator, source, path, &resolver, path, null);
    defer linter.deinit();

    linter.lint();

    for (linter.diagnostics.items) |d| {
        if (d.rule == rules.Rule.Z027) {
            try testing.expect(false);
        }
    }
}

test "Z027: allow method with named type receiver" {
    const source =
        \\const Foo = struct {
        \\    field: u32,
        \\    fn getField(self: *Foo) u32 {
        \\        return self.field;
        \\    }
        \\};
        \\const instance: Foo = .{ .field = 0 };
        \\pub fn main() void {
        \\    _ = instance.getField();
        \\}
    ;

    var tmp_dir = testing.tmpDir(.{});
    defer tmp_dir.cleanup();

    try tmp_dir.dir.writeFile(testing.io, .{ .sub_path = "test.zig", .data = source });
    const path = try tmp_dir.dir.realPathFileAlloc(testing.io, "test.zig", testing.allocator);
    defer testing.allocator.free(path);

    var graph: ModuleGraph = try .init(testing.allocator, testing.io, path, null);
    defer graph.deinit();

    var resolver: TypeResolver = .init(testing.allocator, &graph);
    defer resolver.deinit();

    var linter: Linter = .initWithSemantics(testing.allocator, source, path, &resolver, path, null);
    defer linter.deinit();

    linter.lint();

    for (linter.diagnostics.items) |d| {
        if (d.rule == rules.Rule.Z027) {
            try testing.expect(false);
        }
    }
}

test "Z029: detect redundant @as in call arg" {
    var linter: Linter = .init(testing.allocator,
        \\fn foo(x: u32) void {
        \\    _ = x;
        \\}
        \\pub fn main() void {
        \\    foo(@as(u32, 1));
        \\}
    , "test.zig", null);
    defer linter.deinit();
    linter.lint();
    try testing.expectEqual(1, linter.diagnosticCount(.Z029));
}

test "Z029: allow @as with different type in call arg" {
    var linter: Linter = .init(testing.allocator,
        \\fn foo(x: u32) void {
        \\    _ = x;
        \\}
        \\pub fn main() void {
        \\    foo(@as(u16, 1));
        \\}
    , "test.zig", null);
    defer linter.deinit();
    linter.lint();
    try testing.expectEqual(0, linter.diagnosticCount(.Z029));
}

test "Z029: detect redundant @as in array init" {
    var linter: Linter = .init(testing.allocator,
        \\pub fn main() void {
        \\    const xs = [_]u32{@as(u32, 1)};
        \\    _ = xs;
        \\}
    , "test.zig", null);
    defer linter.deinit();
    linter.lint();
    try testing.expectEqual(1, linter.diagnosticCount(.Z029));
}

test "Z029: allow @as with different type in array init" {
    var linter: Linter = .init(testing.allocator,
        \\pub fn main() void {
        \\    const xs = [_]u32{@as(u16, 1)};
        \\    _ = xs;
        \\}
    , "test.zig", null);
    defer linter.deinit();
    linter.lint();
    try testing.expectEqual(0, linter.diagnosticCount(.Z029));
}

test "Z029: detect redundant @as in method call arg" {
    const source =
        \\const MyType = struct {
        \\    value: u32,
        \\    pub fn setValue(self: *@This(), v: u32) void {
        \\        self.value = v;
        \\    }
        \\};
        \\const instance: MyType = .{ .value = 0 };
        \\pub fn main() void {
        \\    instance.setValue(@as(u32, 42));
        \\}
    ;

    var tmp_dir = testing.tmpDir(.{});
    defer tmp_dir.cleanup();

    try tmp_dir.dir.writeFile(testing.io, .{ .sub_path = "test.zig", .data = source });
    const path = try tmp_dir.dir.realPathFileAlloc(testing.io, "test.zig", testing.allocator);
    defer testing.allocator.free(path);

    var graph: ModuleGraph = try .init(testing.allocator, testing.io, path, null);
    defer graph.deinit();

    var resolver: TypeResolver = .init(testing.allocator, &graph);
    defer resolver.deinit();

    var linter: Linter = .initWithSemantics(testing.allocator, source, path, &resolver, path, null);
    defer linter.deinit();

    linter.lint();

    try testing.expectEqual(1, linter.diagnosticCount(.Z029));
}

test "Z029: multiple args with redundant @as" {
    var linter: Linter = .init(testing.allocator,
        \\fn bar(a: u32, b: u32) void {
        \\    _ = a;
        \\    _ = b;
        \\}
        \\pub fn main() void {
        \\    bar(@as(u32, 1), @as(u32, 2));
        \\}
    , "test.zig", null);
    defer linter.deinit();
    linter.lint();
    try testing.expectEqual(2, linter.diagnosticCount(.Z029));
}

test "Z029: detect redundant @as in struct field init" {
    var linter: Linter = .init(testing.allocator,
        \\const Foo = struct {
        \\    x: u32,
        \\    y: u32,
        \\};
        \\pub fn main() void {
        \\    const f: Foo = .{ .x = @as(u32, 1), .y = 2 };
        \\    _ = f;
        \\}
    , "test.zig", null);
    defer linter.deinit();
    linter.lint();
    try testing.expectEqual(1, linter.diagnosticCount(.Z029));
}

test "Z029: allow @as with different type in struct field init" {
    var linter: Linter = .init(testing.allocator,
        \\const Foo = struct {
        \\    x: u32,
        \\};
        \\pub fn main() void {
        \\    const f: Foo = .{ .x = @as(u16, 1) };
        \\    _ = f;
        \\}
    , "test.zig", null);
    defer linter.deinit();
    linter.lint();
    try testing.expectEqual(0, linter.diagnosticCount(.Z029));
}

test "Z029: detect redundant @as in explicit struct init" {
    var linter: Linter = .init(testing.allocator,
        \\const Foo = struct {
        \\    x: u32,
        \\};
        \\pub fn main() void {
        \\    const f = Foo{ .x = @as(u32, 1) };
        \\    _ = f;
        \\}
    , "test.zig", null);
    defer linter.deinit();
    linter.lint();
    try testing.expectEqual(1, linter.diagnosticCount(.Z029));
}

test "Z029: no false positive on clean call args" {
    var linter: Linter = .init(testing.allocator,
        \\fn foo(x: u32) void {
        \\    _ = x;
        \\}
        \\pub fn main() void {
        \\    foo(42);
        \\}
    , "test.zig", null);
    defer linter.deinit();
    linter.lint();
    try testing.expectEqual(0, linter.diagnosticCount(.Z029));
}

test "Z029: skip unresolvable function call" {
    var linter: Linter = .init(testing.allocator,
        \\pub fn main() void {
        \\    unknown_fn(@as(u32, 1));
        \\}
    , "test.zig", null);
    defer linter.deinit();
    linter.lint();
    try testing.expectEqual(0, linter.diagnosticCount(.Z029));
}

test "Z029: skip call with anytype param" {
    var linter: Linter = .init(testing.allocator,
        \\fn foo(x: anytype) void {
        \\    _ = x;
        \\}
        \\pub fn main() void {
        \\    foo(@as(u32, 1));
        \\}
    , "test.zig", null);
    defer linter.deinit();
    linter.lint();
    try testing.expectEqual(0, linter.diagnosticCount(.Z029));
}

test "Z029: detect multiple redundant @as in array init" {
    var linter: Linter = .init(testing.allocator,
        \\pub fn main() void {
        \\    const xs = [_]u32{ @as(u32, 1), @as(u32, 2), 3 };
        \\    _ = xs;
        \\}
    , "test.zig", null);
    defer linter.deinit();
    linter.lint();
    try testing.expectEqual(2, linter.diagnosticCount(.Z029));
}

test "Z029: skip array init without type annotation" {
    var linter: Linter = .init(testing.allocator,
        \\pub fn main() void {
        \\    const xs = .{ @as(u32, 1), @as(u32, 2) };
        \\    _ = xs;
        \\}
    , "test.zig", null);
    defer linter.deinit();
    linter.lint();
    try testing.expectEqual(0, linter.diagnosticCount(.Z029));
}

test "Z029: detect in sized array init" {
    var linter: Linter = .init(testing.allocator,
        \\pub fn main() void {
        \\    const xs = [2]u32{ @as(u32, 1), @as(u32, 2) };
        \\    _ = xs;
        \\}
    , "test.zig", null);
    defer linter.deinit();
    linter.lint();
    try testing.expectEqual(2, linter.diagnosticCount(.Z029));
}

test "Z029: skip struct init without known type" {
    var linter: Linter = .init(testing.allocator,
        \\pub fn main() void {
        \\    const f = .{ .x = @as(u32, 1) };
        \\    _ = f;
        \\}
    , "test.zig", null);
    defer linter.deinit();
    linter.lint();
    try testing.expectEqual(0, linter.diagnosticCount(.Z029));
}

test "Z029: detect multiple redundant @as in struct fields" {
    var linter: Linter = .init(testing.allocator,
        \\const Foo = struct {
        \\    x: u32,
        \\    y: u32,
        \\};
        \\pub fn main() void {
        \\    const f: Foo = .{ .x = @as(u32, 1), .y = @as(u32, 2) };
        \\    _ = f;
        \\}
    , "test.zig", null);
    defer linter.deinit();
    linter.lint();
    try testing.expectEqual(2, linter.diagnosticCount(.Z029));
}

test "Z029: skip struct field with unknown type in container" {
    var linter: Linter = .init(testing.allocator,
        \\pub fn main() void {
        \\    const f: UnknownType = .{ .x = @as(u32, 1) };
        \\    _ = f;
        \\}
    , "test.zig", null);
    defer linter.deinit();
    linter.lint();
    try testing.expectEqual(0, linter.diagnosticCount(.Z029));
}

test "Z029: mixed match and mismatch in call args" {
    var linter: Linter = .init(testing.allocator,
        \\fn foo(a: u32, b: u16) void {
        \\    _ = a;
        \\    _ = b;
        \\}
        \\pub fn main() void {
        \\    foo(@as(u32, 1), @as(u32, 2));
        \\}
    , "test.zig", null);
    defer linter.deinit();
    linter.lint();
    try testing.expectEqual(1, linter.diagnosticCount(.Z029));
}

test "Z028: inline import in switch" {
    var linter: Linter = .init(testing.allocator,
        \\const builtin = @import("builtin");
        \\const Backend = switch (builtin.os.tag) {
        \\    .linux => @import("linux.zig"),
        \\    .macos => @import("macos.zig"),
        \\    else => @compileError("unsupported"),
        \\};
    , "test.zig", null);
    defer linter.deinit();
    linter.lint();
    try testing.expectEqual(2, linter.diagnosticCount(.Z028));
}

test "Z028: inline import in function call" {
    var linter: Linter = .init(testing.allocator,
        \\fn foo(x: anytype) void {
        \\    _ = x;
        \\}
        \\pub fn main() void {
        \\    foo(@import("bar.zig").baz);
        \\}
    , "test.zig", null);
    defer linter.deinit();
    linter.lint();
    try testing.expectEqual(1, linter.diagnosticCount(.Z028));
}

test "Z028: allow top-level const import" {
    var linter: Linter = .init(testing.allocator,
        \\const std = @import("std");
        \\const other = @import("other.zig");
    , "test.zig", null);
    defer linter.deinit();
    linter.lint();
    try testing.expectEqual(0, linter.diagnosticCount(.Z028));
}

test "Z028: disallow import inside function" {
    var linter: Linter = .init(testing.allocator,
        \\pub fn main() void {
        \\    const std = @import("std");
        \\    _ = std;
        \\}
    , "test.zig", null);
    defer linter.deinit();
    linter.lint();
    try testing.expectEqual(1, linter.diagnosticCount(.Z028));
}

test "Z028: allow discard import for pulling in tests" {
    var linter: Linter = .init(testing.allocator,
        \\test {
        \\    _ = @import("other.zig");
        \\}
    , "test.zig", null);
    defer linter.deinit();
    linter.lint();
    try testing.expectEqual(0, linter.diagnosticCount(.Z028));
}

test "Z028: disallow discard import in function" {
    var linter: Linter = .init(testing.allocator,
        \\fn load() void {
        \\    _ = @import("other.zig");
        \\}
    , "test.zig", null);
    defer linter.deinit();
    linter.lint();
    try testing.expectEqual(1, linter.diagnosticCount(.Z028));
}

test "Z028: allow const import in test block" {
    var linter: Linter = .init(testing.allocator,
        \\test "example" {
        \\    const testing = @import("testing.zig");
        \\    testing.check();
        \\}
    , "test.zig", null);
    defer linter.deinit();
    linter.lint();
    try testing.expectEqual(0, linter.diagnosticCount(.Z028));
}

test "Z028: allow field access on import" {
    var linter: Linter = .init(testing.allocator,
        \\const Rule = @import("rules.zig").Rule;
    , "test.zig", null);
    defer linter.deinit();
    linter.lint();
    try testing.expectEqual(0, linter.diagnosticCount(.Z028));
}

test "Z028: allow chained call on import" {
    // `@import("log.zig").scoped(.mod)` — the std.log-style scoped logger
    // idiom with a project-local module. The import still lands in a
    // top-level const, so it is not inline.
    var linter: Linter = .init(testing.allocator,
        \\const log = @import("log.zig").scoped(.my_module);
    , "test.zig", null);
    defer linter.deinit();
    linter.lint();
    try testing.expectEqual(0, linter.diagnosticCount(.Z028));
}

test "Z028: import as call argument is still inline" {
    // The import chain is an *argument* of foo, not the callee —
    // it must stay flagged even though a call sits in the parent chain.
    var linter: Linter = .init(testing.allocator,
        \\const z = foo(@import("bar.zig").baz);
    , "test.zig", null);
    defer linter.deinit();
    linter.lint();
    try testing.expectEqual(1, linter.diagnosticCount(.Z028));
}

test "Z028: chained call on import inside function is still inline" {
    var linter: Linter = .init(testing.allocator,
        \\pub fn main() void {
        \\    const log = @import("log.zig").scoped(.my_module);
        \\    _ = log;
        \\}
    , "test.zig", null);
    defer linter.deinit();
    linter.lint();
    try testing.expectEqual(1, linter.diagnosticCount(.Z028));
}

test "Z030: detect missing self.* = undefined in deinit" {
    var linter: Linter = .init(testing.allocator,
        \\const Foo = struct {
        \\    a: u32,
        \\    fn deinit(self: *Foo) void {
        \\        _ = self;
        \\    }
        \\};
    , "test.zig", null);
    defer linter.deinit();
    linter.lint();
    try testing.expectEqual(1, linter.diagnosticCount(.Z030));
}

test "Z030: allow deinit with self.* = undefined at end" {
    var linter: Linter = .init(testing.allocator,
        \\const Foo = struct {
        \\    a: u32,
        \\    fn deinit(self: *Foo) void {
        \\        self.a = 0;
        \\        self.* = undefined;
        \\    }
        \\};
    , "test.zig", null);
    defer linter.deinit();
    linter.lint();
    try testing.expectEqual(0, linter.diagnosticCount(.Z030));
}

test "Z030: allow deinit that destroys self" {
    var linter: Linter = .init(testing.allocator,
        \\const Foo = struct {
        \\    fn deinit(self: *Foo, allocator: Allocator) void {
        \\        allocator.destroy(self);
        \\    }
        \\};
    , "test.zig", null);
    defer linter.deinit();
    linter.lint();
    try testing.expectEqual(0, linter.diagnosticCount(.Z030));
}

test "Z030: allow invalidation before destroying self" {
    var linter: Linter = .init(testing.allocator,
        \\const Foo = struct {
        \\    fn deinit(self: *Foo, allocator: Allocator) void {
        \\        self.* = undefined;
        \\        allocator.destroy(self);
        \\    }
        \\};
    , "test.zig", null);
    defer linter.deinit();
    linter.lint();
    try testing.expectEqual(0, linter.diagnosticCount(.Z030));
}

test "Z030: reject invalidation after destroying self" {
    var linter: Linter = .init(testing.allocator,
        \\const Foo = struct {
        \\    fn deinit(self: *Foo, allocator: Allocator) void {
        \\        allocator.destroy(self);
        \\        self.* = undefined;
        \\    }
        \\};
    , "test.zig", null);
    defer linter.deinit();
    linter.lint();
    try testing.expectEqual(1, linter.diagnosticCount(.Z030));
}

test "Z030: reject deferred invalidation when destroying self" {
    var linter: Linter = .init(testing.allocator,
        \\const Foo = struct {
        \\    fn deinit(self: *Foo, allocator: Allocator) void {
        \\        defer self.* = undefined;
        \\        allocator.destroy(self);
        \\    }
        \\};
    , "test.zig", null);
    defer linter.deinit();
    linter.lint();
    try testing.expectEqual(1, linter.diagnosticCount(.Z030));
}

test "Z030: reject deferred invalidation when statements follow self destruction" {
    var linter: Linter = .init(testing.allocator,
        \\const Foo = struct {
        \\    fn deinit(self: *Foo, allocator: Allocator) void {
        \\        defer self.* = undefined;
        \\        allocator.destroy(self);
        \\        cleanup();
        \\    }
        \\};
    , "test.zig", null);
    defer linter.deinit();
    linter.lint();
    try testing.expectEqual(1, linter.diagnosticCount(.Z030));
}

test "Z030: reject deferred invalidation with self destruction in nested branch" {
    var linter: Linter = .init(testing.allocator,
        \\const Foo = struct {
        \\    fn deinit(self: *Foo, allocator: Allocator, condition: bool) void {
        \\        if (condition) {
        \\            defer self.* = undefined;
        \\            allocator.destroy(self);
        \\            return;
        \\        }
        \\        allocator.destroy(self);
        \\    }
        \\};
    , "test.zig", null);
    defer linter.deinit();
    linter.lint();
    try testing.expectEqual(1, linter.diagnosticCount(.Z030));
}

test "Z030: reject invalidation after conditional self destruction" {
    var linter: Linter = .init(testing.allocator,
        \\const Foo = struct {
        \\    fn deinit(self: *Foo, allocator: Allocator, condition: bool) void {
        \\        if (condition) allocator.destroy(self);
        \\        self.* = undefined;
        \\    }
        \\};
    , "test.zig", null);
    defer linter.deinit();
    linter.lint();
    try testing.expectEqual(1, linter.diagnosticCount(.Z030));
}

test "Z030: allow return after branch destroys self" {
    var linter: Linter = .init(testing.allocator,
        \\const Foo = struct {
        \\    fn deinit(self: *Foo, allocator: Allocator, condition: bool) void {
        \\        if (condition) {
        \\            allocator.destroy(self);
        \\            return;
        \\        }
        \\        allocator.destroy(self);
        \\    }
        \\};
    , "test.zig", null);
    defer linter.deinit();
    linter.lint();
    try testing.expectEqual(0, linter.diagnosticCount(.Z030));
}

test "Z030: allow deinit with defer self.* = undefined" {
    var linter: Linter = .init(testing.allocator,
        \\const Foo = struct {
        \\    a: u32,
        \\    fn deinit(self: *Foo) void {
        \\        defer self.* = undefined;
        \\        cleanup();
        \\    }
        \\};
    , "test.zig", null);
    defer linter.deinit();
    linter.lint();
    try testing.expectEqual(0, linter.diagnosticCount(.Z030));
}

test "Z030: detect early return without defer" {
    var linter: Linter = .init(testing.allocator,
        \\const Foo = struct {
        \\    a: u32,
        \\    fn deinit(self: *Foo) void {
        \\        if (self.a == 0) return;
        \\        self.* = undefined;
        \\    }
        \\};
    , "test.zig", null);
    defer linter.deinit();
    linter.lint();
    try testing.expectEqual(1, linter.diagnosticCount(.Z030));
}

test "Z030: allow early return with defer" {
    var linter: Linter = .init(testing.allocator,
        \\const Foo = struct {
        \\    a: u32,
        \\    fn deinit(self: *Foo) void {
        \\        defer self.* = undefined;
        \\        if (self.a == 0) return;
        \\        cleanup();
        \\    }
        \\};
    , "test.zig", null);
    defer linter.deinit();
    linter.lint();
    try testing.expectEqual(0, linter.diagnosticCount(.Z030));
}

test "Z030: allow early return after branch invalidation" {
    var linter: Linter = .init(testing.allocator,
        \\const Foo = struct {
        \\    a: u32,
        \\    fn deinit(self: *Foo) void {
        \\        if (self.a == 0) {
        \\            self.* = undefined;
        \\            return;
        \\        }
        \\        self.* = undefined;
        \\    }
        \\};
    , "test.zig", null);
    defer linter.deinit();
    linter.lint();
    try testing.expectEqual(0, linter.diagnosticCount(.Z030));
}

test "Z030: skip non-pointer receiver deinit" {
    var linter: Linter = .init(testing.allocator,
        \\const Foo = struct {
        \\    a: u32,
        \\    fn deinit(self: Foo) void {
        \\        _ = self;
        \\    }
        \\};
    , "test.zig", null);
    defer linter.deinit();
    linter.lint();
    try testing.expectEqual(0, linter.diagnosticCount(.Z030));
}

test "Z030: skip non-deinit functions" {
    var linter: Linter = .init(testing.allocator,
        \\const Foo = struct {
        \\    a: u32,
        \\    fn close(self: *Foo) void {
        \\        _ = self;
        \\    }
        \\};
    , "test.zig", null);
    defer linter.deinit();
    linter.lint();
    try testing.expectEqual(0, linter.diagnosticCount(.Z030));
}

test "Z030: handle different self parameter names" {
    var linter: Linter = .init(testing.allocator,
        \\const Foo = struct {
        \\    a: u32,
        \\    fn deinit(s: *Foo) void {
        \\        s.* = undefined;
        \\    }
        \\};
    , "test.zig", null);
    defer linter.deinit();
    linter.lint();
    try testing.expectEqual(0, linter.diagnosticCount(.Z030));
}

test "Z030: diagnostic uses receiver parameter name" {
    var linter: Linter = .init(testing.allocator,
        \\const Foo = struct {
        \\    fn deinit(value: *Foo) void { _ = value; }
        \\};
    , "test.zig", null);
    defer linter.deinit();
    linter.lint();
    try testing.expectEqual(1, linter.diagnosticCount(.Z030));
    for (linter.diagnostics.items) |diagnostic| {
        if (diagnostic.rule == .Z030) {
            try testing.expectEqualStrings("value\x00", diagnostic.context);
        }
    }
}

test "Z031: detect underscore prefix in function" {
    var linter: Linter = .init(testing.allocator, "fn _privateFunc() void {}", "test.zig", null);
    defer linter.deinit();
    linter.lint();
    try testing.expectEqual(1, linter.diagnosticCount(.Z031));
}

test "Z031: detect underscore prefix in variable" {
    var linter: Linter = .init(
        testing.allocator,
        "const _privateVar: u32 = undefined;",
        "test.zig",
        null,
    );
    defer linter.deinit();
    linter.lint();
    try testing.expectEqual(1, linter.diagnosticCount(.Z031));
}

test "Z031: allow single underscore discard" {
    var linter: Linter = .init(testing.allocator, "const _ = 42;", "test.zig", null);
    defer linter.deinit();
    linter.lint();
    try testing.expectEqual(0, linter.diagnosticCount(.Z031));
}

test "Z031: allow double underscore prefix" {
    var linter: Linter = .init(testing.allocator, "const __builtin = 42;", "test.zig", null);
    defer linter.deinit();
    linter.lint();
    try testing.expectEqual(0, linter.diagnosticCount(.Z031));
}

test "Z031: allow normal names" {
    var linter: Linter = .init(testing.allocator, "fn myFunc() void {}", "test.zig", null);
    defer linter.deinit();
    linter.lint();
    try testing.expectEqual(0, linter.diagnosticCount(.Z031));
}

test "Z032: detect XMLParser" {
    var linter: Linter = .init(testing.allocator, "const XMLParser = struct {};", "test.zig", null);
    defer linter.deinit();
    linter.lint();
    try testing.expectEqual(1, linter.diagnosticCount(.Z032));
}

test "Z032: detect HTTPSConnection" {
    var linter: Linter = .init(
        testing.allocator,
        "const HTTPSConnection = struct {};",
        "test.zig",
        null,
    );
    defer linter.deinit();
    linter.lint();
    try testing.expectEqual(1, linter.diagnosticCount(.Z032));
}

test "Z032: detect function with acronym" {
    var linter: Linter = .init(testing.allocator, "fn parseXML() void {}", "test.zig", null);
    defer linter.deinit();
    linter.lint();
    try testing.expectEqual(1, linter.diagnosticCount(.Z032));
}

test "Z032: allow XmlParser" {
    var linter: Linter = .init(testing.allocator, "const XmlParser = struct {};", "test.zig", null);
    defer linter.deinit();
    linter.lint();
    try testing.expectEqual(0, linter.diagnosticCount(.Z032));
}

test "Z032: allow two-letter at start" {
    var linter: Linter = .init(testing.allocator, "const IoError = struct {};", "test.zig", null);
    defer linter.deinit();
    linter.lint();
    try testing.expectEqual(0, linter.diagnosticCount(.Z032));
}

test "Z032: detect IOError" {
    var linter: Linter = .init(testing.allocator, "const IOError = struct {};", "test.zig", null);
    defer linter.deinit();
    linter.lint();
    try testing.expectEqual(1, linter.diagnosticCount(.Z032));
}

test "Z033: disabled by default" {
    var linter: Linter = .init(
        testing.allocator,
        "const DataManager = struct {};",
        "test.zig",
        null,
    );
    defer linter.deinit();
    linter.lint();
    try testing.expectEqual(0, linter.diagnosticCount(.Z033));
}

test "Z033: detect Data when enabled" {
    const config: Config = .{ .rules = .{ .Z033 = .{ .enabled = true } } };
    var linter: Linter = .init(
        testing.allocator,
        "const UserData = struct {};",
        "test.zig",
        &config,
    );
    defer linter.deinit();
    linter.lint();
    try testing.expectEqual(1, linter.diagnosticCount(.Z033));
}

test "Z033: detect Manager when enabled" {
    const config: Config = .{ .rules = .{ .Z033 = .{ .enabled = true } } };
    var linter: Linter = .init(
        testing.allocator,
        "const StateManager = struct {};",
        "test.zig",
        &config,
    );
    defer linter.deinit();
    linter.lint();
    try testing.expectEqual(1, linter.diagnosticCount(.Z033));
}

test "Z033: detect Context when enabled" {
    const config: Config = .{ .rules = .{ .Z033 = .{ .enabled = true } } };
    var linter: Linter = .init(
        testing.allocator,
        "const AppContext = struct {};",
        "test.zig",
        &config,
    );
    defer linter.deinit();
    linter.lint();
    try testing.expectEqual(1, linter.diagnosticCount(.Z033));
}

test "Z033: allow vague words in function names" {
    const config: Config = .{ .rules = .{ .Z033 = .{ .enabled = true } } };
    var linter: Linter = .init(testing.allocator,
        \\fn processData() void {}
        \\fn updateState() void {}
    , "test.zig", &config);
    defer linter.deinit();
    linter.lint();
    try testing.expectEqual(0, linter.diagnosticCount(.Z033));
}

test "Z033: allow normal names when enabled" {
    const config: Config = .{ .rules = .{ .Z033 = .{ .enabled = true } } };
    var linter: Linter = .init(testing.allocator, "const Parser = struct {};", "test.zig", &config);
    defer linter.deinit();
    linter.lint();
    try testing.expectEqual(0, linter.diagnosticCount(.Z033));
}

test "Z034: detect print with literal and empty args" {
    var linter: Linter = .init(testing.allocator,
        \\const std = @import("std");
        \\fn render(writer: *std.Io.Writer) std.Io.Writer.Error!void {
        \\    try writer.print("hello\n", .{});
        \\}
    , "test.zig", null);
    defer linter.deinit();
    linter.lint();
    try testing.expectEqual(1, linter.diagnosticCount(.Z034));
}

test "Z034: detect multiline literal" {
    var linter: Linter = .init(testing.allocator,
        \\const std = @import("std");
        \\fn render(writer: *std.Io.Writer) std.Io.Writer.Error!void {
        \\    try writer.print(
        \\        \\hello
        \\        \\world
        \\    , .{});
        \\}
    , "test.zig", null);
    defer linter.deinit();
    linter.lint();
    try testing.expectEqual(1, linter.diagnosticCount(.Z034));
}

test "Z034: detect escaped braces" {
    var linter: Linter = .init(testing.allocator,
        \\const std = @import("std");
        \\fn render(writer: *std.Io.Writer) std.Io.Writer.Error!void {
        \\    try writer.print("{{}}", .{});
        \\}
    , "test.zig", null);
    defer linter.deinit();
    linter.lint();
    try testing.expectEqual(1, linter.diagnosticCount(.Z034));
}

test "Z034: detect Io alias" {
    var linter: Linter = .init(testing.allocator,
        \\const std = @import("std");
        \\const Io = std.Io;
        \\fn render(writer: *Io.Writer) !void {
        \\    try writer.print("hello", .{});
        \\}
    , "test.zig", null);
    defer linter.deinit();
    linter.lint();
    try testing.expectEqual(1, linter.diagnosticCount(.Z034));
}

test "Z034: detect top-level typed writer" {
    var linter: Linter = .init(testing.allocator,
        \\const std = @import("std");
        \\var out: *std.Io.Writer = undefined;
        \\fn render() !void {
        \\    try out.print("hello", .{});
        \\}
    , "test.zig", null);
    defer linter.deinit();
    linter.lint();
    try testing.expectEqual(1, linter.diagnosticCount(.Z034));
}

test "Z034: detect self.writer field" {
    var linter: Linter = .init(testing.allocator,
        \\const std = @import("std");
        \\const Renderer = struct {
        \\    writer: *std.Io.Writer,
        \\    fn render(self: *Renderer) !void {
        \\        try self.writer.print("hello", .{});
        \\    }
        \\};
    , "test.zig", null);
    defer linter.deinit();
    linter.lint();
    try testing.expectEqual(1, linter.diagnosticCount(.Z034));
}

test "Z034: allow format placeholders" {
    var linter: Linter = .init(testing.allocator,
        \\const std = @import("std");
        \\fn render(writer: *std.Io.Writer) !void {
        \\    try writer.print("{s}", .{"x"});
        \\}
    , "test.zig", null);
    defer linter.deinit();
    linter.lint();
    try testing.expectEqual(0, linter.diagnosticCount(.Z034));
}

test "Z034: allow non-empty args" {
    var linter: Linter = .init(testing.allocator,
        \\const std = @import("std");
        \\fn render(writer: *std.Io.Writer) !void {
        \\    try writer.print("hello", .{1});
        \\}
    , "test.zig", null);
    defer linter.deinit();
    linter.lint();
    try testing.expectEqual(0, linter.diagnosticCount(.Z034));
}

test "Z034: allow writeAll" {
    var linter: Linter = .init(testing.allocator,
        \\const std = @import("std");
        \\fn render(writer: *std.Io.Writer) !void {
        \\    try writer.writeAll("hello");
        \\}
    , "test.zig", null);
    defer linter.deinit();
    linter.lint();
    try testing.expectEqual(0, linter.diagnosticCount(.Z034));
}

test "Z034: allow std.debug.print" {
    var linter: Linter = .init(testing.allocator,
        \\const std = @import("std");
        \\fn render() void {
        \\    std.debug.print("hello", .{});
        \\}
    , "test.zig", null);
    defer linter.deinit();
    linter.lint();
    try testing.expectEqual(0, linter.diagnosticCount(.Z034));
}

test "Z034: allow non-writer print method" {
    var linter: Linter = .init(testing.allocator,
        \\const std = @import("std");
        \\fn render(stringify: *std.json.Stringify) !void {
        \\    try stringify.print("hello", .{});
        \\}
    , "test.zig", null);
    defer linter.deinit();
    linter.lint();
    try testing.expectEqual(0, linter.diagnosticCount(.Z034));
}

test "Z034: allow anytype receiver" {
    var linter: Linter = .init(testing.allocator,
        \\fn render(writer: anytype) !void {
        \\    try writer.print("hello", .{});
        \\}
    , "test.zig", null);
    defer linter.deinit();
    linter.lint();
    try testing.expectEqual(0, linter.diagnosticCount(.Z034));
}

test "Z034: detect call in switch prong" {
    var linter: Linter = .init(testing.allocator,
        \\const std = @import("std");
        \\fn render(writer: *std.Io.Writer, value: u32) !void {
        \\    switch (value) {
        \\        1 => try writer.print("one", .{}),
        \\        else => try writer.print("other", .{}),
        \\    }
        \\}
    , "test.zig", null);
    defer linter.deinit();
    linter.lint();
    try testing.expectEqual(2, linter.diagnosticCount(.Z034));
}

test "Z034: detect annotated local writer" {
    var linter: Linter = .init(testing.allocator,
        \\const std = @import("std");
        \\fn render() !void {
        \\    var writer: *std.Io.Writer = undefined;
        \\    try writer.print("hello", .{});
        \\}
    , "test.zig", null);
    defer linter.deinit();
    linter.lint();
    try testing.expectEqual(1, linter.diagnosticCount(.Z034));
}

test "Z034: detect local writer alias" {
    var linter: Linter = .init(testing.allocator,
        \\const std = @import("std");
        \\fn render() !void {
        \\    const Writer = std.Io.Writer;
        \\    var writer: *Writer = undefined;
        \\    try writer.print("hello", .{});
        \\}
    , "test.zig", null);
    defer linter.deinit();
    linter.lint();
    try testing.expectEqual(1, linter.diagnosticCount(.Z034));
}

test "Z034: alias declared past the eighth statement still resolves" {
    // The block walk used to read its statements through an eight-slot child
    // list, so the alias below was invisible and the rule went quiet.
    var linter: Linter = .init(testing.allocator,
        \\const std = @import("std");
        \\fn render() !void {
        \\    const a0 = 0;
        \\    const a1 = 1;
        \\    const a2 = 2;
        \\    const a3 = 3;
        \\    const a4 = 4;
        \\    const a5 = 5;
        \\    const a6 = 6;
        \\    const a7 = 7;
        \\    const a8 = 8;
        \\    const Writer = std.Io.Writer;
        \\    var writer: *Writer = undefined;
        \\    try writer.print("hello", .{});
        \\}
    , "test.zig", null);
    defer linter.deinit();
    linter.lint();
    try testing.expectEqual(1, linter.diagnosticCount(.Z034));
}

test "Z034: local binding shadows writer alias" {
    var linter: Linter = .init(testing.allocator,
        \\const std = @import("std");
        \\const Writer = std.Io.Writer;
        \\fn render() !void {
        \\    const Writer = struct {};
        \\    var writer: *Writer = undefined;
        \\    try writer.print("hello", .{});
        \\}
    , "test.zig", null);
    defer linter.deinit();
    linter.lint();
    try testing.expectEqual(0, linter.diagnosticCount(.Z034));
}

test "Z036: detect expect(std.mem.startsWith(u8, ...))" {
    var linter: Linter = .init(testing.allocator,
        \\const std = @import("std");
        \\test "startsWith" {
        \\    const actual: []const u8 = "hello";
        \\    try std.testing.expect(std.mem.startsWith(u8, actual, "he"));
        \\}
    , "test.zig", null);
    defer linter.deinit();
    linter.lint();
    try testing.expectEqual(1, linter.diagnosticCount(.Z036));
    try testing.expectEqualStrings("startsWith", linter.diagnostics.items[0].context);
}

test "Z036: detect expect(std.mem.endsWith(u8, ...))" {
    var linter: Linter = .init(testing.allocator,
        \\const std = @import("std");
        \\test "endsWith" {
        \\    const actual: []const u8 = "hello";
        \\    try std.testing.expect(std.mem.endsWith(u8, actual, "lo"));
        \\}
    , "test.zig", null);
    defer linter.deinit();
    linter.lint();
    try testing.expectEqual(1, linter.diagnosticCount(.Z036));
    try testing.expectEqualStrings("endsWith", linter.diagnostics.items[0].context);
}

test "Z036: detect expect(std.mem.eql(u8, ...))" {
    var linter: Linter = .init(testing.allocator,
        \\const std = @import("std");
        \\test "eql u8" {
        \\    const actual: []const u8 = "hello";
        \\    try std.testing.expect(std.mem.eql(u8, actual, "hello"));
        \\}
    , "test.zig", null);
    defer linter.deinit();
    linter.lint();
    try testing.expectEqual(1, linter.diagnosticCount(.Z036));
    try testing.expectEqualStrings("eql_u8", linter.diagnostics.items[0].context);
}

test "Z036: detect expect(std.mem.eql(T, ...)) for non-u8 slices" {
    var linter: Linter = .init(testing.allocator,
        \\const std = @import("std");
        \\test "eql slice" {
        \\    const a = [_]u32{ 1, 2 };
        \\    try std.testing.expect(std.mem.eql(u32, &a, &.{ 1, 2 }));
        \\}
    , "test.zig", null);
    defer linter.deinit();
    linter.lint();
    try testing.expectEqual(1, linter.diagnosticCount(.Z036));
    try testing.expectEqualStrings("eql_slice", linter.diagnostics.items[0].context);
}

test "Z036: detect expect(std.meta.eql(...))" {
    var linter: Linter = .init(testing.allocator,
        \\const std = @import("std");
        \\test "meta eql" {
        \\    try std.testing.expect(std.meta.eql(1, 1));
        \\}
    , "test.zig", null);
    defer linter.deinit();
    linter.lint();
    try testing.expectEqual(1, linter.diagnosticCount(.Z036));
    try testing.expectEqualStrings("meta_eql", linter.diagnostics.items[0].context);
}

test "Z036: detect expect(std.math.approxEqAbs/Rel(...))" {
    var linter: Linter = .init(testing.allocator,
        \\const std = @import("std");
        \\test "approx" {
        \\    const x: f64 = 1.0;
        \\    try std.testing.expect(std.math.approxEqAbs(f64, x, 1.0, 1e-6));
        \\    try std.testing.expect(std.math.approxEqRel(f64, x, 1.0, 1e-6));
        \\}
    , "test.zig", null);
    defer linter.deinit();
    linter.lint();
    try testing.expectEqual(2, linter.diagnosticCount(.Z036));
    try testing.expectEqualStrings("approxEqAbs", linter.diagnostics.items[0].context);
    try testing.expectEqualStrings("approxEqRel", linter.diagnostics.items[1].context);
}

test "Z036: detect through top-level aliases" {
    var linter: Linter = .init(testing.allocator,
        \\const std = @import("std");
        \\const testing = std.testing;
        \\const expect = testing.expect;
        \\const mem = std.mem;
        \\const startsWith = mem.startsWith;
        \\
        \\test "aliases" {
        \\    const actual: []const u8 = "hello";
        \\    try testing.expect(mem.eql(u8, actual, "hello"));
        \\    try expect(startsWith(u8, actual, "he"));
        \\}
    , "test.zig", null);
    defer linter.deinit();
    linter.lint();
    try testing.expectEqual(2, linter.diagnosticCount(.Z036));
}

test "Z036: detect through local alias" {
    var linter: Linter = .init(testing.allocator,
        \\const std = @import("std");
        \\test "local alias" {
        \\    const mem = std.mem;
        \\    try std.testing.expect(mem.eql(u8, "a", "a"));
        \\}
    , "test.zig", null);
    defer linter.deinit();
    linter.lint();
    try testing.expectEqual(1, linter.diagnosticCount(.Z036));
    try testing.expectEqualStrings("eql_u8", linter.diagnostics.items[0].context);
}

test "Z036: local binding shadows top-level alias" {
    var linter: Linter = .init(testing.allocator,
        \\const std = @import("std");
        \\const mem = std.mem;
        \\
        \\test "local mem shadows the alias" {
        \\    const mem = struct {
        \\        fn eql(a: u8, b: u8, c: u8) bool {
        \\            return a == b and b == c;
        \\        }
        \\    };
        \\    try std.testing.expect(mem.eql(1, 1, 1));
        \\}
    , "test.zig", null);
    defer linter.deinit();
    linter.lint();
    try testing.expectEqual(0, linter.diagnosticCount(.Z036));
}

test "Z036: detect parenthesized argument" {
    var linter: Linter = .init(testing.allocator,
        \\const std = @import("std");
        \\test "grouped" {
        \\    const actual: []const u8 = "hello";
        \\    try std.testing.expect((std.mem.eql(u8, actual, "hello")));
        \\}
    , "test.zig", null);
    defer linter.deinit();
    linter.lint();
    try testing.expectEqual(1, linter.diagnosticCount(.Z036));
}

test "Z036: allow negated comparisons and compound expressions" {
    var linter: Linter = .init(testing.allocator,
        \\const std = @import("std");
        \\test "allowed" {
        \\    const actual: []const u8 = "hello";
        \\    try std.testing.expect(!std.mem.startsWith(u8, actual, "x"));
        \\    try std.testing.expect(!std.mem.endsWith(u8, actual, "x"));
        \\    try std.testing.expect(!std.mem.eql(u8, actual, "x"));
        \\    try std.testing.expect(!std.meta.eql(actual.len, 0));
        \\    try std.testing.expect(std.mem.startsWith(u8, actual, "h") or
        \\        std.mem.endsWith(u8, actual, "o"));
        \\}
    , "test.zig", null);
    defer linter.deinit();
    linter.lint();
    try testing.expectEqual(0, linter.diagnosticCount(.Z036));
}

test "Z036: allow non-u8 startsWith and endsWith" {
    var linter: Linter = .init(testing.allocator,
        \\const std = @import("std");
        \\test "non-u8" {
        \\    const nums = [_]u32{ 1, 2, 3 };
        \\    try std.testing.expect(std.mem.startsWith(u32, &nums, &.{ 1, 2 }));
        \\    try std.testing.expect(std.mem.endsWith(u32, &nums, &.{ 2, 3 }));
        \\}
    , "test.zig", null);
    defer linter.deinit();
    linter.lint();
    try testing.expectEqual(0, linter.diagnosticCount(.Z036));
}

test "Z036: allow comptime-only slice and float types" {
    var linter: Linter = .init(testing.allocator,
        \\const std = @import("std");
        \\test "comptime-only" {
        \\    comptime {
        \\        try std.testing.expect(std.mem.eql(type, &.{u8}, &.{u8}));
        \\        try std.testing.expect(std.mem.eql(comptime_int, &.{1}, &.{1}));
        \\        try std.testing.expect(std.math.approxEqAbs(comptime_float, 1.0, 1.0, 0.1));
        \\    }
        \\}
    , "test.zig", null);
    defer linter.deinit();
    linter.lint();
    try testing.expectEqual(0, linter.diagnosticCount(.Z036));
}

test "Z036: ignore custom expect and mem" {
    var linter: Linter = .init(testing.allocator,
        \\const std = @import("std");
        \\const custom = @import("custom.zig");
        \\
        \\fn check(expect: anytype, actual: []const u8) !void {
        \\    try expect(std.mem.eql(u8, actual, "hello"));
        \\}
        \\
        \\test "custom" {
        \\    const actual: []const u8 = "hello";
        \\    try custom.expect(std.mem.eql(u8, actual, "hello"));
        \\    try std.testing.expect(custom.eql(u8, actual, "hello"));
        \\}
    , "test.zig", null);
    defer linter.deinit();
    linter.lint();
    try testing.expectEqual(0, linter.diagnosticCount(.Z036));
}

test "Z036: allow specific std.testing assertions" {
    var linter: Linter = .init(testing.allocator,
        \\const std = @import("std");
        \\test "good" {
        \\    const actual: []const u8 = "hello";
        \\    try std.testing.expectStringStartsWith(actual, "he");
        \\    try std.testing.expectStringEndsWith(actual, "lo");
        \\    try std.testing.expectEqualStrings("hello", actual);
        \\}
    , "test.zig", null);
    defer linter.deinit();
    linter.lint();
    try testing.expectEqual(0, linter.diagnosticCount(.Z036));
}

test "Z037: detect unused top-level declarations" {
    var linter: Linter = .init(testing.allocator,
        \\const unused = 42;
        \\var counter: u32 = 0;
        \\fn helper() void {}
        \\pub fn main() void {}
    , "test.zig", null);
    defer linter.deinit();
    linter.lint();
    try testing.expectEqual(3, linter.diagnosticCount(.Z037));
}

test "Z037: detect unused container members" {
    var linter: Linter = .init(testing.allocator,
        \\const Foo = struct {
        \\    const unused = 1;
        \\    var state: u32 = 0;
        \\    fn helper() void {}
        \\    const used = 2;
        \\    fn called() void {}
        \\};
        \\pub fn main() void {
        \\    _ = Foo.used;
        \\    Foo.called();
        \\}
    , "test.zig", null);
    defer linter.deinit();
    linter.lint();
    try testing.expectEqual(3, linter.diagnosticCount(.Z037));
}

test "Z037: allow used declarations" {
    var linter: Linter = .init(testing.allocator,
        \\const answer = 42;
        \\var calls: u32 = 0;
        \\fn helper() void { calls += 1; }
        \\pub fn main() void {
        \\    _ = answer;
        \\    helper();
        \\}
    , "test.zig", null);
    defer linter.deinit();
    linter.lint();
    try testing.expectEqual(0, linter.diagnosticCount(.Z037));
}

test "Z037: allow public and exported declarations" {
    var linter: Linter = .init(testing.allocator,
        \\pub const visible = 42;
        \\pub var state: u32 = 0;
        \\pub fn main() void {}
        \\pub inline fn fast() void {}
        \\export fn entry() void {}
    , "test.zig", null);
    defer linter.deinit();
    linter.lint();
    try testing.expectEqual(0, linter.diagnosticCount(.Z037));
}

test "Z037: direct export argument counts as a use" {
    var linter: Linter = .init(testing.allocator,
        \\fn entry() void {}
        \\comptime {
        \\    @export(entry, .{ .name = "entry" });
        \\}
    , "test.zig", null);
    defer linter.deinit();
    linter.lint();
    try testing.expectEqual(0, linter.diagnosticCount(.Z037));
}

test "Z037: declarations in test blocks are excluded" {
    var linter: Linter = .init(testing.allocator,
        \\test "example" {
        \\    const Foo = struct {
        \\        const unused = 1;
        \\        fn helper() void {}
        \\    };
        \\    _ = Foo;
        \\}
    , "test.zig", null);
    defer linter.deinit();
    linter.lint();
    try testing.expectEqual(0, linter.diagnosticCount(.Z037));
}

test "Z037: unused imports stay with Z013" {
    var linter: Linter = .init(testing.allocator,
        \\const unused = @import("unused.zig");
    , "test.zig", null);
    defer linter.deinit();
    linter.lint();
    try testing.expectEqual(1, linter.diagnosticCount(.Z013));
    try testing.expectEqual(0, linter.diagnosticCount(.Z037));
}

test "Z037: inferred container member call counts as a use" {
    var linter: Linter = .init(testing.allocator,
        \\const Foo = struct {
        \\    fn init() Foo { return .{}; }
        \\};
        \\fn make() Foo { return .init(); }
        \\pub fn main() void { _ = make(); }
    , "test.zig", null);
    defer linter.deinit();
    linter.lint();
    try testing.expectEqual(0, linter.diagnosticCount(.Z037));
}

test "Z037: equal names in different containers are separate declarations" {
    var linter: Linter = .init(testing.allocator,
        \\const A = struct { const hidden = 1; };
        \\const B = struct { const hidden = 2; };
        \\pub fn main() void {
        \\    _ = A;
        \\    _ = B;
        \\}
    , "test.zig", null);
    defer linter.deinit();
    linter.lint();
    try testing.expectEqual(2, linter.diagnosticCount(.Z037));
}

test "Z038: detect a constructor that returns the receiver type" {
    try testing.expectEqual(1, try lintWithSemantics(.Z038,
        \\const Foo = struct {
        \\    pub fn init() Foo { return .{}; }
        \\};
        \\fn make() void {
        \\    const foo = Foo.init();
        \\    _ = foo;
        \\}
    ));
}

test "Z038: diagnostic names the variable and the explicit type" {
    var tmp_dir = testing.tmpDir(.{});
    defer tmp_dir.cleanup();

    const source =
        \\const Foo = struct {
        \\    pub fn init() Foo { return .{}; }
        \\};
        \\fn make() void {
        \\    const foo = Foo.init();
        \\    _ = foo;
        \\}
    ;
    try tmp_dir.dir.writeFile(testing.io, .{ .sub_path = "test.zig", .data = source });
    const path = try tmp_dir.dir.realPathFileAlloc(testing.io, "test.zig", testing.allocator);
    defer testing.allocator.free(path);

    var graph: ModuleGraph = try .init(testing.allocator, testing.io, path, null);
    defer graph.deinit();
    var resolver: TypeResolver = .init(testing.allocator, &graph);
    defer resolver.deinit();

    var linter: Linter = .initWithSemantics(testing.allocator, source, path, &resolver, path, null);
    defer linter.deinit();
    linter.lint();

    for (linter.diagnostics.items) |diagnostic| {
        if (diagnostic.rule == .Z038) {
            try testing.expectEqualStrings("foo\x00Foo", diagnostic.context);
            return;
        }
    }
    return error.MissingDiagnostic;
}

test "Z038: allow a method whose return type differs" {
    try testing.expectEqual(0, try lintWithSemantics(.Z038,
        \\const Foo = struct {
        \\    pub fn count() u32 { return 0; }
        \\};
        \\fn make() void {
        \\    const n = Foo.count();
        \\    _ = n;
        \\}
    ));
}

test "Z038: allow a call on a value rather than a type" {
    try testing.expectEqual(0, try lintWithSemantics(.Z038,
        \\const Foo = struct {
        \\    pub fn clone(self: Foo) Foo { return self; }
        \\};
        \\fn make(foo: Foo) void {
        \\    const copy = foo.clone();
        \\    _ = copy;
        \\}
    ));
}

test "Z038: detect a constructor returning an error union" {
    try testing.expectEqual(1, try lintWithSemantics(.Z038,
        \\const Foo = struct {
        \\    pub fn init() !Foo { return .{}; }
        \\};
        \\fn make() !void {
        \\    var foo = try Foo.init();
        \\    _ = &foo;
        \\}
    ));
}

test "Z038: detect a constructor returning a named error union" {
    try testing.expectEqual(1, try lintWithSemantics(.Z038,
        \\const Error = error{Boom};
        \\const Foo = struct {
        \\    pub fn init() Error!Foo { return .{}; }
        \\};
        \\fn make() Error!void {
        \\    const foo = try Foo.init();
        \\    _ = foo;
        \\}
    ));
}

test "Z038: detect a constructor returning Self" {
    try testing.expectEqual(1, try lintWithSemantics(.Z038,
        \\const Foo = struct {
        \\    const Self = @This();
        \\    pub fn init() !Self { return .{}; }
        \\};
        \\fn make() !void {
        \\    var foo = try Foo.init();
        \\    _ = &foo;
        \\}
    ));
}

test "Z038: detect a constructor returning Self in a named error union" {
    try testing.expectEqual(1, try lintWithSemantics(.Z038,
        \\const E = error{Boom};
        \\const Foo = struct {
        \\    const Self = @This();
        \\    pub fn init() E!Self { return .{}; }
        \\};
        \\fn make() void {
        \\    var foo = Foo.init() catch return;
        \\    _ = &foo;
        \\}
        \\fn unused() E!void {
        \\    var foo = try Foo.init();
        \\    _ = &foo;
        \\}
    ));
}

test "Z038: detect a generic constructor" {
    try testing.expectEqual(1, try lintWithSemantics(.Z038,
        \\fn Box(comptime T: type) type {
        \\    return struct {
        \\        const Self = @This();
        \\        value: T,
        \\        pub fn init(value: T) !Self { return .{ .value = value }; }
        \\    };
        \\}
        \\fn make() !void {
        \\    var box = try Box(u32).init(1);
        \\    _ = &box;
        \\}
    ));
}

test "Z038: detect a generic constructor through aliases" {
    try testing.expectEqual(2, try lintWithSemantics(.Z038,
        \\fn Box(comptime T: type) type {
        \\    return struct {
        \\        const Self = @This();
        \\        value: T,
        \\        pub fn init(value: T) Self { return .{ .value = value }; }
        \\    };
        \\}
        \\const BoxU32 = Box(u32);
        \\fn make() void {
        \\    const Local = Box(u16);
        \\    var a = BoxU32.init(1);
        \\    var b = Local.init(2);
        \\    _ = &a;
        \\    _ = &b;
        \\}
    ));
}

test "Z038: detect a std generic constructor" {
    var tmp_dir = testing.tmpDir(.{});
    defer tmp_dir.cleanup();

    try tmp_dir.dir.createDirPath(testing.io, "lib/std");
    try tmp_dir.dir.writeFile(testing.io, .{
        .sub_path = "lib/std/std.zig",
        .data = "pub const static_string_map = @import(\"static_string_map.zig\");\n" ++
            "pub const StaticStringMap = static_string_map.StaticStringMap;\n",
    });
    try tmp_dir.dir.writeFile(testing.io, .{
        .sub_path = "lib/std/static_string_map.zig",
        .data = "pub fn StaticStringMap(comptime V: type) type {\n" ++
            "    return struct {\n" ++
            "        const Self = @This();\n" ++
            "        v: V,\n" ++
            "        pub fn init(v: V) !Self { return .{ .v = v }; }\n" ++
            "    };\n" ++
            "}\n",
    });
    const source =
        \\const std = @import("std");
        \\fn make() !void {
        \\    var m = try std.StaticStringMap(u8).init(1);
        \\    _ = &m;
        \\}
    ;
    try tmp_dir.dir.writeFile(testing.io, .{ .sub_path = "main.zig", .data = source });
    const path = try tmp_dir.dir.realPathFileAlloc(testing.io, "main.zig", testing.allocator);
    defer testing.allocator.free(path);
    const lib_path = try tmp_dir.dir.realPathFileAlloc(testing.io, "lib", testing.allocator);
    defer testing.allocator.free(lib_path);

    var graph: ModuleGraph = try .init(testing.allocator, testing.io, path, lib_path);
    defer graph.deinit();
    var resolver: TypeResolver = .init(testing.allocator, &graph);
    defer resolver.deinit();

    var linter: Linter = .initWithSemantics(testing.allocator, source, path, &resolver, path, null);
    defer linter.deinit();
    linter.lint();
    try testing.expectEqual(1, linter.diagnosticCount(.Z038));
}

/// Writes a minimal stdlib whose `std.Io` has `Timestamp` constructors, like
/// Zig's own `std.Io`. Returns the library root; caller frees it.
fn writeIoStdlib(tmp_dir: *testing.TmpDir) ![:0]u8 {
    try tmp_dir.dir.createDirPath(testing.io, "lib/std");
    try tmp_dir.dir.writeFile(testing.io, .{
        .sub_path = "lib/std/std.zig",
        .data = "pub const Io = @import(\"Io.zig\");\n",
    });
    try tmp_dir.dir.writeFile(testing.io, .{
        .sub_path = "lib/std/Io.zig",
        .data =
        \\const Io = @This();
        \\
        \\pub const Clock = enum { awake };
        \\
        \\pub const Timestamp = struct {
        \\    nanoseconds: i96,
        \\
        \\    pub fn now(io: Io, clock: Clock) Timestamp {
        \\        _ = io;
        \\        _ = clock;
        \\        return .{ .nanoseconds = 0 };
        \\    }
        \\
        \\    pub fn fromNanoseconds(x: i96) Timestamp {
        \\        return .{ .nanoseconds = x };
        \\    }
        \\};
        \\
        ,
    });
    return tmp_dir.dir.realPathFileAlloc(testing.io, "lib", testing.allocator);
}

/// Splices a diagnostic's edits into `source` in start order, for checking
/// the exact text a fix produces.
fn applyDiagnosticFixes(
    allocator: Allocator,
    source: []const u8,
    fixes: []const Fix,
) ![]u8 {
    const sorted = try allocator.dupe(Fix, fixes);
    defer allocator.free(sorted);
    mem.sort(Fix, sorted, {}, fixStartsBefore);

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    var cursor: usize = 0;
    for (sorted) |fix| {
        const start: usize = @intCast(fix.start);
        const end: usize = @intCast(fix.end);
        try out.appendSlice(allocator, source[cursor..start]);
        try out.appendSlice(allocator, fix.replacement);
        cursor = end;
    }
    try out.appendSlice(allocator, source[cursor..]);
    return out.toOwnedSlice(allocator);
}

test "Z038: detect a constructor on a std re-export alias" {
    var tmp_dir = testing.tmpDir(.{});
    defer tmp_dir.cleanup();
    const lib_path = try writeIoStdlib(&tmp_dir);
    defer testing.allocator.free(lib_path);

    const source =
        \\const std = @import("std");
        \\const Io = std.Io;
        \\
        \\pub fn example(io: Io) void {
        \\    const t2 = Io.Timestamp.now(io, .awake);
        \\    const t3 = Io.Timestamp.fromNanoseconds(5);
        \\    _ = t2;
        \\    _ = t3;
        \\}
    ;
    try tmp_dir.dir.writeFile(testing.io, .{ .sub_path = "test.zig", .data = source });
    const path = try tmp_dir.dir.realPathFileAlloc(testing.io, "test.zig", testing.allocator);
    defer testing.allocator.free(path);

    var graph: ModuleGraph = try .init(testing.allocator, testing.io, path, lib_path);
    defer graph.deinit();
    var resolver: TypeResolver = .init(testing.allocator, &graph);
    defer resolver.deinit();

    var linter: Linter = .initWithSemantics(testing.allocator, source, path, &resolver, path, null);
    defer linter.deinit();
    linter.lint();

    try testing.expectEqual(2, linter.diagnosticCount(.Z038));
    var saw_now = false;
    var saw_from_nanoseconds = false;
    for (linter.diagnostics.items) |diagnostic| {
        if (diagnostic.rule != .Z038) continue;
        if (mem.eql(u8, diagnostic.context, "t2\x00Io.Timestamp")) saw_now = true;
        if (mem.eql(u8, diagnostic.context, "t3\x00Io.Timestamp")) {
            saw_from_nanoseconds = true;
        }
    }
    try testing.expect(saw_now);
    try testing.expect(saw_from_nanoseconds);
}

test "Z038: detect a std re-export alias on an annotated declaration" {
    var tmp_dir = testing.tmpDir(.{});
    defer tmp_dir.cleanup();
    const lib_path = try writeIoStdlib(&tmp_dir);
    defer testing.allocator.free(lib_path);

    const source =
        \\const std = @import("std");
        \\const Io = std.Io;
        \\
        \\pub fn example(io: Io) void {
        \\    const t2: Io.Timestamp = Io.Timestamp.now(io, .awake);
        \\    _ = t2;
        \\}
    ;
    try tmp_dir.dir.writeFile(testing.io, .{ .sub_path = "test.zig", .data = source });
    const path = try tmp_dir.dir.realPathFileAlloc(testing.io, "test.zig", testing.allocator);
    defer testing.allocator.free(path);

    var graph: ModuleGraph = try .init(testing.allocator, testing.io, path, lib_path);
    defer graph.deinit();
    var resolver: TypeResolver = .init(testing.allocator, &graph);
    defer resolver.deinit();

    var linter: Linter = .initWithSemantics(testing.allocator, source, path, &resolver, path, null);
    defer linter.deinit();
    linter.lint();

    try testing.expectEqual(1, linter.diagnosticCount(.Z038));
    for (linter.diagnostics.items) |diagnostic| {
        if (diagnostic.rule != .Z038) continue;
        try testing.expectEqualStrings("Io.Timestamp", diagnostic.context);
        try testing.expectEqual(1, diagnostic.fixes.len);
        try testing.expectEqualStrings(".", diagnostic.fixes[0].replacement);
        try testing.expectEqualStrings(
            "Io.Timestamp.",
            source[diagnostic.fixes[0].start..diagnostic.fixes[0].end],
        );
        return;
    }
    return error.MissingDiagnostic;
}

test "Z038: fix a std re-export alias declaration" {
    var tmp_dir = testing.tmpDir(.{});
    defer tmp_dir.cleanup();
    const lib_path = try writeIoStdlib(&tmp_dir);
    defer testing.allocator.free(lib_path);

    const source =
        \\const std = @import("std");
        \\const Io = std.Io;
        \\
        \\pub fn example(io: Io) void {
        \\    const t2 = Io.Timestamp.now(io, .awake);
        \\    _ = t2;
        \\}
    ;
    try tmp_dir.dir.writeFile(testing.io, .{ .sub_path = "test.zig", .data = source });
    const path = try tmp_dir.dir.realPathFileAlloc(testing.io, "test.zig", testing.allocator);
    defer testing.allocator.free(path);

    var graph: ModuleGraph = try .init(testing.allocator, testing.io, path, lib_path);
    defer graph.deinit();
    var resolver: TypeResolver = .init(testing.allocator, &graph);
    defer resolver.deinit();

    var linter: Linter = .initWithSemantics(testing.allocator, source, path, &resolver, path, null);
    defer linter.deinit();
    linter.lint();

    for (linter.diagnostics.items) |diagnostic| {
        if (diagnostic.rule != .Z038) continue;
        const fixed = try applyDiagnosticFixes(testing.allocator, source, diagnostic.fixes);
        defer testing.allocator.free(fixed);
        try testing.expectEqualStrings(
            \\const std = @import("std");
            \\const Io = std.Io;
            \\
            \\pub fn example(io: Io) void {
            \\    const t2: Io.Timestamp = .now(io, .awake);
            \\    _ = t2;
            \\}
        , fixed);
        return;
    }
    return error.MissingDiagnostic;
}

test "Z038: detect a file-as-struct constructor" {
    try testing.expectEqual(1, try lintWithSemantics(.Z038,
        \\const Foo = @This();
        \\pub fn init() !Foo { return .{}; }
        \\fn make() !void {
        \\    var foo = try Foo.init();
        \\    _ = &foo;
        \\}
    ));
}

test "Z038: detect a constructor on an imported file-as-struct" {
    var tmp_dir = testing.tmpDir(.{});
    defer tmp_dir.cleanup();

    try tmp_dir.dir.writeFile(testing.io, .{
        .sub_path = "foo.zig",
        .data = "const Foo = @This();\npub fn init() !Foo { return .{}; }\n",
    });
    try tmp_dir.dir.writeFile(testing.io, .{
        .sub_path = "main.zig",
        .data = "const foo = @import(\"foo.zig\");\n" ++
            "fn make() !void { var x = try foo.init(); _ = &x; }\n",
    });
    const path = try tmp_dir.dir.realPathFileAlloc(testing.io, "main.zig", testing.allocator);
    defer testing.allocator.free(path);
    const source = try tmp_dir.dir.readFileAllocOptions(
        testing.io,
        "main.zig",
        testing.allocator,
        .unlimited,
        .@"1",
        0,
    );
    defer testing.allocator.free(source);

    var graph: ModuleGraph = try .init(testing.allocator, testing.io, path, null);
    defer graph.deinit();
    var resolver: TypeResolver = .init(testing.allocator, &graph);
    defer resolver.deinit();

    var linter: Linter = .initWithSemantics(testing.allocator, source, path, &resolver, path, null);
    defer linter.deinit();
    linter.lint();
    try testing.expectEqual(1, linter.diagnosticCount(.Z038));
}

test "Z038: allow a fallible call wrapped in catch" {
    // `const foo: Foo = .init() catch ...` does not compile: the catch
    // operand gets no result type, so the decl literal has nothing to
    // resolve against.
    try testing.expectEqual(0, try lintWithSemantics(.Z038,
        \\const Foo = struct {
        \\    pub fn init() !Foo { return .{}; }
        \\};
        \\fn make() void {
        \\    const foo = Foo.init() catch Foo{};
        \\    _ = foo;
        \\}
    ));
}

test "Z038: allow try when the payload is another type" {
    try testing.expectEqual(0, try lintWithSemantics(.Z038,
        \\const Foo = struct {
        \\    pub fn init() !u32 { return 0; }
        \\};
        \\fn make() !void {
        \\    const n = try Foo.init();
        \\    _ = n;
        \\}
    ));
}

test "Z038: fix adds the annotation and the anonymous call" {
    const source =
        \\const Foo = struct {
        \\    pub fn init() !Foo { return .{}; }
        \\};
        \\fn make() !void {
        \\    var foo = try Foo.init();
        \\    _ = &foo;
        \\}
    ;
    var tmp_dir = testing.tmpDir(.{});
    defer tmp_dir.cleanup();
    try tmp_dir.dir.writeFile(testing.io, .{ .sub_path = "test.zig", .data = source });
    const path = try tmp_dir.dir.realPathFileAlloc(testing.io, "test.zig", testing.allocator);
    defer testing.allocator.free(path);

    var graph: ModuleGraph = try .init(testing.allocator, testing.io, path, null);
    defer graph.deinit();
    var resolver: TypeResolver = .init(testing.allocator, &graph);
    defer resolver.deinit();

    var linter: Linter = .initWithSemantics(testing.allocator, source, path, &resolver, path, null);
    defer linter.deinit();
    linter.lint();

    for (linter.diagnostics.items) |diagnostic| {
        if (diagnostic.rule != .Z038) continue;
        try testing.expectEqual(2, diagnostic.fixes.len);
        return;
    }
    return error.MissingDiagnostic;
}

test "Z038: fix an annotated declaration without adding an annotation" {
    const source =
        \\const Foo = struct {
        \\    pub fn init() Foo { return .{}; }
        \\};
        \\fn make() void {
        \\    var foo: Foo = Foo.init();
        \\    _ = &foo;
        \\}
    ;
    var tmp_dir = testing.tmpDir(.{});
    defer tmp_dir.cleanup();
    try tmp_dir.dir.writeFile(testing.io, .{ .sub_path = "test.zig", .data = source });
    const path = try tmp_dir.dir.realPathFileAlloc(testing.io, "test.zig", testing.allocator);
    defer testing.allocator.free(path);

    var graph: ModuleGraph = try .init(testing.allocator, testing.io, path, null);
    defer graph.deinit();
    var resolver: TypeResolver = .init(testing.allocator, &graph);
    defer resolver.deinit();

    var linter: Linter = .initWithSemantics(testing.allocator, source, path, &resolver, path, null);
    defer linter.deinit();
    linter.lint();

    for (linter.diagnostics.items) |diagnostic| {
        if (diagnostic.rule != .Z038) continue;
        try testing.expectEqual(1, diagnostic.fixes.len);
        try testing.expectEqualStrings(".", diagnostic.fixes[0].replacement);
        return;
    }
    return error.MissingDiagnostic;
}

test "Z038: detect assignment, return, and struct field calls" {
    try testing.expectEqual(5, try lintWithSemantics(.Z038,
        \\const Foo = struct {
        \\    x: u32,
        \\    pub fn init(x: u32) !Foo { return .{ .x = x }; }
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
        \\fn local() !void {
        \\    var f: Foo = undefined;
        \\    f = try Foo.init(4);
        \\    _ = &f;
        \\}
        \\fn deref(p: *Foo) !void {
        \\    p.* = try Foo.init(5);
        \\}
    ));
}

test "Z038: detect a field in an explicitly typed struct literal" {
    try testing.expectEqual(1, try lintWithSemantics(.Z038,
        \\const Bar = struct {
        \\    pub fn parse() !Bar { return .{}; }
        \\};
        \\const Thing = struct { bar: Bar };
        \\fn make() !void {
        \\    var a = Thing{ .bar = try Bar.parse() };
        \\    _ = &a;
        \\}
    ));
}

test "Z038: allow assignment, return, and field targets of another type" {
    try testing.expectEqual(0, try lintWithSemantics(.Z038,
        \\const Foo = struct {
        \\    pub fn init() !Foo { return .{}; }
        \\};
        \\const Other = struct {
        \\    x: u32,
        \\    pub fn set(self: *Other) !void {
        \\        self.x = try Foo.init();
        \\    }
        \\};
        \\fn wrong() !u32 {
        \\    return try Foo.init();
        \\}
        \\const Conf = struct {
        \\    x: u32,
        \\    pub fn make() !Conf {
        \\        return .{ .x = try Foo.init() };
        \\    }
        \\};
        \\fn local() !void {
        \\    var n: u32 = 0;
        \\    n = try Foo.init();
        \\    _ = &n;
        \\}
    ));
}

test "Z038: allow a discarded result" {
    try testing.expectEqual(0, try lintWithSemantics(.Z038,
        \\const Foo = struct {
        \\    pub fn init() Foo { return .{}; }
        \\};
        \\fn make() void {
        \\    const _ = Foo.init();
        \\}
    ));
}

test "self-referential const is skipped cleanly" {
    const source = "const testing = testing;\n";

    var tmp_dir = testing.tmpDir(.{});
    defer tmp_dir.cleanup();

    try tmp_dir.dir.writeFile(testing.io, .{ .sub_path = "test.zig", .data = source });
    const path = try tmp_dir.dir.realPathFileAlloc(testing.io, "test.zig", testing.allocator);
    defer testing.allocator.free(path);

    var graph: ModuleGraph = try .init(testing.allocator, testing.io, path, null);
    defer graph.deinit();
    var resolver: TypeResolver = .init(testing.allocator, &graph);
    defer resolver.deinit();

    var linter: Linter = .initWithSemantics(testing.allocator, source, path, &resolver, path, null);
    defer linter.deinit();
    linter.lint();
    try testing.expectEqual(@as(usize, 0), linter.diagnostics.items.len);
}

test "self-referential declaration forms do not crash the linter" {
    try testing.expectEqual(0, try lintWithSemantics(.Z003,
        \\const a = b;
        \\const b = a;
    ));
    try testing.expectEqual(0, try lintWithSemantics(.Z003,
        \\const Node = struct { next: ?*Node };
    ));
    try testing.expectEqual(0, try lintWithSemantics(.Z003,
        \\fn f() void {
        \\    const testing = testing;
        \\    _ = testing;
        \\}
    ));
    try testing.expectEqual(0, try lintWithSemantics(.Z003,
        \\const Foo = Foo.Bar;
    ));
}

test "Z042: flag unnamed allocator parameters" {
    const config: Config = .onlyRule(.Z042);
    var linter: Linter = .init(testing.allocator,
        \\const std = @import("std");
        \\const Allocator = std.mem.Allocator;
        \\const mem = std.mem;
        \\fn a(allocator: std.mem.Allocator) void { _ = allocator; }
        \\fn b(alloc: Allocator) void { _ = alloc; }
        \\fn c(allocator: mem.Allocator) void { _ = allocator; }
        \\fn d(allocator: *const std.mem.Allocator) void { _ = allocator; }
    , "test.zig", &config);
    defer linter.deinit();
    linter.lint();
    try testing.expectEqual(4, linter.diagnosticCount(.Z042));
}

test "Z042: allow gpa and arena parameter names" {
    const config: Config = .onlyRule(.Z042);
    var linter: Linter = .init(testing.allocator,
        \\const std = @import("std");
        \\const Allocator = std.mem.Allocator;
        \\fn a(gpa: std.mem.Allocator) void { _ = gpa; }
        \\fn b(arena: Allocator) void { _ = arena; }
    , "test.zig", &config);
    defer linter.deinit();
    linter.lint();
    try testing.expectEqual(0, linter.diagnosticCount(.Z042));
}

test "Z042: flag unnamed allocator struct fields" {
    const config: Config = .onlyRule(.Z042);
    var linter: Linter = .init(testing.allocator,
        \\const std = @import("std");
        \\const Allocator = std.mem.Allocator;
        \\pub const Config = struct {
        \\    allocator: std.mem.Allocator,
        \\    alloc: Allocator,
        \\    gpa: Allocator,
        \\    arena: Allocator,
        \\    pub const Nested = struct {
        \\        allocator: ?Allocator,
        \\        gpa: Allocator,
        \\    };
        \\};
        \\pub const Pointer = struct {
        \\    allocator: *Allocator,
        \\};
    , "test.zig", &config);
    defer linter.deinit();
    linter.lint();
    try testing.expectEqual(4, linter.diagnosticCount(.Z042));
}

test "Z042: allow allocator adapters and vtable implementations" {
    const config: Config = .onlyRule(.Z042);
    var linter: Linter = .init(testing.allocator,
        \\const std = @import("std");
        \\const Allocator = std.mem.Allocator;
        \\pub const MyAlloc = struct {
        \\    gpa: Allocator,
        \\    pub fn allocator(self: *MyAlloc) Allocator {
        \\        _ = self;
        \\        return undefined;
        \\    }
        \\    pub fn alloc(self: *MyAlloc, len: usize) ?[]u8 {
        \\        _ = .{ self, len };
        \\        return null;
        \\    }
        \\};
        \\const vtable: std.mem.Allocator.VTable = .{
        \\    .alloc = alloc,
        \\    .resize = resize,
        \\    .remap = remap,
        \\    .free = free,
        \\};
        \\fn alloc(_: *anyopaque, _: usize, _: std.mem.Alignment, _: usize) ?[*]u8 {
        \\    return null;
        \\}
        \\fn resize(_: *anyopaque, _: []u8, _: std.mem.Alignment, _: usize) bool {
        \\    return false;
        \\}
        \\fn remap(_: *anyopaque, _: []u8, _: std.mem.Alignment, _: usize) ?[*]u8 {
        \\    return null;
        \\}
        \\fn free(_: *anyopaque, _: []u8, _: std.mem.Alignment, _: usize) void {}
    , "test.zig", &config);
    defer linter.deinit();
    linter.lint();
    try testing.expectEqual(0, linter.diagnosticCount(.Z042));
}

test "Z042: resolve an Allocator alias through the type resolver" {
    try testing.expectEqual(1, try lintWithSemantics(.Z042,
        \\const std = @import("std");
        \\const Alloc = std.mem.Allocator;
        \\pub fn parse(allocator: Alloc) void {
        \\    _ = allocator;
        \\}
    ));
}

test "Z042: ignore a local non-allocator type named Allocator" {
    try testing.expectEqual(0, try lintWithSemantics(.Z042,
        \\const Allocator = struct {};
        \\pub const Holder = struct {
        \\    allocator: Allocator,
        \\};
        \\pub fn parse(allocator: Allocator) void {
        \\    _ = allocator;
        \\}
    ));
}

test "Z042: disabled by default" {
    var linter: Linter = .init(testing.allocator,
        \\const std = @import("std");
        \\pub fn parse(allocator: std.mem.Allocator) void {
        \\    _ = allocator;
        \\}
    , "test.zig", null);
    defer linter.deinit();
    linter.lint();
    try testing.expectEqual(0, linter.diagnosticCount(.Z042));
}

test "Z043: detect switch returning from every branch" {
    var linter: Linter = .init(testing.allocator,
        \\fn pick(x: u32) u32 {
        \\    switch (x) {
        \\        0 => return 10,
        \\        else => return 20,
        \\    }
        \\}
    , "test.zig", null);
    defer linter.deinit();
    linter.lint();
    try testing.expectEqual(1, linter.diagnosticCount(.Z043));
}

test "Z043: detect if-else returning from every branch" {
    var linter: Linter = .init(testing.allocator,
        \\fn pick(flag: bool) u32 {
        \\    if (flag) {
        \\        return 1;
        \\    } else {
        \\        return 2;
        \\    }
        \\}
    , "test.zig", null);
    defer linter.deinit();
    linter.lint();
    try testing.expectEqual(1, linter.diagnosticCount(.Z043));
}

test "Z043: detect else-if chains returning from every branch" {
    var linter: Linter = .init(testing.allocator,
        \\fn pick(x: u32) u32 {
        \\    if (x == 0) {
        \\        return 1;
        \\    } else if (x == 1) {
        \\        return 2;
        \\    } else {
        \\        return 3;
        \\    }
        \\}
    , "test.zig", null);
    defer linter.deinit();
    linter.lint();
    try testing.expectEqual(1, linter.diagnosticCount(.Z043));
}

test "Z043: allow a guard clause without else" {
    var linter: Linter = .init(testing.allocator,
        \\fn pick(flag: bool) u32 {
        \\    if (flag) return 1;
        \\    return 2;
        \\}
    , "test.zig", null);
    defer linter.deinit();
    linter.lint();
    try testing.expectEqual(0, linter.diagnosticCount(.Z043));
}

test "Z043: allow a branch with side effects" {
    var linter: Linter = .init(testing.allocator,
        \\fn pick(x: u32) u32 {
        \\    switch (x) {
        \\        0 => {
        \\            log(x);
        \\            return 10;
        \\        },
        \\        else => return 20,
        \\    }
        \\}
    , "test.zig", null);
    defer linter.deinit();
    linter.lint();
    try testing.expectEqual(0, linter.diagnosticCount(.Z043));
}

test "Z043: allow void returns" {
    var linter: Linter = .init(testing.allocator,
        \\fn pick(flag: bool) void {
        \\    if (flag) {
        \\        return;
        \\    } else {
        \\        return;
        \\    }
        \\}
    , "test.zig", null);
    defer linter.deinit();
    linter.lint();
    try testing.expectEqual(0, linter.diagnosticCount(.Z043));
}

test "Z043: skip a switch used as a value" {
    var linter: Linter = .init(testing.allocator,
        \\fn pick(x: u32) u32 {
        \\    const value = switch (x) {
        \\        0 => return 10,
        \\        else => return 20,
        \\    };
        \\    return value;
        \\}
    , "test.zig", null);
    defer linter.deinit();
    linter.lint();
    try testing.expectEqual(0, linter.diagnosticCount(.Z043));
}

test "Z025: detect catch block returning the payload" {
    var linter: Linter = .init(testing.allocator,
        \\fn foo() !u32 {
        \\    const a = bar() catch |err| {
        \\        return err;
        \\    };
        \\    return a;
        \\}
    , "test.zig", null);
    defer linter.deinit();
    linter.lint();
    try testing.expectEqual(1, linter.diagnosticCount(.Z025));
}

fn z044Context(linter: *const Linter) ?[]const u8 {
    for (linter.diagnostics.items) |d| {
        if (d.rule == .Z044) return d.context;
    }
    return null;
}

test "Z044: suggest a namespace alias at five uses" {
    var linter: Linter = .init(testing.allocator,
        \\const std = @import("std");
        \\fn f(a: []const u8, b: []const u8) bool {
        \\    return std.mem.eql(u8, a, b) and std.mem.eql(u8, a, b) and
        \\        std.mem.eql(u8, a, b) and std.mem.eql(u8, a, b) and
        \\        std.mem.eql(u8, a, b);
        \\}
    , "test.zig", null);
    defer linter.deinit();
    linter.lint();
    try testing.expectEqual(1, linter.diagnosticCount(.Z044));
    try testing.expectEqualStrings("std.mem\x00mem\x005", z044Context(&linter).?);
}

test "Z044: allow four uses of a namespace" {
    var linter: Linter = .init(testing.allocator,
        \\const std = @import("std");
        \\fn f(a: []const u8, b: []const u8) bool {
        \\    return std.mem.eql(u8, a, b) and std.mem.eql(u8, a, b) and
        \\        std.mem.eql(u8, a, b) and std.mem.eql(u8, a, b);
        \\}
    , "test.zig", null);
    defer linter.deinit();
    linter.lint();
    try testing.expectEqual(0, linter.diagnosticCount(.Z044));
}

test "Z044: suggest only the one-level alias, never a deeper path" {
    var linter: Linter = .init(testing.allocator,
        \\const std = @import("std");
        \\fn f(x: []const u8) usize {
        \\    return std.fs.path.basename(x) + std.fs.path.basename(x) +
        \\        std.fs.path.basename(x) + std.fs.path.basename(x) +
        \\        std.fs.path.basename(x);
        \\}
    , "test.zig", null);
    defer linter.deinit();
    linter.lint();
    try testing.expectEqual(1, linter.diagnosticCount(.Z044));
    try testing.expectEqualStrings("std.fs\x00fs\x005", z044Context(&linter).?);
}

test "Z044: skip when the namespace already has an alias" {
    var linter: Linter = .init(testing.allocator,
        \\const std = @import("std");
        \\const m = std.mem;
        \\fn f(a: []const u8, b: []const u8) bool {
        \\    _ = m;
        \\    return std.mem.eql(u8, a, b) and std.mem.eql(u8, a, b) and
        \\        std.mem.eql(u8, a, b) and std.mem.eql(u8, a, b) and
        \\        std.mem.eql(u8, a, b);
        \\}
    , "test.zig", null);
    defer linter.deinit();
    linter.lint();
    try testing.expectEqual(0, linter.diagnosticCount(.Z044));
}

test "Z044: skip when the alias name is already declared" {
    var linter: Linter = .init(testing.allocator,
        \\const std = @import("std");
        \\fn f(a: []const u8, b: []const u8) bool {
        \\    const mem = 1;
        \\    _ = mem;
        \\    return std.mem.eql(u8, a, b) and std.mem.eql(u8, a, b) and
        \\        std.mem.eql(u8, a, b) and std.mem.eql(u8, a, b) and
        \\        std.mem.eql(u8, a, b);
        \\}
    , "test.zig", null);
    defer linter.deinit();
    linter.lint();
    try testing.expectEqual(0, linter.diagnosticCount(.Z044));
}

test "Z044: skip when an import binding root is shadowed by a parameter" {
    var linter: Linter = .init(testing.allocator,
        \\const std = @import("std");
        \\const Thing = struct { mem: u32 };
        \\fn f(std: Thing) u32 {
        \\    return std.mem.eql_thing(std.mem.eql_thing(
        \\        std.mem.eql_thing(std.mem.eql_thing(std.mem.eql_thing(0))),
        \\    ));
        \\}
    , "test.zig", null);
    defer linter.deinit();
    linter.lint();
    try testing.expectEqual(0, linter.diagnosticCount(.Z044));
}

test "Z044: keep one candidate when two paths claim the same alias name" {
    var linter: Linter = .init(testing.allocator,
        \\const std = @import("std");
        \\const builtin = @import("builtin");
        \\fn f(x: u32) u32 {
        \\    _ = builtin.os.tag;
        \\    _ = builtin.os.tag;
        \\    _ = builtin.os.tag;
        \\    _ = builtin.os.tag;
        \\    _ = builtin.os.tag;
        \\    return std.os.linux.E.init(x) + std.os.linux.E.init(x) +
        \\        std.os.linux.E.init(x) + std.os.linux.E.init(x) +
        \\        std.os.linux.E.init(x) + std.os.linux.E.init(x);
        \\}
    , "test.zig", null);
    defer linter.deinit();
    linter.lint();
    try testing.expectEqual(1, linter.diagnosticCount(.Z044));
    try testing.expectEqualStrings("std.os\x00os\x006", z044Context(&linter).?);
}

test "Z044: count bare type uses but not direct type-function calls" {
    var linter: Linter = .init(testing.allocator,
        \\const std = @import("std");
        \\pub fn f(io: std.Io) std.Io {
        \\    const a: std.Io = io;
        \\    const b: std.Io = a;
        \\    const c: std.Io = b;
        \\    const d: std.Io = c;
        \\    return d;
        \\}
    , "test.zig", null);
    defer linter.deinit();
    linter.lint();
    try testing.expectEqualStrings("std.Io\x00Io\x006", z044Context(&linter).?);

    var calls: Linter = .init(testing.allocator,
        \\const std = @import("std");
        \\pub fn f(comptime T: type) type {
        \\    _ = std.ArrayList(u8);
        \\    _ = std.ArrayList(u8);
        \\    _ = std.ArrayList(u8);
        \\    _ = std.ArrayList(u8);
        \\    _ = std.ArrayList(u8);
        \\    return T;
        \\}
    , "test.zig", null);
    defer calls.deinit();
    calls.lint();
    try testing.expectEqual(0, calls.diagnosticCount(.Z044));
}

test "Z044: ignore paths outside the std namespace" {
    var linter: Linter = .init(testing.allocator,
        \\const testingx = @import("testingx");
        \\pub fn f(b: *testingx.B) void {
        \\    _ = b;
        \\    _ = testingx.B;
        \\    _ = testingx.B;
        \\    _ = testingx.B;
        \\    _ = testingx.B;
        \\    _ = testingx.B;
        \\}
    , "test.zig", null);
    defer linter.deinit();
    linter.lint();
    try testing.expectEqual(0, linter.diagnosticCount(.Z044));
}

test "Z044: configured module paths are matched" {
    const config: Config = .{
        .rules = .{ .Z044 = .{ .modules = &.{ "std", "stdx" } } },
    };
    var linter: Linter = .init(testing.allocator,
        \\const std = @import("std");
        \\const stdx = @import("stdx");
        \\pub fn f() bool {
        \\    return std.mem.eql(u8, "a", "b") and
        \\        std.mem.eql(u8, "a", "b") and
        \\        std.mem.eql(u8, "a", "b") and
        \\        std.mem.eql(u8, "a", "b") and
        \\        std.mem.eql(u8, "a", "b") and
        \\        stdx.fmt.allocPrint("") and
        \\        stdx.fmt.allocPrint("") and
        \\        stdx.fmt.allocPrint("") and
        \\        stdx.fmt.allocPrint("") and
        \\        stdx.fmt.allocPrint("");
        \\}
    , "test.zig", &config);
    defer linter.deinit();
    linter.lint();
    try testing.expectEqual(2, linter.diagnosticCount(.Z044));
}

test "Z044: modules config replaces the std default" {
    const config: Config = .{
        .rules = .{ .Z044 = .{ .modules = &.{"stdx"} } },
    };
    var linter: Linter = .init(testing.allocator,
        \\const std = @import("std");
        \\const stdx = @import("stdx");
        \\pub fn f() bool {
        \\    return std.mem.eql(u8, "a", "b") and
        \\        std.mem.eql(u8, "a", "b") and
        \\        std.mem.eql(u8, "a", "b") and
        \\        std.mem.eql(u8, "a", "b") and
        \\        std.mem.eql(u8, "a", "b") and
        \\        stdx.mem.eql(u8, "a", "b") and
        \\        stdx.mem.eql(u8, "a", "b") and
        \\        stdx.mem.eql(u8, "a", "b") and
        \\        stdx.mem.eql(u8, "a", "b") and
        \\        stdx.mem.eql(u8, "a", "b");
        \\}
    , "test.zig", &config);
    defer linter.deinit();
    linter.lint();
    try testing.expectEqual(1, linter.diagnosticCount(.Z044));
    try testing.expectEqualStrings("stdx.mem\x00mem\x005", z044Context(&linter).?);
}

test "Z044: configured module entry matches the import path or binding" {
    const config: Config = .{
        .rules = .{ .Z044 = .{ .modules = &.{ "stdx", "other/path" } } },
    };
    var linter: Linter = .init(testing.allocator,
        \\const sx = @import("other/path");
        \\pub fn f() void {
        \\    _ = sx.mem.a;
        \\    _ = sx.mem.a;
        \\    _ = sx.mem.a;
        \\    _ = sx.mem.a;
        \\    _ = sx.mem.a;
        \\}
    , "test.zig", &config);
    defer linter.deinit();
    linter.lint();
    try testing.expectEqual(1, linter.diagnosticCount(.Z044));
    try testing.expectEqualStrings("sx.mem\x00mem\x005", z044Context(&linter).?);
}

test "Z018: detect nested @as and @intCast in an enum tag" {
    var linter: Linter = .init(testing.allocator,
        \\const c = struct {
        \\    const T_Foo: c_int = 1;
        \\};
        \\pub const Tag = enum(u32) {
        \\    foo = @as(u32, @intCast(c.T_Foo)),
        \\    _,
        \\};
    , "test.zig", null);
    defer linter.deinit();
    linter.lint();
    try testing.expectEqual(1, linter.diagnosticCount(.Z018));
    for (linter.diagnostics.items) |d| {
        if (d.rule == .Z018) try testing.expectEqualStrings("u32\x00intcast_as", d.context);
    }
}

test "Z018: detect a bare @intCast in an enum tag" {
    var linter: Linter = .init(testing.allocator,
        \\const c = struct {
        \\    const T_Foo: c_int = 1;
        \\};
        \\pub const Tag = enum(u32) {
        \\    foo = @intCast(c.T_Foo),
        \\    _,
        \\};
    , "test.zig", null);
    defer linter.deinit();
    linter.lint();
    try testing.expectEqual(1, linter.diagnosticCount(.Z018));
    for (linter.diagnostics.items) |d| {
        if (d.rule == .Z018) try testing.expectEqualStrings("u32\x00intcast", d.context);
    }
}

test "Z018: detect a redundant @as in an enum tag" {
    var linter: Linter = .init(testing.allocator,
        \\const c = struct {
        \\    const T_Foo: u32 = 1;
        \\};
        \\pub const Tag = enum(u32) {
        \\    foo = @as(u32, c.T_Foo),
        \\    _,
        \\};
    , "test.zig", null);
    defer linter.deinit();
    linter.lint();
    try testing.expectEqual(1, linter.diagnosticCount(.Z018));
}

test "Z018: allow a cast to another type in an enum tag" {
    var linter: Linter = .init(testing.allocator,
        \\const c = struct {
        \\    const T_Foo: u32 = 1;
        \\};
        \\pub const Tag = enum(u32) {
        \\    foo = @as(u8, @intCast(c.T_Foo)),
        \\    _,
        \\};
    , "test.zig", null);
    defer linter.deinit();
    linter.lint();
    try testing.expectEqual(0, linter.diagnosticCount(.Z018));
}

test "Z018: ignore casts in struct fields" {
    var linter: Linter = .init(testing.allocator,
        \\pub const S = struct {
        \\    foo: u32 = @as(u32, @intCast(1)),
        \\};
    , "test.zig", null);
    defer linter.deinit();
    linter.lint();
    try testing.expectEqual(0, linter.diagnosticCount(.Z018));
}

test "Z045: flag a comptime operator on a comptime parameter" {
    var linter: Linter = .init(testing.allocator,
        \\fn cstr(comptime s: []const u8) [*:0]const u8 {
        \\    const buf = comptime s ++ "\x00";
        \\    return buf[0..s.len :0].ptr;
        \\}
    , "test.zig", null);
    defer linter.deinit();
    linter.lint();
    try testing.expectEqual(1, linter.diagnosticCount(.Z045));
}

test "Z045: flag a comptime condition on a comptime parameter" {
    var linter: Linter = .init(testing.allocator,
        \\fn enabled(comptime flag: bool) bool {
        \\    if (comptime flag) return true;
        \\    return false;
        \\}
    , "test.zig", null);
    defer linter.deinit();
    linter.lint();
    try testing.expectEqual(1, linter.diagnosticCount(.Z045));
}

test "Z045: flag a comptime builtin result" {
    var linter: Linter = .init(testing.allocator,
        \\fn size() usize {
        \\    return comptime @sizeOf(u64);
        \\}
    , "test.zig", null);
    defer linter.deinit();
    linter.lint();
    try testing.expectEqual(1, linter.diagnosticCount(.Z045));
}

test "Z045: flag a comptime constant membership test" {
    var linter: Linter = .init(testing.allocator,
        \\fn optional(comptime T: type) bool {
        \\    return comptime @typeInfo(T) == .optional;
        \\}
    , "test.zig", null);
    defer linter.deinit();
    linter.lint();
    try testing.expectEqual(1, linter.diagnosticCount(.Z045));
}

test "Z045: flag comptime in a type-returning function body" {
    var linter: Linter = .init(testing.allocator,
        \\fn double(x: u32) u32 {
        \\    return x * 2;
        \\}
        \\fn make(comptime x: u32) type {
        \\    const y = comptime double(x);
        \\    return struct {
        \\        pub const value = y;
        \\    };
        \\}
    , "test.zig", null);
    defer linter.deinit();
    linter.lint();
    try testing.expectEqual(1, linter.diagnosticCount(.Z045));
}

test "Z045: allow comptime in a runtime method of a returned type" {
    var linter: Linter = .init(testing.allocator,
        \\fn length(s: []const u8) usize {
        \\    return s.len;
        \\}
        \\fn make() type {
        \\    return struct {
        \\        pub fn count(comptime s: []const u8) usize {
        \\            return comptime length(s);
        \\        }
        \\    };
        \\}
    , "test.zig", null);
    defer linter.deinit();
    linter.lint();
    try testing.expectEqual(0, linter.diagnosticCount(.Z045));
}

test "Z045: flag comptime argument for a comptime parameter" {
    var linter: Linter = .init(testing.allocator,
        \\fn length(comptime s: []const u8) usize {
        \\    return s.len;
        \\}
        \\fn count() usize {
        \\    return length(comptime "ab");
        \\}
    , "test.zig", null);
    defer linter.deinit();
    linter.lint();
    try testing.expectEqual(1, linter.diagnosticCount(.Z045));
}

test "Z045: allow comptime on a runtime function call" {
    var linter: Linter = .init(testing.allocator,
        \\fn length(s: []const u8) usize {
        \\    return s.len;
        \\}
        \\fn count(comptime s: []const u8) usize {
        \\    return comptime length(s);
        \\}
    , "test.zig", null);
    defer linter.deinit();
    linter.lint();
    try testing.expectEqual(0, linter.diagnosticCount(.Z045));
}

test "Z045: allow a comptime block" {
    var linter: Linter = .init(testing.allocator,
        \\fn helper(x: u32) u32 {
        \\    return x;
        \\}
        \\fn value() u32 {
        \\    return comptime blk: {
        \\        const x = helper(1);
        \\        break :blk x;
        \\    };
        \\}
    , "test.zig", null);
    defer linter.deinit();
    linter.lint();
    try testing.expectEqual(0, linter.diagnosticCount(.Z045));
}

test "Z045: allow a container-level comptime block form" {
    var linter: Linter = .init(testing.allocator,
        \\comptime {
        \\    const x = 1;
        \\    _ = x;
        \\}
    , "test.zig", null);
    defer linter.deinit();
    linter.lint();
    try testing.expectEqual(0, linter.diagnosticCount(.Z045));
}

test "Z045: flag comptime on a comptime local constant" {
    var linter: Linter = .init(testing.allocator,
        \\fn f() u32 {
        \\    const x = 1;
        \\    return comptime x;
        \\}
    , "test.zig", null);
    defer linter.deinit();
    linter.lint();
    try testing.expectEqual(1, linter.diagnosticCount(.Z045));
}

test "Z045: allow comptime on a runtime local variable" {
    var linter: Linter = .init(testing.allocator,
        \\fn f() u32 {
        \\    var x: u32 = 1;
        \\    return comptime x;
        \\}
    , "test.zig", null);
    defer linter.deinit();
    linter.lint();
    try testing.expectEqual(0, linter.diagnosticCount(.Z045));
}

fn typeAliasChainSource(allocator: Allocator, alias_count: usize) ![:0]u8 {
    var source: std.ArrayList(u8) = .empty;
    defer source.deinit(allocator);
    try source.appendSlice(allocator, "const T1 = struct { pub const member = 1; };\n");
    var i: usize = 2;
    while (i <= alias_count) : (i += 1) {
        const line = try allocator.print("const T{d} = T{d};\n", .{ i, i - 1 });
        defer allocator.free(line);
        try source.appendSlice(allocator, line);
    }
    const use_line = try allocator.print(
        "fn f() void {{\n    _ = T{d}.member;\n}}\n",
        .{alias_count},
    );
    defer allocator.free(use_line);
    try source.appendSlice(allocator, use_line);
    return allocator.dupeSentinel(u8, source.items, 0);
}

test "Z027: long type-alias chain remains a type reference" {
    for ([_]usize{ 64, 2048 }) |alias_count| {
        const source = try typeAliasChainSource(testing.allocator, alias_count);
        defer testing.allocator.free(source);
        try testing.expectEqual(0, try lintWithSemantics(.Z027, source));
    }
}
