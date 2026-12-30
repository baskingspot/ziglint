//! Module graph for semantic analysis.
//!
//! Parses @import calls from AST and recursively resolves all reachable modules,
//! building a graph that maps import paths to parsed ASTs and ZIR.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const testing = std.testing;
const Ast = std.zig.Ast;
const AstGen = std.zig.AstGen;
const Zir = std.zig.Zir;

const token_text = @import("token_text.zig");

const ModuleGraph = @This();

allocator: Allocator,
io: Io,
zig_lib_path: ?[]const u8,
root_dir: []const u8,
/// Each module is its own allocation: the resolver keeps pointers to a
/// module's tree while it loads others, which grows this map.
modules: std.StringHashMapUnmanaged(*Module),
/// Reverse lookup from a module's tree address, for cached declaration indexes.
modules_by_tree: std.AutoHashMapUnmanaged(*const Ast, *Module),
/// Canonical paths, keyed by the path that was looked up. Caching them avoids
/// repeated `realpath` calls, which are slow on macOS.
canonical_paths: std.StringHashMapUnmanaged([:0]const u8),
/// Environment for package lookup (`ZIG_LOCAL_PKG_DIR`, `HOME`). Null in
/// tests and callers with no environment map; repo-local `zig-pkg/` still works.
environ_map: ?*const std.process.Environ.Map,
/// Module roots parsed from each project's `build.zig` and dependencies.
project_maps: std.StringHashMapUnmanaged(ProjectMap),

const ProjectMap = struct {
    /// Module name -> canonical root source file.
    modules: std.StringHashMapUnmanaged([]const u8),
};

pub const Module = struct {
    /// Owned by `canonical_paths`.
    path: [:0]const u8,
    source: [:0]const u8,
    tree: Ast,
    zir: ?Zir = null,
    /// Built by `declIndex`. Cleared when the source changes.
    decl_index: ?DeclIndex = null,
};

/// Token ranges for a module's functions, tests, and variables, in node order.
/// Computing them with `Ast.firstToken` and `Ast.lastToken` on every lookup is
/// slow.
pub const DeclIndex = struct {
    /// Functions and tests.
    scopes: []const Decl,
    variables: []const Decl,
    /// Top-level declarations, ordered by first token.
    root_scopes: []const Decl,
    /// Variable declarations ordered by name, with `vars_by_name` pointing
    /// into ranges of them.
    named_vars: []const Decl,
    vars_by_name: std.StringHashMapUnmanaged(Range),
    /// Root declarations keyed by name. Keys point into the module source.
    roots: std.StringHashMapUnmanaged(RootDecl),
    /// Container members keyed by their container node and name.
    members: std.HashMapUnmanaged(MemberKey, RootDecl, MemberKeyContext, 80),

    pub const Decl = struct {
        node: Ast.Node.Index,
        first: Ast.TokenIndex,
        last: Ast.TokenIndex,
    };

    pub const RootDecl = struct {
        node: Ast.Node.Index,
        name_token: Ast.TokenIndex,
    };

    pub const Range = struct {
        start: u32,
        len: u32,
    };

    pub const MemberKey = struct {
        container: Ast.Node.Index,
        name: []const u8,
    };

    const MemberKeyContext = struct {
        pub fn hash(_: MemberKeyContext, key: MemberKey) u64 {
            var h: std.hash.Wyhash = .init(@backingInt(key.container));
            h.update(key.name);
            return h.final();
        }

        pub fn eql(_: MemberKeyContext, a: MemberKey, b: MemberKey) bool {
            return a.container == b.container and std.mem.eql(u8, a.name, b.name);
        }
    };

    const NamedVar = struct {
        name: []const u8,
        decl: Decl,
    };

    fn init(allocator: Allocator, tree: *const Ast) Allocator.Error!DeclIndex {
        var scopes: std.ArrayList(Decl) = .empty;
        errdefer scopes.deinit(allocator);
        var variables: std.ArrayList(Decl) = .empty;
        errdefer variables.deinit(allocator);
        var named: std.ArrayList(NamedVar) = .empty;
        defer named.deinit(allocator);
        for (tree.nodes.items(.tag), 0..) |tag, i| {
            const decls = switch (tag) {
                .fn_decl, .test_decl => &scopes,
                .simple_var_decl,
                .aligned_var_decl,
                .local_var_decl,
                .global_var_decl,
                => &variables,
                else => continue,
            };
            const node: Ast.Node.Index = @fromBackingInt(@intCast(i));
            const decl: Decl = .{
                .node = node,
                .first = tree.firstToken(node),
                .last = tree.lastToken(node),
            };
            try decls.append(allocator, decl);
            if (decls == &variables) {
                const var_decl = tree.fullVarDecl(node) orelse continue;
                try named.append(allocator, .{
                    .name = token_text.text(tree, var_decl.ast.mut_token + 1),
                    .decl = decl,
                });
            }
        }

        std.mem.sort(NamedVar, named.items, {}, namedVarLessThan);
        var named_vars: std.ArrayList(Decl) = .empty;
        errdefer named_vars.deinit(allocator);
        try named_vars.ensureTotalCapacity(allocator, named.items.len);
        var vars_by_name: std.StringHashMapUnmanaged(Range) = .empty;
        errdefer vars_by_name.deinit(allocator);
        var i: usize = 0;
        while (i < named.items.len) {
            const name = named.items[i].name;
            const start = named_vars.items.len;
            while (i < named.items.len and std.mem.eql(u8, named.items[i].name, name)) : (i += 1) {
                named_vars.appendAssumeCapacity(named.items[i].decl);
            }
            try vars_by_name.put(allocator, name, .{
                .start = @intCast(start),
                .len = @intCast(named_vars.items.len - start),
            });
        }

        var root_scopes: std.ArrayList(Decl) = .empty;
        errdefer root_scopes.deinit(allocator);
        for (tree.rootDecls()) |decl| {
            try root_scopes.append(allocator, .{
                .node = decl,
                .first = tree.firstToken(decl),
                .last = tree.lastToken(decl),
            });
        }
        std.mem.sort(Decl, root_scopes.items, {}, declFirstLessThan);

        var members: std.HashMapUnmanaged(MemberKey, RootDecl, MemberKeyContext, 80) = .empty;
        errdefer members.deinit(allocator);
        for (tree.nodes.items(.tag), 0..) |tag, node_index| {
            const container_tag = switch (tag) {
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
            if (!container_tag) continue;
            const container_node: Ast.Node.Index = @fromBackingInt(@intCast(node_index));
            var cbuf: [2]Ast.Node.Index = undefined;
            const full = tree.fullContainerDecl(&cbuf, container_node) orelse continue;
            for (full.ast.members) |member| {
                const name_token: Ast.TokenIndex = switch (tree.nodeTag(member)) {
                    .fn_decl => blk: {
                        var fbuf: [1]Ast.Node.Index = undefined;
                        const proto = tree.fullFnProto(&fbuf, member) orelse continue;
                        break :blk proto.name_token orelse continue;
                    },
                    .simple_var_decl,
                    .aligned_var_decl,
                    .local_var_decl,
                    .global_var_decl,
                    => blk: {
                        const var_decl = tree.fullVarDecl(member) orelse continue;
                        break :blk var_decl.ast.mut_token + 1;
                    },
                    else => continue,
                };
                const name = token_text.text(tree, name_token);
                const key: MemberKey = .{ .container = container_node, .name = name };
                if (members.contains(key)) continue;
                try members.put(allocator, key, .{ .node = member, .name_token = name_token });
            }
        }

        var roots: std.StringHashMapUnmanaged(RootDecl) = .empty;
        errdefer roots.deinit(allocator);
        for (tree.rootDecls()) |decl| {
            const name_token: Ast.TokenIndex = switch (tree.nodeTag(decl)) {
                .fn_decl => blk: {
                    var buf: [1]Ast.Node.Index = undefined;
                    const proto = tree.fullFnProto(&buf, decl) orelse continue;
                    break :blk proto.name_token orelse continue;
                },
                .simple_var_decl, .aligned_var_decl, .local_var_decl, .global_var_decl => blk: {
                    const var_decl = tree.fullVarDecl(decl) orelse continue;
                    break :blk var_decl.ast.mut_token + 1;
                },
                else => continue,
            };
            const name = token_text.text(tree, name_token);
            if (roots.contains(name)) continue;
            try roots.put(allocator, name, .{ .node = decl, .name_token = name_token });
        }
        const owned_scopes = try scopes.toOwnedSlice(allocator);
        errdefer allocator.free(owned_scopes);
        const owned_root_scopes = try root_scopes.toOwnedSlice(allocator);
        errdefer allocator.free(owned_root_scopes);
        return .{
            .scopes = owned_scopes,
            .variables = try variables.toOwnedSlice(allocator),
            .root_scopes = owned_root_scopes,
            .named_vars = try named_vars.toOwnedSlice(allocator),
            .vars_by_name = vars_by_name,
            .roots = roots,
            .members = members,
        };
    }

    fn deinit(self: *DeclIndex, allocator: Allocator) void {
        self.members.deinit(allocator);
        self.roots.deinit(allocator);
        self.vars_by_name.deinit(allocator);
        allocator.free(self.named_vars);
        allocator.free(self.root_scopes);
        allocator.free(self.scopes);
        allocator.free(self.variables);
        self.* = undefined;
    }

    /// Variable declarations with `name`, in source order.
    pub fn varsNamed(self: *const DeclIndex, name: []const u8) []const Decl {
        const range = self.vars_by_name.get(name) orelse return &.{};
        return self.named_vars[range.start..][0..range.len];
    }

    /// The first named member declared directly in `container`.
    pub fn findMember(
        self: *const DeclIndex,
        container: Ast.Node.Index,
        name: []const u8,
    ) ?RootDecl {
        return self.members.get(.{ .container = container, .name = name });
    }

    /// The top-level declaration that contains `token`, or null.
    pub fn enclosingRootScope(self: *const DeclIndex, token: Ast.TokenIndex) ?Decl {
        var lo: usize = 0;
        var hi: usize = self.root_scopes.len;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            if (self.root_scopes[mid].first <= token) {
                lo = mid + 1;
            } else {
                hi = mid;
            }
        }
        if (lo == 0) return null;
        const candidate = self.root_scopes[lo - 1];
        if (token > candidate.last) return null;
        return candidate;
    }
};

fn namedVarLessThan(_: void, lhs: DeclIndex.NamedVar, rhs: DeclIndex.NamedVar) bool {
    const order = std.mem.order(u8, lhs.name, rhs.name);
    if (order != .eq) return order == .lt;
    return lhs.decl.first < rhs.decl.first;
}

fn declFirstLessThan(_: void, lhs: DeclIndex.Decl, rhs: DeclIndex.Decl) bool {
    return lhs.first < rhs.first;
}

pub fn init(
    allocator: Allocator,
    io: Io,
    root_source: []const u8,
    zig_lib_path: ?[]const u8,
) !ModuleGraph {
    return initEnv(allocator, io, root_source, zig_lib_path, null);
}

/// `init` with an environment map, so package imports can find the Zig
/// package cache (`ZIG_LOCAL_PKG_DIR`, `HOME`) while the root file is parsed.
pub fn initEnv(
    allocator: Allocator,
    io: Io,
    root_source: []const u8,
    zig_lib_path: ?[]const u8,
    environ_map: ?*const std.process.Environ.Map,
) !ModuleGraph {
    const root_dir = Io.Dir.path.dirname(root_source) orelse ".";

    var graph: ModuleGraph = .{
        .allocator = allocator,
        .io = io,
        .zig_lib_path = zig_lib_path,
        .root_dir = root_dir,
        .modules = .empty,
        .modules_by_tree = .empty,
        .canonical_paths = .empty,
        .environ_map = environ_map,
        .project_maps = .empty,
    };

    try graph.addModule(root_source);
    return graph;
}

pub fn deinit(self: *ModuleGraph) void {
    var iter = self.modules.valueIterator();
    while (iter.next()) |entry| {
        const mod = entry.*;
        if (mod.zir) |*zir| zir.deinit(self.allocator);
        if (mod.decl_index) |*index| index.deinit(self.allocator);
        mod.tree.deinit(self.allocator);
        self.allocator.free(mod.source);
        self.allocator.destroy(mod);
    }
    self.modules.deinit(self.allocator);
    self.modules_by_tree.deinit(self.allocator);
    var path_iter = self.canonical_paths.iterator();
    while (path_iter.next()) |entry| {
        self.allocator.free(entry.key_ptr.*);
        self.allocator.free(entry.value_ptr.*);
    }
    self.canonical_paths.deinit(self.allocator);
    var project_it = self.project_maps.iterator();
    while (project_it.next()) |entry| {
        self.allocator.free(entry.key_ptr.*);
        var module_it = entry.value_ptr.modules.iterator();
        while (module_it.next()) |module| {
            self.allocator.free(module.key_ptr.*);
            self.allocator.free(module.value_ptr.*);
        }
        entry.value_ptr.modules.deinit(self.allocator);
    }
    self.project_maps.deinit(self.allocator);
    self.* = undefined;
}

/// Resolves symbolic links in `path` and returns its absolute path. The graph
/// owns the result. Failures are not cached.
pub fn canonicalPath(self: *ModuleGraph, path: []const u8) ![:0]const u8 {
    if (self.canonical_paths.get(path)) |canonical| return canonical;

    const canonical = try Io.Dir.cwd().realPathFileAlloc(self.io, path, self.allocator);
    errdefer self.allocator.free(canonical);
    const key = try self.allocator.dupe(u8, path);
    errdefer self.allocator.free(key);
    try self.canonical_paths.putNoClobber(self.allocator, key, canonical);
    return canonical;
}

pub fn addModulePublic(self: *ModuleGraph, path: []const u8) void {
    // ziglint-ignore: Z026 -- best-effort: linting continues without the module
    self.addModule(path) catch {};
}

/// Replaces the parsed source of an already-loaded module. The fixer calls
/// this between passes so the resolver sees the text it is editing, not the
/// copy on disk. The caller keeps ownership of `source`.
pub fn setModuleSource(
    self: *ModuleGraph,
    module_path: []const u8,
    source: [:0]const u8,
) !void {
    const canonical = try self.canonicalPath(module_path);
    const mod = self.modules.get(canonical) orelse return error.UnknownModule;
    if (std.mem.eql(u8, mod.source, source)) return;

    const owned = try self.allocator.dupeSentinel(u8, source, 0);
    errdefer self.allocator.free(owned);
    const tree: Ast = try .parse(self.allocator, owned, .{});
    if (mod.zir) |*zir| {
        zir.deinit(self.allocator);
        mod.zir = null;
    }
    if (mod.decl_index) |*index| {
        index.deinit(self.allocator);
        mod.decl_index = null;
    }
    _ = self.modules_by_tree.remove(&mod.tree);
    mod.tree.deinit(self.allocator);
    self.allocator.free(mod.source);
    mod.source = owned;
    mod.tree = tree;
    // ziglint-ignore: Z026 -- the name index is an optimization, not correctness
    self.modules_by_tree.put(self.allocator, &mod.tree, mod) catch {};
    try self.addImports(mod);
}

fn addModule(self: *ModuleGraph, path: []const u8) !void {
    const canonical = try self.canonicalPath(path);
    if (self.modules.contains(canonical)) return;

    const source = Io.Dir.cwd().readFileAllocOptions(
        self.io,
        canonical,
        self.allocator,
        .limited(1024 * 1024 * 16),
        .@"1",
        0,
    ) catch |err| {
        std.log.warn("cannot read '{s}': {}", .{ canonical, err });
        return;
    };

    const tree = Ast.parse(self.allocator, source, .{
        .mode = if (std.mem.endsWith(u8, path, ".zon")) .zon else .zig,
    }) catch {
        self.allocator.free(source);
        return;
    };

    // ZIR generation is disabled for performance. It was added in commit 14bbe87 (Jan 2026)
    // to support future control flow analysis (see issue #18), but no rules currently use it.
    // Disabling it provides a ~5x speedup in module graph construction:
    //   - With ZIR:    ~1945ms for build.zig (308 modules)
    //   - Without ZIR: ~377ms for build.zig (308 modules)
    // If control flow analysis is implemented, ZIR can be generated lazily on-demand or
    // re-enabled here by uncommenting the code below:
    //
    // const zir: ?Zir = if (tree.errors.len == 0)
    //     AstGen.generate(self.allocator, tree) catch |err| blk: {
    //         std.log.warn("ZIR generation failed for '{s}': {}", .{ canonical, err });
    //         break :blk null;
    //     }
    // else
    //     null;
    const zir: ?Zir = null;

    const mod = try self.allocator.create(Module);
    mod.* = .{
        .path = canonical,
        .source = source,
        .tree = tree,
        .zir = zir,
    };
    try self.modules.put(self.allocator, canonical, mod);
    // ziglint-ignore: Z026 -- the name index is an optimization, not correctness
    self.modules_by_tree.put(self.allocator, &mod.tree, mod) catch {};

    try self.addImports(mod);
}

/// Recursively add the modules that `mod` imports.
fn addImports(self: *ModuleGraph, mod: *const Module) Allocator.Error!void {
    const imports = try self.extractImports(&mod.tree, mod.path);
    defer self.allocator.free(imports);

    for (imports) |import_path| {
        defer self.allocator.free(import_path);
        self.addModule(import_path) catch continue;
    }
}

fn extractImports(self: *ModuleGraph, tree: *const Ast, module_path: []const u8) ![][]const u8 {
    var imports: std.ArrayList([]const u8) = .empty;
    errdefer {
        for (imports.items) |p| self.allocator.free(p);
        imports.deinit(self.allocator);
    }

    for (tree.rootDecls()) |node| {
        try self.collectImportsFromNode(tree, node, module_path, &imports);
    }

    return imports.toOwnedSlice(self.allocator);
}

fn collectImportsFromNode(
    self: *ModuleGraph,
    tree: *const Ast,
    node: Ast.Node.Index,
    module_path: []const u8,
    imports: *std.ArrayList([]const u8),
) !void {
    const tag = tree.nodeTag(node);

    switch (tag) {
        .simple_var_decl, .aligned_var_decl, .local_var_decl, .global_var_decl => {
            const var_decl = tree.fullVarDecl(node) orelse return;
            const init_node = var_decl.ast.init_node.unwrap() orelse return;
            try self.checkForImport(tree, init_node, module_path, imports);
        },
        .fn_decl => {
            const data = tree.nodeData(node).node_and_node;
            try self.collectImportsFromNode(tree, data[0], module_path, imports);
            try self.collectImportsFromNode(tree, data[1], module_path, imports);
        },
        .block, .block_semicolon => {
            var buf: [2]Ast.Node.Index = undefined;
            const stmts = tree.blockStatements(&buf, node) orelse return;
            for (stmts) |stmt| try self.collectImportsFromNode(tree, stmt, module_path, imports);
        },
        .block_two, .block_two_semicolon => {
            const data = tree.nodeData(node).opt_node_and_opt_node;
            if (data[0].unwrap()) |n| try self.collectImportsFromNode(
                tree,
                n,
                module_path,
                imports,
            );
            if (data[1].unwrap()) |n| try self.collectImportsFromNode(
                tree,
                n,
                module_path,
                imports,
            );
        },
        else => {},
    }
}

fn checkForImport(
    self: *ModuleGraph,
    tree: *const Ast,
    node: Ast.Node.Index,
    module_path: []const u8,
    imports: *std.ArrayList([]const u8),
) !void {
    const tag = tree.nodeTag(node);

    // A member import reaches the file through a field access or a call:
    // `const X = @import("x.zig").X;`. Checking only the outer node missed
    // every import spelled this way.
    switch (tag) {
        .field_access => {
            try self.checkForImport(
                tree,
                tree.nodeData(node).node_and_token[0],
                module_path,
                imports,
            );
            return;
        },
        .call, .call_comma, .call_one, .call_one_comma => {
            var buf: [1]Ast.Node.Index = undefined;
            if (tree.fullCall(&buf, node)) |call| {
                try self.checkForImport(tree, call.ast.fn_expr, module_path, imports);
            }
            return;
        },
        .grouped_expression => {
            try self.checkForImport(
                tree,
                tree.nodeData(node).node_and_token[0],
                module_path,
                imports,
            );
            return;
        },
        else => {},
    }

    if (tag != .builtin_call_two and tag != .builtin_call_two_comma and
        tag != .builtin_call and tag != .builtin_call_comma)
    {
        return;
    }

    const main_token = tree.nodeMainToken(node);
    if (!token_text.is(tree, main_token, "@import")) return;

    var buf: [2]Ast.Node.Index = undefined;
    const params = tree.builtinCallParams(&buf, node) orelse return;
    if (params.len == 0) return;

    const arg_token = tree.nodeMainToken(params[0]);
    const raw_path = tree.tokenSlice(arg_token);

    // Strip quotes from string literal
    if (raw_path.len < 2 or raw_path[0] != '"') return;
    const import_str = raw_path[1 .. raw_path.len - 1];

    const resolved = try self.resolveImportPath(import_str, module_path);
    if (resolved) |path| {
        try imports.append(self.allocator, path);
    }
}

pub fn resolveImportPath(
    self: *ModuleGraph,
    import_str: []const u8,
    module_path: []const u8,
) !?[]const u8 {
    // Handle "std" import - add it to the graph but don't recurse into its imports
    if (std.mem.eql(u8, import_str, "std")) {
        const lib_path = self.zig_lib_path orelse return null;
        const path = try Io.Dir.path.join(self.allocator, &.{ lib_path, "std", "std.zig" });
        return path;
    }

    // Handle builtin (skip it)
    if (std.mem.eql(u8, import_str, "builtin")) {
        return null;
    }

    // Skip imports from within the Zig standard library to avoid recursively loading 300+ modules.
    // When linting user code, we typically don't need to parse all of std (e.g., build.zig
    // would trigger loading 308 modules, taking ~900ms for AST parsing alone).
    // This optimization loads only the root std.zig (2 modules total instead of 308).
    const lib_path = self.zig_lib_path orelse "";
    if (lib_path.len > 0 and std.mem.startsWith(u8, module_path, lib_path)) {
        return null;
    }

    // Handle relative .zig imports
    if (std.mem.endsWith(u8, import_str, ".zig")) {
        const module_dir = Io.Dir.path.dirname(module_path) orelse ".";
        const path = try Io.Dir.path.join(self.allocator, &.{ module_dir, import_str });
        return path;
    }

    // A package module name declared in the nearest project's build.zig.
    return self.lookupPackageModule(import_str, module_path);
}

const Tok = struct {
    tag: std.zig.Token.Tag,
    text: []const u8,
};

fn tokenString(tok: Tok) ?[]const u8 {
    if (tok.tag != .string_literal or tok.text.len < 2 or tok.text[0] != '"') return null;
    return tok.text[1 .. tok.text.len - 1];
}

fn tokenizeAll(self: *ModuleGraph, source: [:0]const u8) ![]Tok {
    var tokens: std.ArrayList(Tok) = .empty;
    errdefer tokens.deinit(self.allocator);
    var tokenizer: std.zig.Tokenizer = .init(source);
    while (true) {
        const token = tokenizer.next();
        if (token.tag == .eof) break;
        try tokens.append(self.allocator, .{
            .tag = token.tag,
            .text = source[token.loc.start..token.loc.end],
        });
    }
    return tokens.toOwnedSlice(self.allocator);
}

fn readSmallFile(self: *ModuleGraph, path: []const u8) ?[:0]u8 {
    return Io.Dir.cwd().readFileAllocOptions(
        self.io,
        path,
        self.allocator,
        .limited(1024 * 1024),
        .@"1",
        0,
    ) catch null;
}

fn findProjectRoot(self: *ModuleGraph, module_path: []const u8) !?[]u8 {
    var current = Io.Dir.path.dirname(module_path) orelse return null;
    while (true) {
        const zon_path = try Io.Dir.path.join(self.allocator, &.{ current, "build.zig.zon" });
        defer self.allocator.free(zon_path);
        if (Io.Dir.cwd().access(self.io, zon_path, .{})) |_| {
            const found = try self.allocator.dupe(u8, current);
            return found;
        } else |_| {}

        const parent = Io.Dir.path.dirname(current) orelse break;
        if (parent.len == 0 or std.mem.eql(u8, parent, current)) break;
        current = parent;
    }
    return null;
}

fn lookupPackageModule(
    self: *ModuleGraph,
    import_str: []const u8,
    module_path: []const u8,
) !?[]const u8 {
    const root = try self.findProjectRoot(module_path) orelse return null;
    defer self.allocator.free(root);
    const project = try self.getProjectMap(root);
    const path = project.modules.get(import_str) orelse return null;
    const resolved = try self.allocator.dupe(u8, path);
    return resolved;
}

fn getProjectMap(self: *ModuleGraph, root: []const u8) !*ProjectMap {
    if (self.project_maps.getPtr(root)) |map| return map;

    var map: ProjectMap = .{ .modules = .empty };
    errdefer {
        var it = map.modules.iterator();
        while (it.next()) |entry| {
            self.allocator.free(entry.key_ptr.*);
            self.allocator.free(entry.value_ptr.*);
        }
        map.modules.deinit(self.allocator);
    }

    try self.addBuildModules(root, &map);
    try self.addDependencyModules(root, &map);

    const key = try self.allocator.dupe(u8, root);
    errdefer self.allocator.free(key);
    try self.project_maps.put(self.allocator, key, map);
    return self.project_maps.getPtr(key).?;
}

/// Reads `addModule("name", .{ .root_source_file = b.path("...") })` calls from
/// one build.zig and records the module roots in `map`. Existing entries win,
/// so a project's own module beats a dependency's module of the same name.
fn addBuildModules(self: *ModuleGraph, root: []const u8, map: *ProjectMap) !void {
    const build_path = try Io.Dir.path.join(self.allocator, &.{ root, "build.zig" });
    defer self.allocator.free(build_path);
    const source = self.readSmallFile(build_path) orelse return;
    defer self.allocator.free(source);
    const tokens = try self.tokenizeAll(source);
    defer self.allocator.free(tokens);

    var i: usize = 0;
    while (i + 3 < tokens.len) : (i += 1) {
        if (tokens[i].tag != .identifier or
            !std.mem.eql(u8, tokens[i].text, "addModule")) continue;
        if (tokens[i + 1].tag != .l_paren) continue;
        const module_name = tokenString(tokens[i + 2]) orelse continue;

        var depth: usize = 1;
        var j: usize = i + 3;
        var wants_root = false;
        var root_source: ?[]const u8 = null;
        while (j < tokens.len and depth > 0) : (j += 1) {
            const token = tokens[j];
            if (token.tag == .l_paren) {
                depth += 1;
            } else if (token.tag == .r_paren) {
                depth -= 1;
                if (depth == 0) break;
            }
            if (token.tag == .identifier and
                std.mem.eql(u8, token.text, "root_source_file"))
            {
                wants_root = true;
            } else if (wants_root) {
                if (tokenString(token)) |relative| {
                    root_source = relative;
                    wants_root = false;
                }
            }
        }
        i = j;

        const relative = root_source orelse continue;
        const joined = try Io.Dir.path.join(self.allocator, &.{ root, relative });
        const absolute: []u8 = blk: {
            if (Io.Dir.cwd().realPathFileAlloc(self.io, joined, self.allocator)) |canonical| {
                defer self.allocator.free(canonical);
                break :blk try self.allocator.dupe(u8, canonical);
            } else |_| {
                break :blk try self.allocator.dupe(u8, joined);
            }
        };
        self.allocator.free(joined);
        errdefer self.allocator.free(absolute);

        const owned_name = try self.allocator.dupe(u8, module_name);
        errdefer self.allocator.free(owned_name);
        const entry = try map.modules.getOrPut(self.allocator, owned_name);
        if (entry.found_existing) {
            self.allocator.free(owned_name);
            self.allocator.free(absolute);
            continue;
        }
        entry.key_ptr.* = owned_name;
        entry.value_ptr.* = absolute;
    }
}

/// Adds the modules of each dependency in `build.zig.zon`. Dependencies are
/// located by hash in the repo's `zig-pkg/`, `ZIG_LOCAL_PKG_DIR`, or the Zig
/// package caches under `HOME`.
fn addDependencyModules(self: *ModuleGraph, root: []const u8, map: *ProjectMap) !void {
    const zon_path = try Io.Dir.path.join(self.allocator, &.{ root, "build.zig.zon" });
    defer self.allocator.free(zon_path);
    const source = self.readSmallFile(zon_path) orelse return;
    defer self.allocator.free(source);
    const tokens = try self.tokenizeAll(source);
    defer self.allocator.free(tokens);

    var i: usize = 0;
    while (i + 4 < tokens.len) : (i += 1) {
        const starts_deps = tokens[i].tag == .period and
            tokens[i + 1].tag == .identifier and
            std.mem.eql(u8, tokens[i + 1].text, "dependencies") and
            tokens[i + 2].tag == .equal and
            tokens[i + 3].tag == .period and
            tokens[i + 4].tag == .l_brace;
        if (!starts_deps) continue;
        i += 5;

        var depth: usize = 1;
        while (i < tokens.len and depth > 0) {
            const starts_entry = depth == 1 and i + 4 < tokens.len and
                tokens[i].tag == .period and
                tokens[i + 1].tag == .identifier and
                tokens[i + 2].tag == .equal and
                tokens[i + 3].tag == .period and
                tokens[i + 4].tag == .l_brace;
            if (!starts_entry) {
                if (tokens[i].tag == .l_brace) depth += 1;
                if (tokens[i].tag == .r_brace) depth -= 1;
                i += 1;
                continue;
            }

            const dep_name = tokens[i + 1].text;
            i += 5;
            var entry_depth: usize = 2;
            var hash: ?[]const u8 = null;
            var local_path: ?[]const u8 = null;
            while (i < tokens.len and entry_depth > 1) : (i += 1) {
                const token = tokens[i];
                if (token.tag == .l_brace) entry_depth += 1;
                if (token.tag == .r_brace) entry_depth -= 1;
                if (i + 3 < tokens.len and tokens[i].tag == .period and
                    tokens[i + 1].tag == .identifier and
                    tokens[i + 2].tag == .equal)
                {
                    if (std.mem.eql(u8, tokens[i + 1].text, "hash")) {
                        hash = tokenString(tokens[i + 3]);
                    } else if (std.mem.eql(u8, tokens[i + 1].text, "path")) {
                        local_path = tokenString(tokens[i + 3]);
                    }
                }
            }

            const dep_root = try self.dependencyDir(root, dep_name, hash, local_path);
            if (dep_root) |dir| {
                defer self.allocator.free(dir);
                try self.addBuildModules(dir, map);
            }
        }
        return;
    }
}

fn dependencyDir(
    self: *ModuleGraph,
    project_root: []const u8,
    dep_name: []const u8,
    hash: ?[]const u8,
    local_path: ?[]const u8,
) !?[]const u8 {
    if (local_path) |relative| {
        const joined = try Io.Dir.path.join(self.allocator, &.{ project_root, relative });
        if (self.dirExists(joined)) return joined;
        self.allocator.free(joined);
        return null;
    }
    const dep_hash = hash orelse return null;
    _ = dep_name;

    const local = try Io.Dir.path.join(self.allocator, &.{ project_root, "zig-pkg", dep_hash });
    if (self.dirExists(local)) return local;
    self.allocator.free(local);

    if (self.environ_map) |env| {
        if (env.get("ZIG_LOCAL_PKG_DIR")) |dir| {
            const candidate = try Io.Dir.path.join(self.allocator, &.{ dir, dep_hash });
            if (self.dirExists(candidate)) return candidate;
            self.allocator.free(candidate);
        }
        if (env.get("ZIG_GLOBAL_CACHE_DIR")) |dir| {
            const candidate = try Io.Dir.path.join(self.allocator, &.{ dir, "p", dep_hash });
            if (self.dirExists(candidate)) return candidate;
            self.allocator.free(candidate);
        }
        if (env.get("HOME")) |home| {
            const local_cache = try Io.Dir.path.join(
                self.allocator,
                &.{ home, ".cache", "zig-pkg", dep_hash },
            );
            if (self.dirExists(local_cache)) return local_cache;
            self.allocator.free(local_cache);

            const global_cache = try Io.Dir.path.join(
                self.allocator,
                &.{ home, ".cache", "zig", "p", dep_hash },
            );
            if (self.dirExists(global_cache)) return global_cache;
            self.allocator.free(global_cache);
        }
    }

    const project_cache = try Io.Dir.path.join(
        self.allocator,
        &.{ project_root, ".zig-cache", "p", dep_hash },
    );
    if (self.dirExists(project_cache)) return project_cache;
    self.allocator.free(project_cache);
    return null;
}

fn dirExists(self: *ModuleGraph, path: []const u8) bool {
    Io.Dir.cwd().access(self.io, path, .{}) catch return false;
    return true;
}

pub fn moduleCount(self: *const ModuleGraph) usize {
    return self.modules.count();
}

pub fn getModule(self: *ModuleGraph, path: []const u8) ?*const Module {
    const canonical = self.canonicalPath(path) catch return null;
    return self.modules.get(canonical);
}

/// Indexes a loaded module's declarations. The result is valid until
/// `setModuleSource` changes the module.
pub fn declIndex(self: *ModuleGraph, module: *const Module) Allocator.Error!*const DeclIndex {
    const owned = self.modules.get(module.path).?;
    if (owned.decl_index == null) owned.decl_index = try .init(self.allocator, &owned.tree);
    return &owned.decl_index.?;
}

/// The declaration index for a tree owned by a loaded module, or null when
/// the tree is unknown or the index cannot be allocated.
pub fn declIndexForTree(self: *ModuleGraph, tree: *const Ast) ?*const DeclIndex {
    const module = self.modules_by_tree.get(tree) orelse return null;
    return self.declIndex(module) catch null;
}

pub fn zirCount(self: *const ModuleGraph) usize {
    var count: usize = 0;
    var iter = self.modules.valueIterator();
    while (iter.next()) |mod| {
        if (mod.*.zir != null) count += 1;
    }
    return count;
}

test "parse simple module" {
    const source =
        \\const std = @import("std");
        \\pub fn main() void {}
    ;

    // Write temp file
    var tmp_dir = testing.tmpDir(.{});
    defer tmp_dir.cleanup();

    try tmp_dir.dir.writeFile(testing.io, .{ .sub_path = "main.zig", .data = source });

    const path = try tmp_dir.dir.realPathFileAlloc(testing.io, "main.zig", testing.allocator);
    defer testing.allocator.free(path);

    var graph: ModuleGraph = try .init(testing.allocator, testing.io, path, null);
    defer graph.deinit();

    try testing.expectEqual(1, graph.moduleCount());
}

test "resolve relative import" {
    var tmp_dir = testing.tmpDir(.{});
    defer tmp_dir.cleanup();

    try tmp_dir.dir.writeFile(
        testing.io,
        .{ .sub_path = "main.zig", .data = "const utils = @import(\"utils.zig\");" },
    );
    try tmp_dir.dir.writeFile(
        testing.io,
        .{ .sub_path = "utils.zig", .data = "pub fn helper() void {}" },
    );

    const path = try tmp_dir.dir.realPathFileAlloc(testing.io, "main.zig", testing.allocator);
    defer testing.allocator.free(path);

    var graph: ModuleGraph = try .init(testing.allocator, testing.io, path, null);
    defer graph.deinit();

    try testing.expectEqual(2, graph.moduleCount());
}

test "resolve member import" {
    // `@import("thing.zig").Thing` reaches the file through a field access.
    // Walking only direct `@import` initializers left the module out of the
    // graph when the file was linted on its own.
    var tmp_dir = testing.tmpDir(.{});
    defer tmp_dir.cleanup();

    try tmp_dir.dir.writeFile(
        testing.io,
        .{ .sub_path = "main.zig", .data = "const Thing = @import(\"thing.zig\").Thing;" },
    );
    try tmp_dir.dir.writeFile(
        testing.io,
        .{ .sub_path = "thing.zig", .data = "pub const Thing = struct {};" },
    );

    const path = try tmp_dir.dir.realPathFileAlloc(testing.io, "main.zig", testing.allocator);
    defer testing.allocator.free(path);

    var graph: ModuleGraph = try .init(testing.allocator, testing.io, path, null);
    defer graph.deinit();

    try testing.expectEqual(2, graph.moduleCount());
}

test "handle missing import gracefully" {
    var tmp_dir = testing.tmpDir(.{});
    defer tmp_dir.cleanup();

    try tmp_dir.dir.writeFile(
        testing.io,
        .{ .sub_path = "main.zig", .data = "const missing = @import(\"nonexistent.zig\");" },
    );

    const path = try tmp_dir.dir.realPathFileAlloc(testing.io, "main.zig", testing.allocator);
    defer testing.allocator.free(path);

    var graph: ModuleGraph = try .init(testing.allocator, testing.io, path, null);
    defer graph.deinit();

    try testing.expectEqual(1, graph.moduleCount());
}

test "no duplicate modules" {
    var tmp_dir = testing.tmpDir(.{});
    defer tmp_dir.cleanup();

    try tmp_dir.dir.writeFile(testing.io, .{ .sub_path = "main.zig", .data =
        \\const a = @import("shared.zig");
        \\const b = @import("other.zig");
    });
    try tmp_dir.dir.writeFile(
        testing.io,
        .{ .sub_path = "other.zig", .data = "const shared = @import(\"shared.zig\");" },
    );
    try tmp_dir.dir.writeFile(
        testing.io,
        .{ .sub_path = "shared.zig", .data = "pub const x = 1;" },
    );

    const path = try tmp_dir.dir.realPathFileAlloc(testing.io, "main.zig", testing.allocator);
    defer testing.allocator.free(path);

    var graph: ModuleGraph = try .init(testing.allocator, testing.io, path, null);
    defer graph.deinit();

    // main.zig, other.zig, shared.zig - no duplicates
    try testing.expectEqual(3, graph.moduleCount());
}

// NOTE: These tests are disabled because ZIR generation is disabled for performance.
// See issue #18 and commit 14bbe87. Re-enable these tests if ZIR is needed in the future.
// test "generate ZIR for valid modules" {
//     var tmp_dir = std.testing.tmpDir(.{});
//     defer tmp_dir.cleanup();

//     try tmp_dir.dir.writeFile(std.testing.io, .{
//         .sub_path = "main.zig",
//         .data = "pub fn main() void {}",
//     });

//     const path = try tmp_dir.dir.realPathFileAlloc(
//         std.testing.io,
//         "main.zig",
//         std.testing.allocator,
//     );
//     defer std.testing.allocator.free(path);

//     var graph = try ModuleGraph.init(std.testing.allocator, std.testing.io, path, null);
//     defer graph.deinit();

//     try std.testing.expectEqual(1, graph.moduleCount());
//     try std.testing.expectEqual(1, graph.zirCount());

//     const mod = graph.getModule(path);
//     try std.testing.expect(mod != null);
//     try std.testing.expect(mod.?.zir != null);
// }

// test "skip ZIR for modules with parse errors" {
//     var tmp_dir = std.testing.tmpDir(.{});
//     defer tmp_dir.cleanup();

//     try tmp_dir.dir.writeFile(std.testing.io, .{
//         .sub_path = "main.zig",
//         .data = "fn broken( {}",
//     });

//     const path = try tmp_dir.dir.realPathFileAlloc(
//         std.testing.io,
//         "main.zig",
//         std.testing.allocator,
//     );
//     defer std.testing.allocator.free(path);

//     var graph = try ModuleGraph.init(std.testing.allocator, std.testing.io, path, null);
//     defer graph.deinit();

//     try std.testing.expectEqual(1, graph.moduleCount());
//     try std.testing.expectEqual(0, graph.zirCount());
// }

test "resolve package import from build.zig.zon dependency" {
    var tmp_dir = testing.tmpDir(.{});
    defer tmp_dir.cleanup();

    try tmp_dir.dir.createDirPath(testing.io, "zig-pkg/dep-0.1.0-testhash/src");
    try tmp_dir.dir.writeFile(testing.io, .{
        .sub_path = "zig-pkg/dep-0.1.0-testhash/build.zig",
        .data = "const std = @import(\"std\");\n" ++
            "pub fn build(b: *std.Build) void {\n" ++
            "    _ = b.addModule(\"dep\", .{ .root_source_file = b.path(\"src/root.zig\") });\n" ++
            "}\n",
    });
    try tmp_dir.dir.writeFile(testing.io, .{
        .sub_path = "zig-pkg/dep-0.1.0-testhash/src/root.zig",
        .data = "pub const Thing = struct {};\n",
    });
    try tmp_dir.dir.writeFile(testing.io, .{
        .sub_path = "build.zig.zon",
        .data =
        \\.{
        \\    .name = .app,
        \\    .version = "0.0.0",
        \\    .dependencies = .{
        \\        .dep = .{
        \\            .url = "https://example.com/dep.tar.gz",
        \\            .hash = "dep-0.1.0-testhash",
        \\        },
        \\    },
        \\}
        \\
        ,
    });
    try tmp_dir.dir.writeFile(testing.io, .{
        .sub_path = "main.zig",
        .data = "const dep = @import(\"dep\");\npub fn f() void { _ = dep.Thing; }\n",
    });
    const path = try tmp_dir.dir.realPathFileAlloc(testing.io, "main.zig", testing.allocator);
    defer testing.allocator.free(path);

    var graph: ModuleGraph = try .init(testing.allocator, testing.io, path, null);
    defer graph.deinit();

    try testing.expectEqual(2, graph.moduleCount());
}

test "a loaded module is found after its file is deleted" {
    var tmp_dir = testing.tmpDir(.{});
    defer tmp_dir.cleanup();
    try tmp_dir.dir.writeFile(testing.io, .{ .sub_path = "main.zig", .data = "const x = 1;" });
    const path = try tmp_dir.dir.realPathFileAlloc(testing.io, "main.zig", testing.allocator);
    defer testing.allocator.free(path);

    var graph: ModuleGraph = try .init(testing.allocator, testing.io, path, null);
    defer graph.deinit();
    try tmp_dir.dir.deleteFile(testing.io, "main.zig");

    const module = graph.getModule(path) orelse return error.ModuleNotFound;
    try testing.expectEqualStrings("const x = 1;", module.source);
}

test "declIndex follows a change of the module's source" {
    var tmp_dir = testing.tmpDir(.{});
    defer tmp_dir.cleanup();
    try tmp_dir.dir.writeFile(testing.io, .{
        .sub_path = "main.zig",
        .data = "const a = 1;\nfn f() void {\n    const b = a;\n    _ = b;\n}\n",
    });
    const path = try tmp_dir.dir.realPathFileAlloc(testing.io, "main.zig", testing.allocator);
    defer testing.allocator.free(path);

    var graph: ModuleGraph = try .init(testing.allocator, testing.io, path, null);
    defer graph.deinit();
    const module = graph.getModule(path).?;

    const before = try graph.declIndex(module);
    try testing.expectEqual(1, before.scopes.len);
    try testing.expectEqual(2, before.variables.len);

    try graph.setModuleSource(path, "test {}\nfn f() void {}\n");
    const after = try graph.declIndex(module);
    try testing.expectEqual(2, after.scopes.len);
    try testing.expectEqual(0, after.variables.len);
}

test "declIndex finds variables by name and the enclosing root scope" {
    var tmp_dir = testing.tmpDir(.{});
    defer tmp_dir.cleanup();
    try tmp_dir.dir.writeFile(testing.io, .{
        .sub_path = "main.zig",
        .data = "const A = 1;\n" ++
            "fn f() void {\n    const A = 2;\n    const B = A;\n    _ = B;\n}\n" ++
            "const C = 3;\n",
    });
    const path = try tmp_dir.dir.realPathFileAlloc(testing.io, "main.zig", testing.allocator);
    defer testing.allocator.free(path);

    var graph: ModuleGraph = try .init(testing.allocator, testing.io, path, null);
    defer graph.deinit();
    const module = graph.getModule(path).?;
    const index = try graph.declIndex(module);

    try testing.expectEqual(2, index.varsNamed("A").len);
    try testing.expectEqual(1, index.varsNamed("B").len);
    try testing.expectEqual(1, index.varsNamed("C").len);
    try testing.expectEqual(0, index.varsNamed("nope").len);

    const decl_a = index.varsNamed("A")[0];
    const scope = index.enclosingRootScope(decl_a.first).?;
    try testing.expectEqual(@as(Ast.TokenIndex, 0), scope.first);
}
