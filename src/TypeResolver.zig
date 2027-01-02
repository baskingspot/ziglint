//! Type resolver for semantic analysis.
//!
//! Resolves expression types using ZIR data combined with AST analysis.
//! Tracks variable declarations, follows field access chains, and resolves
//! function return types.

const std = @import("std");
const assert = std.debug.assert;
const print = std.debug.print;
const Io = std.Io;
const mem = std.mem;
const Allocator = mem.Allocator;
const testing = std.testing;
const Ast = std.zig.Ast;
const Zir = std.zig.Zir;

const stdx = @import("stdx");

const ModuleGraph = @import("ModuleGraph.zig");
const token_text = @import("token_text.zig");
const tokenIs = token_text.is;
const tokenText = token_text.text;

const TypeResolver = @This();

pub const MethodKey = struct {
    source: usize,
    container: u32,
    path: []const u8,
    type_name: []const u8,
    name: []const u8,
};

const MethodKeyContext = struct {
    pub fn hash(_: MethodKeyContext, key: MethodKey) u64 {
        var h: std.hash.Wyhash = .init(0);
        h.update(mem.asBytes(&key.source));
        h.update(mem.asBytes(&key.container));
        h.update(key.path);
        h.update(key.type_name);
        h.update(key.name);
        return h.final();
    }

    pub fn eql(_: MethodKeyContext, a: MethodKey, b: MethodKey) bool {
        return a.source == b.source and a.container == b.container and
            mem.eql(u8, a.path, b.path) and
            mem.eql(u8, a.type_name, b.type_name) and
            mem.eql(u8, a.name, b.name);
    }
};

const MethodCache = stdx.swiss.Custom(MethodKeyContext, MethodKey, CachedMethod);

/// General recursive resolution is bounded; type alias paths themselves are
/// walked iteratively. Re-entering an active node or exceeding this guard
/// returns unknown consistently from both `resolveNodeType` and `nodeIsTypeRef`.
const max_resolve_depth = 64;

const ResolveKey = struct {
    tree: *const Ast,
    node: Ast.Node.Index,
};

/// Brent cycle detector over declaration node identities. O(1) memory and no
/// fixed depth cap for iterative alias walks.
const NodeCycle = struct {
    tortoise: Ast.Node.Index,
    power: usize = 1,
    lam: usize = 0,

    fn init(node: Ast.Node.Index) NodeCycle {
        return .{ .tortoise = node };
    }

    fn advance(self: *NodeCycle, node: Ast.Node.Index) bool {
        self.lam += 1;
        if (node == self.tortoise) return true;
        if (self.lam == self.power) {
            self.tortoise = node;
            self.power *= 2;
            self.lam = 0;
        }
        return false;
    }
};

allocator: Allocator,
graph: *ModuleGraph,
/// TypeInfos owned by pointer, slice, and optional children. Method lookup
/// unwraps them, so they must name the pointee instead of being null.
owned_types: std.ArrayList(*TypeInfo),
/// Joined std paths for aliases such as `Io.Timestamp`, owned for the
/// resolver's lifetime.
owned_paths: std.ArrayList([]u8),
/// Memoized method and declaration lookups. `source` is the tree's source
/// pointer for container lookups and 0 for stdlib path lookups.
method_cache: MethodCache,
/// Cached std optimize enum support, decided once per resolver.
optimize_std_supported: ?bool = null,
/// One-entry cache for the declaration index of the tree in use.
last_decl_tree: ?*const Ast,
last_decl_index: ?*const ModuleGraph.DeclIndex,
/// Call stack of nodes being resolved, used to stop general recursion cycles.
resolving: [max_resolve_depth]ResolveKey,
resolving_len: usize,

pub const TypeInfo = union(enum) {
    /// A primitive type like u32, bool, void
    primitive: Primitive,
    /// A type from the standard library (std.fs.File, etc.)
    std_type: StdType,
    /// A user-defined type from the current module or imports
    user_type: UserType,
    /// An instantiation of a function that returns a type, such as
    /// `ArrayList(u8)` or `Map(u16)`.
    type_instance: TypeInstance,
    /// The special 'type' type (for type aliases and comptime type values)
    type_type,
    /// A function type
    function: FunctionType,
    /// A pointer to another type
    pointer: PointerType,
    /// An optional type
    optional: OptionalType,
    /// An error union type
    error_union: ErrorUnionType,
    /// An error set type (error{A, B, C})
    error_set,
    /// A slice type
    slice: SliceType,
    /// An array type
    array: ArrayType,
    /// Type could not be resolved
    unknown,

    pub const Primitive = enum {
        void,
        bool,
        u8,
        u16,
        u32,
        u64,
        u128,
        usize,
        i8,
        i16,
        i32,
        i64,
        i128,
        isize,
        f16,
        f32,
        f64,
        f128,
        comptime_int,
        comptime_float,
        noreturn,
        anyopaque,
    };

    pub const StdType = struct {
        path: []const u8,
    };

    pub const UserType = struct {
        module_path: []const u8,
        name: []const u8,
        kind: Kind,

        pub const Kind = enum {
            /// A named type declared in `module_path`.
            type_decl,
            /// A module import (`@import("x")`): its members are the module's
            /// root declarations, not fields of a type.
            module,
        };
    };

    pub const TypeInstance = struct {
        /// Identity of the instantiation: the type function and its arguments.
        module_path: []const u8,
        name: []const u8,
        fn_node: Ast.Node.Index,
        args_key: []const u8,
        /// The container the type function returns, where methods live.
        container_module_path: []const u8,
        container_node: Ast.Node.Index,
    };

    pub const FunctionType = struct {
        return_type: ?*const TypeInfo,
    };

    pub const PointerType = struct {
        child: ?*const TypeInfo,
        is_const: bool,
    };

    pub const OptionalType = struct {
        child: ?*const TypeInfo,
    };

    pub const ErrorUnionType = struct {
        payload: ?*const TypeInfo,
    };

    pub const SliceType = struct {
        child: ?*const TypeInfo,
    };

    pub const ArrayType = struct {
        child: ?*const TypeInfo,
        len: ?usize,
    };

    pub fn format(
        self: TypeInfo,
        comptime _: []const u8,
        _: std.fmt.FormatOptions,
        writer: anytype,
    ) !void {
        switch (self) {
            .primitive => |p| try writer.print("{s}", .{@tagName(p)}),
            .std_type => |s| try writer.print("std.{s}", .{s.path}),
            .user_type => |u| try writer.print("{s}", .{u.name}),
            .type_instance => |i| try writer.print("{s}({s})", .{ i.name, i.args_key }),
            .type_type => try writer.writeAll("type"),
            .function => try writer.writeAll("fn"),
            .pointer => |p| {
                if (p.is_const) try writer.writeAll("*const ") else try writer.writeAll("*");
                if (p.child) |c| try c.format("", .{}, writer) else try writer.writeAll("?");
            },
            .optional => |o| {
                try writer.writeAll("?");
                if (o.child) |c| try c.format("", .{}, writer) else try writer.writeAll("?");
            },
            .error_union => |e| {
                try writer.writeAll("!");
                if (e.payload) |p| try p.format("", .{}, writer) else try writer.writeAll("?");
            },
            .slice => |s| {
                try writer.writeAll("[]");
                if (s.child) |c| try c.format("", .{}, writer) else try writer.writeAll("?");
            },
            .array => |a| {
                if (a.len) |l| try writer.print("[{}]", .{l}) else try writer.writeAll("[?]");
                if (a.child) |c| try c.format("", .{}, writer) else try writer.writeAll("?");
            },
            .unknown => try writer.writeAll("unknown"),
        }
    }

    pub fn eql(self: TypeInfo, other: TypeInfo) bool {
        const self_tag = std.meta.activeTag(self);
        const other_tag = std.meta.activeTag(other);
        if (self_tag != other_tag) return false;

        return switch (self) {
            .primitive => |p| p == other.primitive,
            .std_type => |s| mem.eql(u8, s.path, other.std_type.path),
            .user_type => |u| mem.eql(u8, u.name, other.user_type.name) and
                mem.eql(u8, u.module_path, other.user_type.module_path) and
                u.kind == other.user_type.kind,
            .type_instance => |i| i.fn_node == other.type_instance.fn_node and
                mem.eql(u8, i.module_path, other.type_instance.module_path) and
                mem.eql(u8, i.args_key, other.type_instance.args_key),
            .type_type => true,
            .function => true,
            .pointer, .optional, .error_union, .slice, .array, .error_set => true,
            .unknown => true,
        };
    }
};

pub fn init(allocator: Allocator, graph: *ModuleGraph) TypeResolver {
    return .{
        .allocator = allocator,
        .graph = graph,
        .owned_types = .empty,
        .owned_paths = .empty,
        .method_cache = .initContext(.{}),
        .resolving = undefined,
        .resolving_len = 0,
        .last_decl_tree = null,
        .last_decl_index = null,
    };
}

/// Enters a node for type resolution. Returns false when the node is already
/// on the stack, which means a declaration chain re-entered itself.
fn enterResolve(self: *TypeResolver, tree: *const Ast, node: Ast.Node.Index) bool {
    assert(self.resolving_len <= self.resolving.len);
    for (self.resolving[0..self.resolving_len]) |key| {
        if (key.tree == tree and key.node == node) return false;
    }
    if (self.resolving_len == self.resolving.len) return false;
    self.resolving[self.resolving_len] = .{ .tree = tree, .node = node };
    self.resolving_len += 1;
    return true;
}

fn leaveResolve(self: *TypeResolver) void {
    assert(self.resolving_len > 0);
    self.resolving_len -= 1;
}

pub const MethodDef = struct {
    module_path: []const u8,
    node: Ast.Node.Index,
    name_token: Ast.TokenIndex,
};

const CachedMethod = union(enum) {
    none,
    def: MethodDef,
};

pub const FieldAccessInfo = struct {
    std_path: ?[]const u8 = null,
    decl: ?MethodDef = null,
};

const RootDecl = ModuleGraph.DeclIndex.RootDecl;

/// Looks up a root declaration through the module's cached name index.
/// Falls back to a linear scan when the tree does not belong to the graph.
fn findRootDecl(self: *TypeResolver, tree: *const Ast, name: []const u8) ?RootDecl {
    if (self.declIndexForTree(tree)) |index| {
        return index.roots.get(name);
    }
    for (tree.rootDecls()) |decl| {
        const name_token: Ast.TokenIndex = switch (tree.nodeTag(decl)) {
            .fn_decl => blk: {
                var buf: [1]Ast.Node.Index = undefined;
                const proto = tree.fullFnProto(&buf, decl) orelse continue;
                break :blk proto.name_token orelse continue;
            },
            .simple_var_decl,
            .aligned_var_decl,
            .local_var_decl,
            .global_var_decl,
            => blk: {
                const var_decl = tree.fullVarDecl(decl) orelse continue;
                break :blk var_decl.ast.mut_token + 1;
            },
            else => continue,
        };
        if (tokenIs(tree, name_token, name)) {
            return .{ .node = decl, .name_token = name_token };
        }
    }
    return null;
}

fn declIndexForTree(self: *TypeResolver, tree: *const Ast) ?*const ModuleGraph.DeclIndex {
    if (self.last_decl_tree == tree) return self.last_decl_index;
    const idx = self.graph.declIndexForTree(tree);
    self.last_decl_tree = tree;
    self.last_decl_index = idx;
    return idx;
}

fn cacheMethod(self: *TypeResolver, key: MethodKey, cached: CachedMethod) void {
    // ziglint-ignore: Z026 -- cache writes are an optimization, not correctness
    self.method_cache.put(self.allocator, key, cached) catch {};
}

pub fn deinit(self: *TypeResolver) void {
    for (self.owned_types.items) |info| self.allocator.destroy(info);
    self.owned_types.deinit(self.allocator);
    for (self.owned_paths.items) |path| self.allocator.free(path);
    self.owned_paths.deinit(self.allocator);
    self.method_cache.deinit(self.allocator);
    self.* = undefined;
}

/// Keeps `info` alive for the resolver's lifetime and hands out a pointer to
/// it. TypeInfo children are optional pointers, and the resolver owns them.
fn ownType(self: *TypeResolver, info: TypeInfo) ?*const TypeInfo {
    const ptr = self.allocator.create(TypeInfo) catch return null;
    ptr.* = info;
    self.owned_types.append(self.allocator, ptr) catch {
        self.allocator.destroy(ptr);
        return null;
    };
    return ptr;
}

/// Resolves the type of an AST node within a module.
/// Whether the loaded std defines lowercase optimize members. Decides once.
pub fn stdOptimizeSupported(self: *TypeResolver) bool {
    if (self.optimize_std_supported) |cached| return cached;
    const optimize_paths = [_][]const u8{
        "lang.Optimize",
        "builtin.Optimize",
        "lang.OptimizeMode",
        "builtin.OptimizeMode",
    };
    var result = true;
    for (optimize_paths) |path| {
        const info: TypeInfo = .{ .std_type = .{ .path = path } };
        if (self.stdTypeHasField(info, "fast")) |has_fast| {
            result = has_fast;
            break;
        }
    }
    self.optimize_std_supported = result;
    return result;
}

pub fn typeOf(self: *TypeResolver, module_path: []const u8, node: Ast.Node.Index) TypeInfo {
    const mod = self.graph.getModule(module_path) orelse return .unknown;
    return self.resolveNodeType(&mod.tree, node, module_path);
}

/// Finds a method definition given a receiver type and method name.
/// For user_type, looks up the method in the type's module.
/// For std_type, resolves the path through stdlib imports to find the type.
pub fn findMethodDef(
    self: *TypeResolver,
    receiver_type: TypeInfo,
    method_name: []const u8,
) ?MethodDef {
    // `self: *Foo` is the usual receiver shape, and pointers and optionals are
    // transparent for method lookup. Without the unwrap, `b.lazyDependency`
    // (receiver `*std.Build`) answered nothing.
    var receiver = receiver_type;
    while (true) {
        receiver = switch (receiver) {
            .pointer => |p| (p.child orelse return null).*,
            .optional => |o| (o.child orelse return null).*,
            else => break,
        };
    }

    switch (receiver) {
        .user_type => |u| {
            return self.findMethodInModule(u.module_path, u.name, method_name);
        },
        .std_type => |s| {
            return self.findMethodInStdlib(s.path, method_name);
        },
        .type_instance => |inst| {
            const mod = self.graph.getModule(inst.container_module_path) orelse return null;
            return self.findMethodInType(
                &mod.tree,
                inst.container_node,
                method_name,
                mod.path,
            );
        },
        else => return null,
    }
}

/// Finds a function definition by name in the given module.
/// Handles both direct function declarations and const aliases to functions.
pub fn findFnInCurrentModule(
    self: *TypeResolver,
    module_path: []const u8,
    fn_name: []const u8,
) ?MethodDef {
    return self.findMethodInFileAsStruct(module_path, fn_name);
}

/// Finds the declaration node for a name in stdlib without following aliases.
/// Used for deprecation checking where the alias itself may be deprecated.
pub fn findStdlibDecl(self: *TypeResolver, path: []const u8, name: []const u8) ?MethodDef {
    const key: MethodKey = .{
        .source = 0,
        .container = 0,
        .path = path,
        .type_name = "",
        .name = name,
    };
    if (self.method_cache.get(key)) |cached| return switch (cached) {
        .none => null,
        .def => |d| d,
    };
    const result = self.findStdlibDeclUncached(path, name);
    const cached: CachedMethod = if (result) |d| .{ .def = d } else .none;
    self.cacheMethod(key, cached);
    return result;
}

fn findStdlibDeclUncached(self: *TypeResolver, path: []const u8, name: []const u8) ?MethodDef {
    const lib_path = self.graph.zig_lib_path orelse return null;

    const std_path = Io.Dir.path.join(
        self.allocator,
        &.{ lib_path, "std", "std.zig" },
    ) catch return null;
    defer self.allocator.free(std_path);

    // For empty path, look directly in std.zig
    if (path.len == 0) {
        self.graph.addModulePublic(std_path);
        const mod = self.graph.getModule(std_path) orelse return null;
        return self.findDeclNodeByName(&mod.tree, name, mod.path);
    }

    // For non-empty paths, follow the path but don't follow the final alias
    var components = mem.splitScalar(u8, path, '.');
    var current_module_path: []const u8 = std_path;
    var owns_path = false;
    defer if (owns_path) self.allocator.free(current_module_path);

    while (components.next()) |component| {
        self.graph.addModulePublic(current_module_path);
        const mod = self.graph.getModule(current_module_path) orelse return null;
        const tree = &mod.tree;

        if (self.findDeclInModule(tree, component, current_module_path)) |result| {
            switch (result) {
                .import_path => |imported| {
                    if (owns_path) self.allocator.free(current_module_path);
                    current_module_path = imported;
                    owns_path = true;
                },
                .type_node => break,
            }
        } else {
            return null;
        }
    }

    self.graph.addModulePublic(current_module_path);
    const mod = self.graph.getModule(current_module_path) orelse return null;
    return self.findDeclNodeByName(&mod.tree, name, mod.path);
}

/// Finds the stdlib declaration aliased by a name in `module_path`.
///
/// `findFnInCurrentModule` follows aliases between local declarations, but
/// cannot follow `const copy = std.mem.copyBackwards;` because the target
/// lives in the stdlib. Returns null when the name is not such an alias.
pub fn findStdlibAliasDecl(
    self: *TypeResolver,
    module_path: []const u8,
    name: []const u8,
) ?MethodDef {
    self.graph.addModulePublic(module_path);
    const mod = self.graph.getModule(module_path) orelse return null;
    const tree = &mod.tree;

    const root = self.findRootDecl(tree, name) orelse return null;
    const decl = root.node;
    const tag = tree.nodeTag(decl);
    if (tag != .simple_var_decl and tag != .aligned_var_decl and
        tag != .local_var_decl and tag != .global_var_decl) return null;

    const var_decl = tree.fullVarDecl(decl) orelse return null;
    const init_node = var_decl.ast.init_node.unwrap() orelse return null;
    if (tree.nodeTag(init_node) != .field_access) return null;

    // buildStdTypePath answers empty when the chain does not start at
    // `std` or one of its aliases.
    const path = self.buildStdTypePath(tree, init_node, module_path);
    if (path.len == 0) return null;

    const dot = mem.findScalarLast(u8, path, '.');
    const parent = if (dot) |i| path[0..i] else "";
    const field_name = if (dot) |i| path[i + 1 ..] else path;
    return self.findStdlibDecl(parent, field_name);
}

/// Finds a root declaration by name without following aliases. Unlike
/// `findFnInCurrentModule`, this returns consts and types as well as
/// functions, which non-call deprecation checks need.
pub fn findModuleDecl(
    self: *TypeResolver,
    module_path: []const u8,
    name: []const u8,
) ?MethodDef {
    self.graph.addModulePublic(module_path);
    const mod = self.graph.getModule(module_path) orelse return null;
    const tree = &mod.tree;
    const root = self.findRootDecl(tree, name) orelse return null;
    return methodDefForDecl(tree, root.node, mod.path);
}

/// Finds a direct member declaration of a container in a loaded module.
pub fn findContainerDecl(
    self: *TypeResolver,
    module_path: []const u8,
    container: Ast.Node.Index,
    name: []const u8,
) ?MethodDef {
    self.graph.addModulePublic(module_path);
    const mod = self.graph.getModule(module_path) orelse return null;
    const decl = self.findDeclNodeInScope(&mod.tree, container, name) orelse return null;
    return methodDefForDecl(&mod.tree, decl, mod.path);
}

/// Resolves an `@import` initializer to a loaded module path owned by the
/// graph. Returns null when the graph cannot map the import.
pub fn resolveImportNodeModule(
    self: *TypeResolver,
    tree: *const Ast,
    init_node: Ast.Node.Index,
    from_module: []const u8,
) ?[]const u8 {
    const main = tree.nodeMainToken(init_node);
    if (!tokenIs(tree, main, "@import")) return null;
    var buf: [2]Ast.Node.Index = undefined;
    const params = tree.builtinCallParams(&buf, init_node) orelse return null;
    if (params.len != 1) return null;
    const raw = tree.tokenSlice(tree.nodeMainToken(params[0]));
    if (raw.len < 2 or raw[0] != '"') return null;
    const import_str = raw[1 .. raw.len - 1];
    const resolved = (self.graph.resolveImportPath(import_str, from_module) catch
        return null) orelse return null;
    defer self.graph.allocator.free(resolved);
    const canonical = self.graph.canonicalPath(resolved) catch return null;
    self.graph.addModulePublic(canonical);
    return canonical;
}

/// Finds the declaration a field access names, without following aliases.
///
/// Used by deprecation checks for non-call references such as
/// `std.debug.runtime_safety`, where the reference is the field access itself
/// and the declaration may be a const or type rather than a method.
pub fn findFieldAccessDecl(
    self: *TypeResolver,
    module_path: []const u8,
    node: Ast.Node.Index,
) ?MethodDef {
    const mod = self.graph.getModule(module_path) orelse return null;
    const tree = &mod.tree;
    if (tree.nodeTag(node) != .field_access) return null;

    const data = tree.nodeData(node).node_and_token;
    const lhs_type = self.resolveNodeType(tree, data[0], module_path);
    const field_name = tokenText(tree, data[1]);
    return self.fieldAccessDeclFromLhs(tree, lhs_type, field_name);
}

fn fieldAccessDeclFromLhs(
    self: *TypeResolver,
    tree: *const Ast,
    lhs_type: TypeInfo,
    field_name: []const u8,
) ?MethodDef {
    _ = tree;
    const scope: StdScope = switch (lhs_type) {
        .std_type => |s| self.resolveStdScopePath(s.path) orelse return null,
        .user_type => |u| blk: {
            self.graph.addModulePublic(u.module_path);
            const target_mod = self.graph.getModule(u.module_path) orelse return null;
            if (u.kind == .module or self.isRootSelfAlias(target_mod.path, u.name)) {
                break :blk .{ .module_path = target_mod.path };
            }
            const type_node = self.findTypeDecl(&target_mod.tree, u.name) orelse return null;
            break :blk .{ .module_path = target_mod.path, .container = type_node };
        },
        .type_instance => |inst| .{
            .module_path = inst.container_module_path,
            .container = inst.container_node,
        },
        else => return null,
    };

    self.graph.addModulePublic(scope.module_path);
    const target_mod = self.graph.getModule(scope.module_path) orelse return null;
    const decl = self.findDeclNodeInScope(&target_mod.tree, scope.container, field_name) orelse
        return null;
    return methodDefForDecl(&target_mod.tree, decl, target_mod.path);
}

fn methodDefForDecl(
    tree: *const Ast,
    decl: Ast.Node.Index,
    module_path: []const u8,
) ?MethodDef {
    const name_token = switch (tree.nodeTag(decl)) {
        .fn_decl => blk: {
            var buf: [1]Ast.Node.Index = undefined;
            const fn_proto = tree.fullFnProto(&buf, decl) orelse return null;
            break :blk fn_proto.name_token orelse return null;
        },
        .simple_var_decl, .aligned_var_decl, .local_var_decl, .global_var_decl => blk: {
            const var_decl = tree.fullVarDecl(decl) orelse return null;
            break :blk var_decl.ast.mut_token + 1;
        },
        else => return null,
    };
    return .{
        .module_path = module_path,
        .node = decl,
        .name_token = name_token,
    };
}

/// Finds a declaration node by name without following aliases.
fn findDeclNodeByName(
    self: *TypeResolver,
    tree: *const Ast,
    name: []const u8,
    module_path: []const u8,
) ?MethodDef {
    const root = self.findRootDecl(tree, name) orelse return null;
    return .{
        .module_path = module_path,
        .node = root.node,
        .name_token = root.name_token,
    };
}

/// Returns true if the given node evaluates to a type rather than an instance.
/// Distinguishes `const Foo = struct{...}` (type) from `const obj: Foo = .{}` (instance).
pub fn isTypeRef(self: *TypeResolver, module_path: []const u8, node: Ast.Node.Index) bool {
    const mod = self.graph.getModule(module_path) orelse return false;
    return self.nodeIsTypeRef(&mod.tree, node, module_path);
}

/// Returns true if field_name is a container-level declaration (const, non-method fn)
/// in the given type, rather than a struct field.
pub fn isContainerLevelDecl(
    self: *TypeResolver,
    receiver_type: TypeInfo,
    field_name: []const u8,
) bool {
    switch (receiver_type) {
        .user_type => |u| {
            const mod = self.graph.getModule(u.module_path) orelse return false;
            return self.isDeclInContainer(&mod.tree, u.name, field_name);
        },
        else => return false,
    }
}

/// True when `node` names a user-defined enum type.
pub fn isEnumType(self: *TypeResolver, module_path: []const u8, node: Ast.Node.Index) bool {
    return switch (self.typeOf(module_path, node)) {
        .user_type => |u| self.isEnumDecl(u.module_path, u.name),
        else => false,
    };
}

fn isEnumDecl(self: *TypeResolver, module_path: []const u8, type_name: []const u8) bool {
    const mod = self.graph.getModule(module_path) orelse return false;
    const tree = &mod.tree;
    const type_node = self.findTypeDecl(tree, type_name) orelse return false;
    if (!isContainerDecl(tree.nodeTag(type_node))) return false;
    var buf: [2]Ast.Node.Index = undefined;
    const container = tree.fullContainerDecl(&buf, type_node) orelse return false;
    return mem.eql(u8, tokenText(tree, container.ast.main_token), "enum");
}

fn isDeclInContainer(
    self: *TypeResolver,
    tree: *const Ast,
    type_name: []const u8,
    decl_name: []const u8,
) bool {
    const type_node = self.findTypeDecl(tree, type_name) orelse return false;
    if (!isContainerDecl(tree.nodeTag(type_node))) return false;

    var buf: [2]Ast.Node.Index = undefined;
    const container = tree.fullContainerDecl(&buf, type_node) orelse return false;

    for (container.ast.members) |member| {
        switch (tree.nodeTag(member)) {
            .fn_decl => {
                var fn_buf: [1]Ast.Node.Index = undefined;
                const fn_proto = tree.fullFnProto(&fn_buf, member) orelse continue;
                const fn_name_token = fn_proto.name_token orelse continue;
                if (!tokenIs(tree, fn_name_token, decl_name)) continue;
                return !fnHasReceiver(tree, fn_proto, type_name);
            },
            .simple_var_decl, .aligned_var_decl, .local_var_decl, .global_var_decl => {
                const var_decl = tree.fullVarDecl(member) orelse continue;
                const name_token = var_decl.ast.mut_token + 1;
                if (tokenIs(tree, name_token, decl_name)) return true;
            },
            else => {},
        }
    }
    return false;
}

fn fnHasReceiver(tree: *const Ast, fn_proto: Ast.full.FnProto, container_name: []const u8) bool {
    var it = fn_proto.iterate(tree);
    const first_param = it.next() orelse return false;
    const type_node = first_param.type_expr orelse return false;
    return isReceiverType(tree, type_node, container_name);
}

fn isReceiverType(tree: *const Ast, node: Ast.Node.Index, container_name: []const u8) bool {
    return switch (tree.nodeTag(node)) {
        .builtin_call_two, .builtin_call_two_comma => mem.eql(
            u8,
            tokenText(tree, tree.nodeMainToken(node)),
            "@This",
        ),
        .ptr_type_aligned, .ptr_type_sentinel, .ptr_type, .ptr_type_bit_range => blk: {
            const ptr_type = tree.fullPtrType(node) orelse break :blk false;
            break :blk isReceiverType(tree, ptr_type.ast.child_type, container_name);
        },
        .identifier => blk: {
            const name = tokenText(tree, tree.nodeMainToken(node));
            break :blk mem.eql(u8, name, "Self") or mem.eql(u8, name, container_name);
        },
        else => false,
    };
}

/// Resolves a stdlib path like "fs.File" to find the method.
/// Follows the import chain: std.zig -> fs.zig -> File type -> method
fn findMethodInStdlib(self: *TypeResolver, path: []const u8, method_name: []const u8) ?MethodDef {
    const key: MethodKey = .{
        .source = 0,
        .container = 1,
        .path = path,
        .type_name = "",
        .name = method_name,
    };
    if (self.method_cache.get(key)) |cached| return switch (cached) {
        .none => null,
        .def => |d| d,
    };
    const result = self.findMethodInStdlibUncached(path, method_name);
    const cached: CachedMethod = if (result) |d| .{ .def = d } else .none;
    self.cacheMethod(key, cached);
    return result;
}

fn findMethodInStdlibUncached(
    self: *TypeResolver,
    path: []const u8,
    method_name: []const u8,
) ?MethodDef {
    const lib_path = self.graph.zig_lib_path orelse return null;

    // Start at std.zig (lib_dir/std/std.zig)
    const std_path = Io.Dir.path.join(
        self.allocator,
        &.{ lib_path, "std", "std.zig" },
    ) catch return null;
    defer self.allocator.free(std_path);

    // For empty path (direct std.X access), look in std.zig directly
    if (path.len == 0) {
        return self.findMethodInFileAsStruct(std_path, method_name);
    }

    // Split path into components (e.g., "fs.File" -> ["fs", "File"])
    var components = mem.splitScalar(u8, path, '.');
    var current_module_path: []const u8 = std_path;
    var owns_path = false;
    defer if (owns_path) self.allocator.free(current_module_path);

    var type_name: ?[]const u8 = null;

    while (components.next()) |component| {
        // Lazy-load stdlib modules on demand
        self.graph.addModulePublic(current_module_path);
        const mod = self.graph.getModule(current_module_path) orelse return null;
        const tree = &mod.tree;

        // Look for this component as a declaration
        if (self.findDeclInModule(tree, component, current_module_path)) |result| {
            switch (result) {
                .import_path => |imported| {
                    // It's an import, follow it
                    if (owns_path) self.allocator.free(current_module_path);
                    current_module_path = imported;
                    owns_path = true;
                },
                .type_node => {
                    // It's a type declaration, this should be the last component
                    type_name = component;
                    break;
                },
            }
        } else {
            return null;
        }
    }

    // If we have a type name, look for the method in that type
    if (type_name) |tn| {
        return self.findMethodInModule(current_module_path, tn, method_name);
    }

    // No explicit type - the module itself might be a file-as-struct (like fs/File.zig)
    return self.findMethodInFileAsStruct(current_module_path, method_name);
}

const DeclResult = union(enum) {
    import_path: []const u8,
    type_node: Ast.Node.Index,
};

/// Finds a declaration in a module and returns either an import path or type node.
fn findDeclInModule(
    self: *TypeResolver,
    tree: *const Ast,
    name: []const u8,
    module_path: []const u8,
) ?DeclResult {
    const root = self.findRootDecl(tree, name) orelse return null;
    const decl_node = root.node;
    const decl_tag = tree.nodeTag(decl_node);
    if (decl_tag != .simple_var_decl and decl_tag != .aligned_var_decl and
        decl_tag != .local_var_decl and decl_tag != .global_var_decl) return null;

    const var_decl = tree.fullVarDecl(decl_node) orelse return null;
    const init_node = var_decl.ast.init_node.unwrap() orelse return null;
    const init_tag = tree.nodeTag(init_node);

    // Check if it's an @import
    if (init_tag == .builtin_call_two or init_tag == .builtin_call_two_comma) {
        const main_token = tree.nodeMainToken(init_node);
        const builtin_name = tokenText(tree, main_token);
        if (mem.eql(u8, builtin_name, "@import")) {
            var buf: [2]Ast.Node.Index = undefined;
            const params = tree.builtinCallParams(&buf, init_node) orelse return null;
            if (params.len == 0) return null;

            const arg_token = tree.nodeMainToken(params[0]);
            const raw_path = tree.tokenSlice(arg_token);
            if (raw_path.len < 2 or raw_path[0] != '"') return null;

            const import_str = raw_path[1 .. raw_path.len - 1];
            if (mem.endsWith(u8, import_str, ".zig")) {
                const module_dir = Io.Dir.path.dirname(module_path) orelse ".";
                const resolved = Io.Dir.path.join(
                    self.allocator,
                    &.{ module_dir, import_str },
                ) catch return null;
                defer self.allocator.free(resolved);
                const canonical = self.graph.canonicalPath(resolved) catch return null;
                const owned = self.allocator.dupe(u8, canonical) catch return null;
                return .{ .import_path = owned };
            }
        }
    }

    // It's a type declaration
    if (isContainerDecl(init_tag)) {
        return .{ .type_node = init_node };
    }
    return null;
}

fn findMethodInModule(
    self: *TypeResolver,
    module_path: []const u8,
    type_name: []const u8,
    method_name: []const u8,
) ?MethodDef {
    const key: MethodKey = .{
        .source = 0,
        .container = 2,
        .path = module_path,
        .type_name = type_name,
        .name = method_name,
    };
    if (self.method_cache.get(key)) |cached| return switch (cached) {
        .none => null,
        .def => |d| d,
    };
    const result = self.findMethodInModuleUncached(module_path, type_name, method_name);
    const cached: CachedMethod = if (result) |d| .{ .def = d } else .none;
    self.cacheMethod(key, cached);
    return result;
}

fn findMethodInModuleUncached(
    self: *TypeResolver,
    module_path: []const u8,
    type_name: []const u8,
    method_name: []const u8,
) ?MethodDef {
    self.graph.addModulePublic(module_path);
    const mod = self.graph.getModule(module_path) orelse return null;
    const tree = &mod.tree;

    const type_node = self.findTypeDecl(tree, type_name) orelse return null;

    // Name the module by the graph's copy of its path: callers may free
    // `module_path` before they use the result.
    return self.findMethodInType(tree, type_node, method_name, mod.path);
}

/// For file-as-struct modules (like fs/File.zig), look for methods in root
/// declarations. Follows root aliases without a depth cap, using Brent's
/// cycle check on declaration names.
fn findMethodInFileAsStruct(
    self: *TypeResolver,
    module_path: []const u8,
    method_name: []const u8,
) ?MethodDef {
    self.graph.addModulePublic(module_path);
    const mod = self.graph.getModule(module_path) orelse return null;
    const tree = &mod.tree;

    var current_name = method_name;
    var cycle: ?NodeCycle = null;
    while (true) {
        const root = self.findRootDecl(tree, current_name) orelse return null;
        if (cycle) |*seen| {
            if (seen.advance(root.node)) return null;
        } else {
            cycle = .init(root.node);
        }
        const decl = root.node;
        const tag = tree.nodeTag(decl);
        if (tag == .fn_decl) {
            return .{
                .module_path = mod.path,
                .node = decl,
                .name_token = root.name_token,
            };
        }
        if (tag != .simple_var_decl and tag != .aligned_var_decl and
            tag != .local_var_decl and tag != .global_var_decl) return null;

        // Handle const declarations (may be aliases to functions)
        const var_decl = tree.fullVarDecl(decl) orelse return null;
        const init_node = var_decl.ast.init_node.unwrap() orelse return null;
        const init_tag = tree.nodeTag(init_node);

        if (init_tag == .fn_decl) {
            // Inline function definition
            var buf: [1]Ast.Node.Index = undefined;
            const fn_proto = tree.fullFnProto(&buf, init_node) orelse return null;
            const fn_name_token = fn_proto.name_token orelse root.name_token;
            return .{
                .module_path = mod.path,
                .node = init_node,
                .name_token = fn_name_token,
            };
        }
        if (init_tag != .identifier) return null;

        // It's an alias like `const ArrayListUnmanaged = ArrayList;`.
        current_name = tokenText(tree, tree.nodeMainToken(init_node));
    }
}

fn findTypeDecl(self: *TypeResolver, tree: *const Ast, type_name: []const u8) ?Ast.Node.Index {
    const root = self.findRootDecl(tree, type_name) orelse return null;
    const decl_node = root.node;
    const decl_tag = tree.nodeTag(decl_node);
    if (decl_tag != .simple_var_decl and decl_tag != .aligned_var_decl and
        decl_tag != .local_var_decl and decl_tag != .global_var_decl) return null;
    const var_decl = tree.fullVarDecl(decl_node) orelse return null;
    return var_decl.ast.init_node.unwrap();
}

fn findMethodInType(
    self: *TypeResolver,
    tree: *const Ast,
    type_node: Ast.Node.Index,
    method_name: []const u8,
    module_path: []const u8,
) ?MethodDef {
    const key: MethodKey = .{
        .source = @intFromPtr(tree.source.ptr),
        .container = @backingInt(type_node),
        .path = "",
        .type_name = "",
        .name = method_name,
    };
    if (self.method_cache.get(key)) |cached| return switch (cached) {
        .none => null,
        .def => |d| d,
    };
    const result = self.findMethodInTypeUncached(tree, type_node, method_name, module_path);
    const cached: CachedMethod = if (result) |d| .{ .def = d } else .none;
    self.cacheMethod(key, cached);
    return result;
}

fn findMethodInTypeUncached(
    self: *TypeResolver,
    tree: *const Ast,
    type_node: Ast.Node.Index,
    method_name: []const u8,
    module_path: []const u8,
) ?MethodDef {
    _ = self;

    const tag = tree.nodeTag(type_node);

    var members_buf: [2]Ast.Node.Index = undefined;
    const members: []const Ast.Node.Index = switch (tag) {
        .container_decl, .container_decl_trailing => blk: {
            const data = tree.nodeData(type_node).extra_range;
            const start: usize = @backingInt(data.start);
            const end: usize = @backingInt(data.end);
            break :blk @ptrCast(tree.extra_data[start..end]);
        },
        .container_decl_two, .container_decl_two_trailing => blk: {
            const data = tree.nodeData(type_node).opt_node_and_opt_node;
            var len: usize = 0;
            if (data[0].unwrap()) |n| {
                members_buf[len] = n;
                len += 1;
            }
            if (data[1].unwrap()) |n| {
                members_buf[len] = n;
                len += 1;
            }
            break :blk members_buf[0..len];
        },
        else => return null,
    };

    for (members) |member| {
        const member_tag = tree.nodeTag(member);
        if (member_tag == .fn_decl) {
            var buf: [1]Ast.Node.Index = undefined;
            const fn_proto = tree.fullFnProto(&buf, member) orelse continue;
            const fn_name_token = fn_proto.name_token orelse continue;
            if (tokenIs(tree, fn_name_token, method_name)) {
                return .{
                    .module_path = module_path,
                    .node = member,
                    .name_token = fn_name_token,
                };
            }
        }
    }

    return null;
}

fn resolveNodeType(
    self: *TypeResolver,
    tree: *const Ast,
    node: Ast.Node.Index,
    module_path: []const u8,
) TypeInfo {
    if (!self.enterResolve(tree, node)) return .unknown;
    defer self.leaveResolve();

    const tag = tree.nodeTag(node);

    return switch (tag) {
        .identifier => self.resolveIdentifier(tree, node, module_path),
        .field_access => self.resolveFieldAccess(tree, node, module_path),
        .builtin_call_two,
        .builtin_call_two_comma,
        .builtin_call,
        .builtin_call_comma,
        => self.resolveBuiltinCall(
            tree,
            node,
            module_path,
        ),
        .call_one, .call_one_comma, .call, .call_comma => self.resolveFunctionCall(
            tree,
            node,
            module_path,
        ),
        .number_literal => self.resolveNumberLiteral(tree, node),
        .string_literal, .multiline_string_literal => .{
            .slice = .{ .child = &.{ .primitive = .u8 } },
        },
        .char_literal => .{ .primitive = .u8 },
        .unreachable_literal => .{ .primitive = .noreturn },
        .simple_var_decl,
        .aligned_var_decl,
        .local_var_decl,
        .global_var_decl,
        => self.resolveVarDecl(
            tree,
            node,
            module_path,
        ),
        .fn_decl => self.resolveFnDecl(tree, node, module_path),
        .optional_type => .{ .optional = .{ .child = self.ownType(self.resolveNodeType(
            tree,
            tree.nodeData(node).node,
            module_path,
        )) } },
        .ptr_type_aligned,
        .ptr_type_sentinel,
        .ptr_type,
        .ptr_type_bit_range,
        => self.resolvePtrType(
            tree,
            node,
            module_path,
        ),
        .error_union => blk: {
            const nodes = tree.nodeData(node).node_and_node;
            break :blk .{ .error_union = .{ .payload = self.ownType(self.resolveNodeType(
                tree,
                nodes[1],
                module_path,
            )) } };
        },
        .error_set_decl, .merge_error_sets => .error_set,
        .array_type, .array_type_sentinel => .{ .array = .{ .child = null, .len = null } },
        else => .unknown,
    };
}

fn resolveIdentifier(
    self: *TypeResolver,
    tree: *const Ast,
    node: Ast.Node.Index,
    module_path: []const u8,
) TypeInfo {
    const main_token = tree.nodeMainToken(node);
    const name = tokenText(tree, main_token);

    if (resolvePrimitiveType(name)) |prim| {
        return .{ .primitive = prim };
    }

    if (mem.eql(u8, name, "type")) {
        return .type_type;
    }

    if (mem.eql(u8, name, "true") or mem.eql(u8, name, "false")) {
        return .{ .primitive = .bool };
    }

    if (mem.eql(u8, name, "null")) {
        return .unknown;
    }

    if (mem.eql(u8, name, "undefined")) {
        return .unknown;
    }

    if (self.findRootDecl(tree, name)) |root| {
        return self.resolveRootIdentifierType(tree, root, module_path);
    }

    // A type alias declared inside a function (or container) is not a root
    // decl. Only names that look like types are worth the scan.
    if (name.len > 0 and std.ascii.isUpper(name[0]) and
        !mem.eql(u8, name, "Self"))
    {
        if (self.resolveLocalAlias(tree, node, name, module_path)) |decl_type| {
            return decl_type;
        }
    }

    return .unknown;
}

/// Resolve a root declaration through an alias chain iteratively. Brent's
/// cycle check bounds memory and detects cycles without consuming recursion
/// depth for each hop.
fn resolveRootIdentifierType(
    self: *TypeResolver,
    tree: *const Ast,
    root: RootDecl,
    module_path: []const u8,
) TypeInfo {
    var current = root;
    var cycle: NodeCycle = .init(root.node);
    while (true) {
        const tag = tree.nodeTag(current.node);
        switch (tag) {
            .simple_var_decl,
            .aligned_var_decl,
            .local_var_decl,
            .global_var_decl,
            => {
                const var_decl = tree.fullVarDecl(current.node) orelse return .unknown;
                if (var_decl.ast.type_node.unwrap()) |type_node| {
                    // An explicitly typed value has the type named by its
                    // annotation; it is not itself a type alias.
                    return self.resolveNodeType(tree, type_node, module_path);
                }

                const init_node = var_decl.ast.init_node.unwrap() orelse return .unknown;
                const init_tag = tree.nodeTag(init_node);
                if (isContainerDecl(init_tag)) {
                    return .{ .user_type = .{
                        .module_path = module_path,
                        .name = tokenText(tree, current.name_token),
                        .kind = .type_decl,
                    } };
                }
                if (init_tag == .builtin_call_two or init_tag == .builtin_call_two_comma) {
                    const main_token = tree.nodeMainToken(init_node);
                    const builtin_name = tokenText(tree, main_token);
                    if (mem.eql(u8, builtin_name, "@This")) {
                        return .{ .user_type = .{
                            .module_path = module_path,
                            .name = tokenText(tree, current.name_token),
                            .kind = .type_decl,
                        } };
                    }
                }
                if (init_tag == .identifier) {
                    const next_name = tokenText(tree, tree.nodeMainToken(init_node));
                    if (self.findRootDecl(tree, next_name)) |next_root| {
                        if (cycle.advance(next_root.node)) return .unknown;
                        current = next_root;
                        continue;
                    }
                }
                return self.resolveNodeType(tree, init_node, module_path);
            },
            .fn_decl => return self.resolveFnDecl(tree, current.node, module_path),
            else => return .unknown,
        }
    }
}

fn resolveLocalAlias(
    self: *TypeResolver,
    tree: *const Ast,
    target_node: Ast.Node.Index,
    name: []const u8,
    module_path: []const u8,
) ?TypeInfo {
    // Search only the top-level declaration that encloses the use site.
    // Two functions can each spell `const U = ...` differently.
    const target_token = tree.nodeMainToken(target_node);
    var scope_first: Ast.TokenIndex = 0;
    var scope_last: Ast.TokenIndex = std.math.maxInt(Ast.TokenIndex);
    const index: ?*const ModuleGraph.DeclIndex = self.declIndexForTree(tree);
    if (index) |idx| {
        if (idx.enclosingRootScope(target_token)) |scope| {
            scope_first = scope.first;
            scope_last = scope.last;
        }
    } else {
        for (tree.rootDecls()) |decl| {
            const first = tree.firstToken(decl);
            const last = tree.lastToken(decl);
            if (target_token >= first and target_token <= last) {
                scope_first = first;
                scope_last = last;
                break;
            }
        }
    }

    var found: ?TypeInfo = null;
    const candidates: []const ModuleGraph.DeclIndex.Decl = if (index) |idx|
        idx.varsNamed(name)
    else
        &.{};
    if (index == null) {
        for (0..tree.nodes.len) |i| {
            const node: Ast.Node.Index = @fromBackingInt(@intCast(i));
            switch (tree.nodeTag(node)) {
                .simple_var_decl, .aligned_var_decl, .local_var_decl, .global_var_decl => {
                    const var_decl = tree.fullVarDecl(node) orelse continue;
                    if (!tokenIs(tree, var_decl.ast.mut_token + 1, name)) continue;
                    if (tree.firstToken(node) < scope_first or tree.lastToken(node) > scope_last) {
                        continue;
                    }
                    if (!self.varDeclIsTypeRef(tree, node, module_path)) continue;
                    const init_node = var_decl.ast.init_node.unwrap() orelse continue;
                    const info = self.resolveNodeType(tree, init_node, module_path);
                    if (info == .unknown) continue;
                    if (found) |prev| {
                        if (!prev.eql(info)) return null;
                    } else {
                        found = info;
                    }
                },
                else => {},
            }
        }
        return found;
    }
    for (candidates) |candidate| {
        if (candidate.first < scope_first or candidate.last > scope_last) continue;
        const var_decl = tree.fullVarDecl(candidate.node) orelse continue;
        if (!self.varDeclIsTypeRef(tree, candidate.node, module_path)) continue;
        const init_node = var_decl.ast.init_node.unwrap() orelse continue;
        const info = self.resolveNodeType(tree, init_node, module_path);
        if (info == .unknown) continue;
        if (found) |prev| {
            // Shadowed aliases with different meanings are not guessed at.
            if (!prev.eql(info)) return null;
        } else {
            found = info;
        }
    }
    return found;
}

fn resolvePrimitiveType(name: []const u8) ?TypeInfo.Primitive {
    const primitives: std.StaticStringMap(TypeInfo.Primitive) = .initComptime(.{
        .{ "void", .void },
        .{ "bool", .bool },
        .{ "u8", .u8 },
        .{ "u16", .u16 },
        .{ "u32", .u32 },
        .{ "u64", .u64 },
        .{ "u128", .u128 },
        .{ "usize", .usize },
        .{ "i8", .i8 },
        .{ "i16", .i16 },
        .{ "i32", .i32 },
        .{ "i64", .i64 },
        .{ "i128", .i128 },
        .{ "isize", .isize },
        .{ "f16", .f16 },
        .{ "f32", .f32 },
        .{ "f64", .f64 },
        .{ "f128", .f128 },
        .{ "comptime_int", .comptime_int },
        .{ "comptime_float", .comptime_float },
        .{ "noreturn", .noreturn },
        .{ "anyopaque", .anyopaque },
    });
    return primitives.get(name);
}

fn resolveVarDecl(
    self: *TypeResolver,
    tree: *const Ast,
    node: Ast.Node.Index,
    module_path: []const u8,
) TypeInfo {
    const var_decl = tree.fullVarDecl(node) orelse return .unknown;
    const name_token = var_decl.ast.mut_token + 1;
    const name = tokenText(tree, name_token);
    return self.resolveVarDeclWithName(tree, node, module_path, name);
}

fn resolveVarDeclWithName(
    self: *TypeResolver,
    tree: *const Ast,
    node: Ast.Node.Index,
    module_path: []const u8,
    decl_name: []const u8,
) TypeInfo {
    const var_decl = tree.fullVarDecl(node) orelse return .unknown;

    if (var_decl.ast.type_node.unwrap()) |type_node| {
        return self.resolveNodeType(tree, type_node, module_path);
    }

    if (var_decl.ast.init_node.unwrap()) |init_node| {
        const init_tag = tree.nodeTag(init_node);
        if (isContainerDecl(init_tag)) {
            return .{ .user_type = .{
                .module_path = module_path,
                .name = decl_name,
                .kind = .type_decl,
            } };
        }
        // Check for @This() - treat as a user type alias for the current module
        if (init_tag == .builtin_call_two or init_tag == .builtin_call_two_comma) {
            const main_token = tree.nodeMainToken(init_node);
            const builtin_name = tokenText(tree, main_token);
            if (mem.eql(u8, builtin_name, "@This")) {
                return .{ .user_type = .{
                    .module_path = module_path,
                    .name = decl_name,
                    .kind = .type_decl,
                } };
            }
        }
        return self.resolveNodeType(tree, init_node, module_path);
    }

    return .unknown;
}

fn isContainerDecl(tag: Ast.Node.Tag) bool {
    return switch (tag) {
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

fn resolveFnDecl(_: *TypeResolver, tree: *const Ast, node: Ast.Node.Index, _: []const u8) TypeInfo {
    var buf: [1]Ast.Node.Index = undefined;
    const fn_proto = tree.fullFnProto(&buf, node) orelse return .unknown;

    if (fn_proto.ast.return_type.unwrap()) |ret_type| {
        const ret_tag = tree.nodeTag(ret_type);
        if (ret_tag == .identifier) {
            const ret_name = tokenText(tree, tree.nodeMainToken(ret_type));
            if (mem.eql(u8, ret_name, "type")) {
                return .type_type;
            }
        }
    }

    return .{ .function = .{ .return_type = null } };
}

/// Resolves a field access and its declaration from one receiver resolution.
pub fn fieldAccessInfo(
    self: *TypeResolver,
    module_path: []const u8,
    node: Ast.Node.Index,
) FieldAccessInfo {
    const mod = self.graph.getModule(module_path) orelse return .{};
    const tree = &mod.tree;
    if (tree.nodeTag(node) != .field_access) return .{};

    const data = tree.nodeData(node).node_and_token;
    const field_name = tokenText(tree, data[1]);
    const lhs_type = self.resolveNodeType(tree, data[0], module_path);
    const field_type = self.resolveFieldAccessWithLhs(tree, node, module_path, lhs_type);
    const std_path: ?[]const u8 = switch (field_type) {
        .std_type => |s| if (s.path.len > 0) s.path else null,
        else => null,
    };
    return .{
        .std_path = std_path,
        .decl = self.fieldAccessDeclFromLhs(tree, lhs_type, field_name),
    };
}

fn resolveFieldAccess(
    self: *TypeResolver,
    tree: *const Ast,
    node: Ast.Node.Index,
    module_path: []const u8,
) TypeInfo {
    const data = tree.nodeData(node).node_and_token;
    const lhs_node = data[0];
    const lhs_type = self.resolveNodeType(tree, lhs_node, module_path);
    return self.resolveFieldAccessWithLhs(tree, node, module_path, lhs_type);
}

fn resolveFieldAccessWithLhs(
    self: *TypeResolver,
    tree: *const Ast,
    node: Ast.Node.Index,
    module_path: []const u8,
    lhs_type: TypeInfo,
) TypeInfo {
    const data = tree.nodeData(node).node_and_token;
    const lhs_node = data[0];
    const field_name = tokenText(tree, data[1]);

    switch (lhs_type) {
        .std_type => |s| {
            // Build the full path: "fs" + "." + "File" = "fs.File"
            if (s.path.len == 0) {
                return .{ .std_type = .{ .path = field_name } };
            }
            // Build the full path from the receiver chain; an aliased std
            // root such as `Io` in `Io.Timestamp` is joined by its resolved
            // std path rather than its source name.
            const full_path = self.buildStdTypePath(tree, node, module_path);
            if (full_path.len == 0) return .unknown;
            return .{ .std_type = .{ .path = full_path } };
        },
        .user_type => |u| {
            // A ".zig" name marks a module import, and a root `@This()` alias
            // is the file-as-struct type: both resolve members through the
            // module's root decls.
            self.graph.addModulePublic(u.module_path);
            if (u.kind == .module or self.isRootSelfAlias(u.module_path, u.name)) {
                if (self.graph.getModule(u.module_path)) |mod| {
                    return self.resolveModuleRootDecl(&mod.tree, field_name, u.module_path);
                }
                return .unknown;
            }
            // A named container: resolve its member declarations.
            if (self.graph.getModule(u.module_path)) |mod| {
                if (self.findTypeDecl(&mod.tree, u.name)) |tn| {
                    if (self.findDeclNodeInScope(&mod.tree, tn, field_name)) |decl| {
                        return self.resolveMemberDecl(&mod.tree, decl, mod.path);
                    }
                }
            }
            // Accessing a field on a user type - could be a nested type
            const full_path = self.buildStdTypePath(tree, node, module_path);
            return .{ .std_type = .{ .path = full_path } };
        },
        .type_instance => |inst| {
            const mod = self.graph.getModule(inst.container_module_path) orelse return .unknown;
            const decl = self.findDeclNodeInScope(&mod.tree, inst.container_node, field_name) orelse
                return .unknown;
            return self.resolveMemberDecl(&mod.tree, decl, mod.path);
        },
        .unknown => {
            const lhs_tag = tree.nodeTag(lhs_node);
            if (lhs_tag == .identifier) {
                const lhs_name = tokenText(tree, tree.nodeMainToken(lhs_node));
                if (mem.eql(u8, lhs_name, "std") or self.isStdImportAlias(tree, lhs_name)) {
                    return .{ .std_type = .{ .path = field_name } };
                }
            }
        },
        else => {},
    }

    return .unknown;
}

fn resolveMemberDecl(
    self: *TypeResolver,
    tree: *const Ast,
    decl: Ast.Node.Index,
    module_path: []const u8,
) TypeInfo {
    switch (tree.nodeTag(decl)) {
        .fn_decl => return self.resolveFnDecl(tree, decl, module_path),
        .simple_var_decl, .aligned_var_decl, .local_var_decl, .global_var_decl => {
            const vd = tree.fullVarDecl(decl) orelse return .unknown;
            if (vd.ast.type_node.unwrap()) |type_node| {
                return self.resolveNodeType(tree, type_node, module_path);
            }
            const init_node = vd.ast.init_node.unwrap() orelse return .unknown;
            if (isContainerDecl(tree.nodeTag(init_node))) {
                const name_token = vd.ast.mut_token + 1;
                return .{ .user_type = .{
                    .module_path = module_path,
                    .name = tokenText(tree, name_token),
                    .kind = .type_decl,
                } };
            }
            return self.resolveNodeType(tree, init_node, module_path);
        },
        else => return .unknown,
    }
}

/// Builds the full path for a std type by walking up the field access chain.
/// For `std.fs.File`, returns "fs.File". A root alias such as `Io` in
/// `const Io = std.Io;` contributes the std path it resolved to, so
/// `Io.Timestamp` returns "Io.Timestamp".
fn buildStdTypePath(
    self: *TypeResolver,
    tree: *const Ast,
    node: Ast.Node.Index,
    module_path: []const u8,
) []const u8 {
    var field_tokens: [16]Ast.TokenIndex = undefined;
    var count: usize = 0;
    var current = node;
    while (count < 16 and tree.nodeTag(current) == .field_access) {
        const data = tree.nodeData(current).node_and_token;
        field_tokens[count] = data[1];
        count += 1;
        current = data[0];
    }
    if (count == 0) return "";

    // The compiler `@import("builtin")` module is not part of the `std`
    // namespace. Treating its path as a std path conflates `builtin.mode`
    // with the deprecated `std.builtin` alias.
    if (self.isBuiltinImportRoot(current, module_path)) return "";

    // A root named `std` or bound directly to `@import("std")` has no prefix;
    // any other root must resolve to a std type, and contributes its path.
    var base: []const u8 = "";
    const root_is_std = if (tree.nodeTag(current) == .identifier) blk: {
        const root_name = tokenText(tree, tree.nodeMainToken(current));
        break :blk mem.eql(u8, root_name, "std") or
            self.isStdImportAlias(tree, root_name);
    } else false;
    if (!root_is_std) {
        switch (self.resolveNodeType(tree, current, module_path)) {
            .std_type => |s| base = s.path,
            else => return "",
        }
    }

    if (base.len > 0) {
        return self.joinStdTypePath(base, tree, field_tokens[0..count]) orelse "";
    }

    // Direct std root: slice the field chain out of the source, from the
    // innermost field token to the end of the outermost.
    const inner = tree.tokenStart(field_tokens[count - 1]);
    const outer_token = field_tokens[0];
    const outer = tree.tokenStart(outer_token) + tokenText(tree, outer_token).len;
    if (outer > inner and outer <= tree.source.len) {
        return tree.source[inner..outer];
    }
    return "";
}

/// Joins a std path prefix and the field chain in root-to-leaf order, owning
/// the result for the resolver's lifetime.
fn joinStdTypePath(
    self: *TypeResolver,
    base: []const u8,
    tree: *const Ast,
    field_tokens: []const Ast.TokenIndex,
) ?[]const u8 {
    var len = base.len;
    for (field_tokens) |token| len += 1 + tokenText(tree, token).len;

    const path = self.allocator.alloc(u8, len) catch return null;
    @memcpy(path[0..base.len], base);
    var offset = base.len;
    var i = field_tokens.len;
    while (i > 0) {
        i -= 1;
        path[offset] = '.';
        offset += 1;
        const field = tokenText(tree, field_tokens[i]);
        @memcpy(path[offset .. offset + field.len], field);
        offset += field.len;
    }
    self.owned_paths.append(self.allocator, path) catch {
        self.allocator.free(path);
        return null;
    };
    return path;
}

/// True when `node` is the compiler builtin module import, directly or
/// through a root declaration alias.
fn isBuiltinImportRoot(
    self: *TypeResolver,
    node: Ast.Node.Index,
    module_path: []const u8,
) bool {
    const mod = self.graph.getModule(module_path) orelse return false;
    const mod_tree = &mod.tree;
    var current = node;
    var depth: u8 = 0;
    while (depth < 4) : (depth += 1) {
        if (isBuiltinImportCall(mod_tree, current)) return true;
        if (mod_tree.nodeTag(current) != .identifier) return false;
        const name = tokenText(mod_tree, mod_tree.nodeMainToken(current));
        var next: ?Ast.Node.Index = null;
        for (mod_tree.rootDecls()) |decl_node| {
            const tag = mod_tree.nodeTag(decl_node);
            if (tag != .simple_var_decl and tag != .aligned_var_decl and
                tag != .local_var_decl and tag != .global_var_decl) continue;
            const var_decl = mod_tree.fullVarDecl(decl_node) orelse continue;
            if (!mem.eql(u8, tokenText(mod_tree, var_decl.ast.mut_token + 1), name)) continue;
            next = var_decl.ast.init_node.unwrap();
            break;
        }
        current = next orelse return false;
    }
    return false;
}

fn isBuiltinImportCall(tree: *const Ast, node: Ast.Node.Index) bool {
    const tag = tree.nodeTag(node);
    if (tag != .builtin_call_two and tag != .builtin_call_two_comma) return false;
    if (!mem.eql(u8, tokenText(tree, tree.nodeMainToken(node)), "@import")) return false;
    var buf: [2]Ast.Node.Index = undefined;
    const params = tree.builtinCallParams(&buf, node) orelse return false;
    if (params.len == 0) return false;
    return mem.eql(u8, tree.tokenSlice(tree.nodeMainToken(params[0])), "\"builtin\"");
}

/// Checks if an identifier is bound to @import("std").
fn isStdImportAlias(self: *TypeResolver, tree: *const Ast, name: []const u8) bool {
    const root = self.findRootDecl(tree, name) orelse return false;
    const decl_node = root.node;
    const decl_tag = tree.nodeTag(decl_node);
    if (decl_tag != .simple_var_decl and decl_tag != .aligned_var_decl and
        decl_tag != .local_var_decl and decl_tag != .global_var_decl) return false;

    const var_decl = tree.fullVarDecl(decl_node) orelse return false;
    const init_node = var_decl.ast.init_node.unwrap() orelse return false;
    const init_tag = tree.nodeTag(init_node);
    if (init_tag != .builtin_call_two and init_tag != .builtin_call_two_comma) return false;

    const main_token = tree.nodeMainToken(init_node);
    const builtin_name = tokenText(tree, main_token);
    if (!mem.eql(u8, builtin_name, "@import")) return false;

    var buf: [2]Ast.Node.Index = undefined;
    const params = tree.builtinCallParams(&buf, init_node) orelse return false;
    if (params.len == 0) return false;

    const arg_token = tree.nodeMainToken(params[0]);
    const raw_path = tree.tokenSlice(arg_token);
    return raw_path.len >= 5 and mem.eql(u8, raw_path, "\"std\"");
}

/// Builtin calls whose result is a type.
///
/// Single source of truth for every builtin-type question: Linter's
/// syntactic checks (Z006 type aliases, the public-types map) and
/// resolveBuiltinCall below all read this list. Verified against the 0.16
/// compiler by probing each name: @Int, @Pointer, @Struct, @Enum, @Union,
/// @Tuple, @Fn, @FieldType, and @EnumLiteral all exist and return types,
/// while @Type was removed in 0.16 (kept here so pre-0.16 code lints clean)
/// and @Float was never accepted. @typeInfo returns a std.builtin.Type
/// value, not a type, so it must stay out of this list.
pub fn isTypeReturningBuiltin(name: []const u8) bool {
    const builtins = [_][]const u8{
        "@This",  "@TypeOf",  "@Vector",    "@Frame", "@EnumLiteral",
        "@Int",   "@Pointer", "@Struct",    "@Enum",  "@Union",
        "@Tuple", "@Fn",      "@FieldType", "@Type",
    };
    for (builtins) |b| {
        if (mem.eql(u8, name, b)) return true;
    }
    return false;
}

fn resolveBuiltinCall(
    self: *TypeResolver,
    tree: *const Ast,
    node: Ast.Node.Index,
    module_path: []const u8,
) TypeInfo {
    const main_token = tree.nodeMainToken(node);
    const builtin_name = tokenText(tree, main_token);

    if (mem.eql(u8, builtin_name, "@import")) {
        var buf: [2]Ast.Node.Index = undefined;
        const params = tree.builtinCallParams(&buf, node) orelse return .unknown;
        if (params.len == 0) return .unknown;

        const arg_token = tree.nodeMainToken(params[0]);
        const raw_path = tree.tokenSlice(arg_token);
        if (raw_path.len < 2 or raw_path[0] != '"') return .unknown;

        const import_str = raw_path[1 .. raw_path.len - 1];

        if (mem.eql(u8, import_str, "std")) {
            return .{ .std_type = .{ .path = "" } };
        }

        if (mem.eql(u8, import_str, "builtin")) {
            return .{ .std_type = .{ .path = "builtin" } };
        }

        if (mem.endsWith(u8, import_str, ".zig")) {
            // Resolve the import against the importing module's directory and
            // borrow the graph's canonical path, so module_path names the
            // imported module — not, as before, the importing one.
            const module_dir = Io.Dir.path.dirname(module_path) orelse ".";
            const joined = Io.Dir.path.join(
                self.allocator,
                &.{ module_dir, import_str },
            ) catch return .unknown;
            defer self.allocator.free(joined);
            // Std modules load on demand; user imports are already loaded.
            self.graph.addModulePublic(joined);
            if (self.graph.getModule(joined)) |mod| {
                // std's own modules import the root as "std.zig". Preserve
                // the std path instead of turning it into a user module.
                if (self.isStdRootModule(mod.path)) {
                    return .{ .std_type = .{ .path = "" } };
                }
                return .{ .user_type = .{
                    .module_path = mod.path,
                    .name = import_str,
                    .kind = .module,
                } };
            }
            return .unknown;
        }

        // A package module named by the nearest build.zig.
        const resolved = self.graph.resolveImportPath(import_str, module_path) catch null;
        if (resolved) |path| {
            defer self.allocator.free(path);
            self.graph.addModulePublic(path);
            if (self.graph.getModule(path)) |mod| {
                return .{ .user_type = .{
                    .module_path = mod.path,
                    .name = import_str,
                    .kind = .module,
                } };
            }
        }
    }

    if (isTypeReturningBuiltin(builtin_name)) {
        return .type_type;
    }

    if (mem.eql(u8, builtin_name, "@as")) {
        var buf: [2]Ast.Node.Index = undefined;
        const params = tree.builtinCallParams(&buf, node) orelse return .unknown;
        if (params.len > 0) {
            return self.resolveNodeType(tree, params[0], module_path);
        }
    }

    return .unknown;
}

fn resolveFunctionCall(
    self: *TypeResolver,
    tree: *const Ast,
    node: Ast.Node.Index,
    module_path: []const u8,
) TypeInfo {
    var buf: [1]Ast.Node.Index = undefined;
    const call = tree.fullCall(&buf, node) orelse return .unknown;
    const fn_expr = call.ast.fn_expr;
    const args_key = callArgsKey(tree, call, node);

    const fn_expr_tag = tree.nodeTag(fn_expr);
    switch (fn_expr_tag) {
        .identifier => {
            const fn_name = tokenText(tree, tree.nodeMainToken(fn_expr));
            return self.resolveCallByName(tree, fn_name, module_path, args_key);
        },
        .field_access => {
            return self.resolveMethodCall(tree, fn_expr, module_path, args_key);
        },
        else => {},
    }

    return .unknown;
}

/// The call's argument text, trimmed, as the identity key of a type-function
/// instantiation. Two `Map(u16)` calls get the same key; `Map(u8)` does not.
fn callArgsKey(tree: *const Ast, call: Ast.full.Call, node: Ast.Node.Index) []const u8 {
    const lparen = call.ast.lparen;
    const start = tree.tokenStart(lparen) + 1;
    const close = tree.lastToken(node);
    if (tree.tokenTag(close) != .r_paren) return "";
    const end = tree.tokenStart(close);
    if (end <= start or end > tree.source.len) return "";
    return mem.trim(u8, tree.source[start..end], &std.ascii.whitespace);
}

fn resolveCallByName(
    self: *TypeResolver,
    tree: *const Ast,
    fn_name: []const u8,
    module_path: []const u8,
    args_key: []const u8,
) TypeInfo {
    const root = self.findRootDecl(tree, fn_name) orelse return .unknown;
    if (tree.nodeTag(root.node) != .fn_decl) return .unknown;
    return self.resolveCallReturn(tree, root.node, module_path, null, args_key);
}

fn resolveMethodCall(
    self: *TypeResolver,
    tree: *const Ast,
    fn_expr: Ast.Node.Index,
    module_path: []const u8,
    args_key: []const u8,
) TypeInfo {
    const data = tree.nodeData(fn_expr).node_and_token;
    const lhs_node = data[0];
    const method_name = tokenText(tree, data[1]);
    const lhs_type = self.resolveNodeType(tree, lhs_node, module_path);

    switch (lhs_type) {
        .user_type => |u| {
            const mod = self.graph.getModule(u.module_path) orelse return .unknown;
            const mod_tree = &mod.tree;
            // A ".zig" name marks a module import: the fn lives at module root
            // (`mod.someFn(...)`), not inside a named container.
            const is_module = u.kind == .module;
            const fn_node = if (is_module)
                self.findFnAtModuleRoot(mod_tree, method_name) orelse return .unknown
            else
                self.findFnInType(mod_tree, u.name, method_name) orelse return .unknown;
            return self.resolveCallReturn(mod_tree, fn_node, u.module_path, lhs_type, args_key);
        },
        .std_type => |s| {
            const decl = self.findStdlibFn(s.path, method_name) orelse return .unknown;
            return self.resolveStdFnCall(decl, lhs_type, args_key);
        },
        .type_instance => |inst| {
            const mod = self.graph.getModule(inst.container_module_path) orelse return .unknown;
            const method = self.findMethodInType(
                &mod.tree,
                inst.container_node,
                method_name,
                mod.path,
            ) orelse return .unknown;
            return self.resolveCallReturn(&mod.tree, method.node, mod.path, lhs_type, args_key);
        },
        else => {},
    }

    return .unknown;
}

/// Resolves what a call returns. A function declared to return `type` is a
/// type function: its call is an instantiation, not the bare `type` value.
fn resolveCallReturn(
    self: *TypeResolver,
    tree: *const Ast,
    fn_node: Ast.Node.Index,
    module_path: []const u8,
    self_type: ?TypeInfo,
    args_key: []const u8,
) TypeInfo {
    var buf: [1]Ast.Node.Index = undefined;
    const fn_proto = tree.fullFnProto(&buf, fn_node) orelse return .unknown;
    if (isTypeReturningFn(tree, fn_proto)) {
        return self.typeInstance(fn_node, module_path, args_key);
    }
    return self.resolveReturnType(tree, fn_proto, module_path, self_type);
}

fn resolveStdFnCall(
    self: *TypeResolver,
    decl: MethodDef,
    self_type: TypeInfo,
    args_key: []const u8,
) TypeInfo {
    self.graph.addModulePublic(decl.module_path);
    const mod = self.graph.getModule(decl.module_path) orelse return .unknown;
    var buf: [1]Ast.Node.Index = undefined;
    const fn_proto = mod.tree.fullFnProto(&buf, decl.node) orelse return .unknown;
    if (isTypeReturningFn(&mod.tree, fn_proto)) {
        return self.typeInstance(decl.node, mod.path, args_key);
    }
    return self.resolveReturnType(&mod.tree, fn_proto, mod.path, self_type);
}

fn isTypeReturningFn(tree: *const Ast, fn_proto: Ast.full.FnProto) bool {
    const ret_node = fn_proto.ast.return_type.unwrap() orelse return false;
    if (tree.nodeTag(ret_node) != .identifier) return false;
    return mem.eql(u8, tokenText(tree, tree.nodeMainToken(ret_node)), "type");
}

fn typeInstance(
    self: *TypeResolver,
    fn_node: Ast.Node.Index,
    module_path: []const u8,
    args_key: []const u8,
) TypeInfo {
    self.graph.addModulePublic(module_path);
    const mod = self.graph.getModule(module_path) orelse return .unknown;
    var buf: [1]Ast.Node.Index = undefined;
    const fn_proto = mod.tree.fullFnProto(&buf, fn_node) orelse return .type_type;
    const name_token = fn_proto.name_token orelse return .type_type;
    const container = self.findReturnedContainer(mod.path, fn_node, 0) orelse return .type_type;
    return .{ .type_instance = .{
        .module_path = mod.path,
        .name = tokenText(&mod.tree, name_token),
        .fn_node = fn_node,
        .args_key = args_key,
        .container_module_path = container.module_path,
        .container_node = container.node,
    } };
}

const ContainerRef = struct {
    module_path: []const u8,
    node: Ast.Node.Index,
};

/// Finds the container a type function returns. A direct `return struct`
/// wins over a conditional delegation like `Aligned`'s recursive retry. When
/// there is no container literal, follow `return OtherTypeFn(...)` chains
/// (`StaticStringMap` -> `StaticStringMapWithEql`, `SipHash64` -> `SipHash`).
fn findReturnedContainer(
    self: *TypeResolver,
    module_path: []const u8,
    fn_node: Ast.Node.Index,
    depth: usize,
) ?ContainerRef {
    if (depth > 8) return null;
    self.graph.addModulePublic(module_path);
    const mod = self.graph.getModule(module_path) orelse return null;
    const tree = &mod.tree;
    if (tree.nodeTag(fn_node) != .fn_decl) return null;
    const body = tree.nodeData(fn_node).node_and_node[1];
    var sbuf: [2]Ast.Node.Index = undefined;
    const stmts = tree.blockStatements(&sbuf, body) orelse return null;

    for (stmts) |stmt| {
        if (tree.nodeTag(stmt) != .@"return") continue;
        const expr = tree.nodeData(stmt).opt_node.unwrap() orelse continue;
        const inner = unwrapGrouped(tree, expr);
        if (isContainerDecl(tree.nodeTag(inner))) {
            return .{ .module_path = mod.path, .node = inner };
        }
    }

    for (stmts) |stmt| {
        if (tree.nodeTag(stmt) != .@"return") continue;
        const expr = tree.nodeData(stmt).opt_node.unwrap() orelse continue;
        const inner = unwrapGrouped(tree, expr);
        var cbuf: [1]Ast.Node.Index = undefined;
        const call = tree.fullCall(&cbuf, inner) orelse continue;
        const callee = self.resolveCalledFn(tree, call.ast.fn_expr, mod.path) orelse continue;
        if (mem.eql(u8, callee.module_path, mod.path) and callee.node == fn_node) continue;
        if (self.findReturnedContainer(callee.module_path, callee.node, depth + 1)) |found| {
            return found;
        }
    }
    return null;
}

fn unwrapGrouped(tree: *const Ast, node: Ast.Node.Index) Ast.Node.Index {
    var current = node;
    while (tree.nodeTag(current) == .grouped_expression) {
        current = tree.nodeData(current).node_and_token[0];
    }
    return current;
}

const FnRef = struct {
    module_path: []const u8,
    node: Ast.Node.Index,
};

fn resolveCalledFn(
    self: *TypeResolver,
    tree: *const Ast,
    fn_expr: Ast.Node.Index,
    module_path: []const u8,
) ?FnRef {
    switch (tree.nodeTag(fn_expr)) {
        .identifier => {
            const name = tokenText(tree, tree.nodeMainToken(fn_expr));
            const node = self.findFnAtModuleRoot(tree, name) orelse return null;
            return .{ .module_path = module_path, .node = node };
        },
        .field_access => {
            const data = tree.nodeData(fn_expr).node_and_token;
            const field_name = tokenText(tree, data[1]);
            const lhs_type = self.resolveNodeType(tree, data[0], module_path);
            switch (lhs_type) {
                .user_type => |u| {
                    if (u.kind == .module) {
                        self.graph.addModulePublic(u.module_path);
                        const mod = self.graph.getModule(u.module_path) orelse return null;
                        const node = self.findFnAtModuleRoot(
                            &mod.tree,
                            field_name,
                        ) orelse return null;
                        return .{ .module_path = mod.path, .node = node };
                    }
                },
                .std_type => |s| {
                    const decl = self.findStdlibFn(s.path, field_name) orelse return null;
                    return .{ .module_path = decl.module_path, .node = decl.node };
                },
                else => {},
            }
        },
        else => {},
    }
    return null;
}

const StdScope = struct {
    module_path: []const u8,
    container: ?Ast.Node.Index = null,
};

fn scopeDecls(
    tree: *const Ast,
    container: ?Ast.Node.Index,
    buf: *[2]Ast.Node.Index,
) []const Ast.Node.Index {
    const c = container orelse return tree.rootDecls();
    const full = tree.fullContainerDecl(buf, c) orelse return &.{};
    return full.ast.members;
}

fn findDeclNodeInScope(
    self: *TypeResolver,
    tree: *const Ast,
    container: ?Ast.Node.Index,
    name: []const u8,
) ?Ast.Node.Index {
    if (container) |c| {
        if (self.declIndexForTree(tree)) |idx| {
            if (idx.findMember(c, name)) |member| return member.node;
            return null;
        }
    } else if (self.findRootDecl(tree, name)) |root| {
        return root.node;
    }
    var buf: [2]Ast.Node.Index = undefined;
    for (scopeDecls(tree, container, &buf)) |decl| {
        switch (tree.nodeTag(decl)) {
            .fn_decl => {
                var fb: [1]Ast.Node.Index = undefined;
                const proto = tree.fullFnProto(&fb, decl) orelse continue;
                const nt = proto.name_token orelse continue;
                if (tokenIs(tree, nt, name)) return decl;
            },
            .simple_var_decl, .aligned_var_decl, .local_var_decl, .global_var_decl => {
                const vd = tree.fullVarDecl(decl) orelse continue;
                if (tokenIs(tree, vd.ast.mut_token + 1, name)) return decl;
            },
            else => {},
        }
    }
    return null;
}

fn findStdlibFn(self: *TypeResolver, path: []const u8, name: []const u8) ?MethodDef {
    const scope = self.resolveStdScopePath(path) orelse return null;
    return self.findFnInScope(scope, name, 0);
}

fn findFnInScope(self: *TypeResolver, scope: StdScope, name: []const u8, depth: usize) ?MethodDef {
    if (depth > 8) return null;
    self.graph.addModulePublic(scope.module_path);
    const mod = self.graph.getModule(scope.module_path) orelse return null;
    const tree = &mod.tree;
    const decl = self.findDeclNodeInScope(tree, scope.container, name) orelse return null;
    switch (tree.nodeTag(decl)) {
        .fn_decl => {
            var fb: [1]Ast.Node.Index = undefined;
            const proto = tree.fullFnProto(&fb, decl) orelse return null;
            const nt = proto.name_token orelse return null;
            return .{
                .module_path = mod.path,
                .node = decl,
                .name_token = nt,
            };
        },
        .simple_var_decl, .aligned_var_decl, .local_var_decl, .global_var_decl => {
            const vd = tree.fullVarDecl(decl) orelse return null;
            const init_node = vd.ast.init_node.unwrap() orelse return null;
            switch (tree.nodeTag(init_node)) {
                .identifier => {
                    const alias = tokenText(tree, tree.nodeMainToken(init_node));
                    return self.findFnInScope(scope, alias, depth + 1);
                },
                .field_access => {
                    const d = tree.nodeData(init_node).node_and_token;
                    const field_name = tokenText(tree, d[1]);
                    const lhs_scope = self.stdScopeOfExpr(tree, mod.path, d[0]) orelse return null;
                    return self.findFnInScope(lhs_scope, field_name, depth + 1);
                },
                else => return null,
            }
        },
        else => return null,
    }
}

fn resolveStdScopePath(self: *TypeResolver, path: []const u8) ?StdScope {
    var scope = self.stdRootScope() orelse return null;
    var it = mem.splitScalar(u8, path, '.');
    while (it.next()) |component| {
        if (component.len == 0) continue;
        scope = self.descendStdScope(scope, component) orelse return null;
    }
    return scope;
}

fn stdRootScope(self: *TypeResolver) ?StdScope {
    const lib_path = self.graph.zig_lib_path orelse return null;
    const std_path = Io.Dir.path.join(
        self.allocator,
        &.{ lib_path, "std", "std.zig" },
    ) catch return null;
    defer self.allocator.free(std_path);
    self.graph.addModulePublic(std_path);
    const mod = self.graph.getModule(std_path) orelse return null;
    return .{ .module_path = mod.path };
}

fn isStdRootModule(self: *TypeResolver, module_path: []const u8) bool {
    const root = self.stdRootScope() orelse return false;
    return mem.eql(u8, module_path, root.module_path);
}

fn descendStdScope(self: *TypeResolver, scope: StdScope, name: []const u8) ?StdScope {
    return self.descendStdScopeDepth(scope, name, 0);
}

fn descendStdScopeDepth(
    self: *TypeResolver,
    scope: StdScope,
    name: []const u8,
    depth: usize,
) ?StdScope {
    if (depth > 8) return null;
    self.graph.addModulePublic(scope.module_path);
    const mod = self.graph.getModule(scope.module_path) orelse return null;
    const tree = &mod.tree;
    const decl = self.findDeclNodeInScope(tree, scope.container, name) orelse return null;
    if (tree.nodeTag(decl) != .simple_var_decl and tree.nodeTag(decl) != .aligned_var_decl and
        tree.nodeTag(decl) != .local_var_decl and tree.nodeTag(decl) != .global_var_decl)
    {
        return null;
    }
    const vd = tree.fullVarDecl(decl) orelse return null;
    const init_node = vd.ast.init_node.unwrap() orelse return null;
    switch (tree.nodeTag(init_node)) {
        .builtin_call_two, .builtin_call_two_comma => {
            const main = tree.nodeMainToken(init_node);
            const builtin_name = tokenText(tree, main);
            if (mem.eql(u8, builtin_name, "@This")) {
                return .{ .module_path = mod.path };
            }
            if (!mem.eql(u8, builtin_name, "@import")) return null;
            var ib: [2]Ast.Node.Index = undefined;
            const params = tree.builtinCallParams(&ib, init_node) orelse return null;
            if (params.len == 0) return null;
            const raw = tree.tokenSlice(tree.nodeMainToken(params[0]));
            if (raw.len < 4 or raw[0] != '"' or
                !mem.endsWith(u8, raw, ".zig\"")) return null;
            const import_str = raw[1 .. raw.len - 1];
            const dir = Io.Dir.path.dirname(mod.path) orelse ".";
            const joined = Io.Dir.path.join(
                self.allocator,
                &.{ dir, import_str },
            ) catch return null;
            defer self.allocator.free(joined);
            self.graph.addModulePublic(joined);
            const imported = self.graph.getModule(joined) orelse return null;
            return .{ .module_path = imported.path };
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
        => return .{ .module_path = mod.path, .container = init_node },
        .identifier => {
            const alias = tokenText(tree, tree.nodeMainToken(init_node));
            return self.descendStdScopeDepth(scope, alias, depth + 1);
        },
        .field_access => {
            const d = tree.nodeData(init_node).node_and_token;
            const field_name = tokenText(tree, d[1]);
            const lhs_scope = self.stdScopeOfExpr(tree, mod.path, d[0]) orelse return null;
            return self.descendStdScopeDepth(lhs_scope, field_name, depth + 1);
        },
        else => return null,
    }
}

fn stdScopeOfExpr(
    self: *TypeResolver,
    tree: *const Ast,
    module_path: []const u8,
    node: Ast.Node.Index,
) ?StdScope {
    const info = self.resolveNodeType(tree, node, module_path);
    switch (info) {
        .user_type => |u| {
            self.graph.addModulePublic(u.module_path);
            const mod = self.graph.getModule(u.module_path) orelse return null;
            if (u.kind == .module or self.isRootSelfAlias(mod.path, u.name)) {
                return .{ .module_path = mod.path };
            }
            const tn = self.findTypeDecl(&mod.tree, u.name) orelse return null;
            return .{ .module_path = mod.path, .container = tn };
        },
        .std_type => |s| return self.resolveStdScopePath(s.path),
        else => return null,
    }
}

/// Resolve `name` declared at module root — a type alias (`pub const Foo =
/// struct {...}`), a value decl, or a function — for `mod.name` member access
/// where the receiver is a module import.
fn resolveModuleRootDecl(
    self: *TypeResolver,
    tree: *const Ast,
    name: []const u8,
    module_path: []const u8,
) TypeInfo {
    const root = self.findRootDecl(tree, name) orelse return .unknown;
    const decl_node = root.node;
    switch (tree.nodeTag(decl_node)) {
        .simple_var_decl, .aligned_var_decl, .local_var_decl, .global_var_decl => {
            const var_decl = tree.fullVarDecl(decl_node) orelse return .unknown;
            const init_node = var_decl.ast.init_node.unwrap() orelse return .unknown;
            // A container decl names a type in this module.
            if (isContainerDecl(tree.nodeTag(init_node))) {
                return .{ .user_type = .{
                    .module_path = module_path,
                    .name = name,
                    .kind = .type_decl,
                } };
            }
            return self.resolveNodeType(tree, init_node, module_path);
        },
        .fn_decl => return self.resolveFnDecl(tree, decl_node, module_path),
        else => return .unknown,
    }
}

fn findFnAtModuleRoot(self: *TypeResolver, tree: *const Ast, fn_name: []const u8) ?Ast.Node.Index {
    const root = self.findRootDecl(tree, fn_name) orelse return null;
    return if (tree.nodeTag(root.node) == .fn_decl) root.node else null;
}

fn findFnInType(
    self: *TypeResolver,
    tree: *const Ast,
    type_name: []const u8,
    fn_name: []const u8,
) ?Ast.Node.Index {
    const root = self.findRootDecl(tree, type_name) orelse return null;
    const decl_node = root.node;
    const decl_tag = tree.nodeTag(decl_node);
    if (decl_tag != .simple_var_decl and decl_tag != .aligned_var_decl and
        decl_tag != .local_var_decl and decl_tag != .global_var_decl) return null;

    const var_decl = tree.fullVarDecl(decl_node) orelse return null;
    const init_node = var_decl.ast.init_node.unwrap() orelse return null;
    // `const Name = @This();` at the file root makes the file a
    // struct whose methods are the root functions.
    if (isThisCall(tree, init_node)) {
        return self.findFnAtModuleRoot(tree, fn_name);
    }
    if (!isContainerDecl(tree.nodeTag(init_node))) return null;

    var members_buf: [2]Ast.Node.Index = undefined;
    const container = tree.fullContainerDecl(&members_buf, init_node) orelse return null;
    for (container.ast.members) |member| {
        if (tree.nodeTag(member) != .fn_decl) continue;
        var fn_buf: [1]Ast.Node.Index = undefined;
        const fn_proto = tree.fullFnProto(&fn_buf, member) orelse continue;
        const fn_name_token = fn_proto.name_token orelse continue;
        if (tokenIs(tree, fn_name_token, fn_name)) {
            return member;
        }
    }
    return null;
}

fn isThisCall(tree: *const Ast, node: Ast.Node.Index) bool {
    return switch (tree.nodeTag(node)) {
        .builtin_call_two, .builtin_call_two_comma => mem.eql(
            u8,
            tokenText(tree, tree.nodeMainToken(node)),
            "@This",
        ),
        else => false,
    };
}

/// True when two resolved types name the same type. A module import
/// (`@import("x.zig")`) and a file-root `const X = @This();` alias both name
/// the file's own struct type, though the resolver spells them differently.
pub fn sameType(self: *TypeResolver, a: TypeInfo, b: TypeInfo) bool {
    if (a.eql(b)) return true;
    if (a == .std_type and b == .user_type) {
        return self.stdTypeMatches(a.std_type.path, b.user_type);
    }
    if (a == .user_type and b == .std_type) {
        return self.stdTypeMatches(b.std_type.path, a.user_type);
    }
    const au = switch (a) {
        .user_type => |u| u,
        else => return false,
    };
    const bu = switch (b) {
        .user_type => |u| u,
        else => return false,
    };
    if (!mem.eql(u8, au.module_path, bu.module_path)) return false;
    if (au.kind == .module) {
        return self.isRootSelfAlias(bu.module_path, bu.name);
    }
    if (bu.kind == .module) {
        return self.isRootSelfAlias(au.module_path, au.name);
    }
    return self.isRootSelfAlias(au.module_path, au.name) and
        self.isRootSelfAlias(bu.module_path, bu.name);
}

/// A std path and a resolved declaration name the same type when the path
/// leads to the same module and either its file-as-struct root or a named
/// container in it.
fn stdTypeMatches(self: *TypeResolver, path: []const u8, u: TypeInfo.UserType) bool {
    const scope = self.resolveStdScopePath(path) orelse return false;
    if (!mem.eql(u8, scope.module_path, u.module_path)) return false;
    if (scope.container != null) {
        const last = if (mem.findScalarLast(u8, path, '.')) |dot|
            path[dot + 1 ..]
        else
            path;
        return mem.eql(u8, last, u.name);
    }
    return self.isRootSelfAlias(scope.module_path, u.name);
}

fn isRootSelfAlias(self: *TypeResolver, module_path: []const u8, name: []const u8) bool {
    const mod = self.graph.getModule(module_path) orelse return false;
    const tree = &mod.tree;
    const root = self.findRootDecl(tree, name) orelse return false;
    const decl_node = root.node;
    switch (tree.nodeTag(decl_node)) {
        .simple_var_decl, .aligned_var_decl, .local_var_decl, .global_var_decl => {
            const var_decl = tree.fullVarDecl(decl_node) orelse return false;
            const init_node = var_decl.ast.init_node.unwrap() orelse return false;
            return isThisCall(tree, init_node);
        },
        else => return false,
    }
}

fn resolveReturnType(
    self: *TypeResolver,
    tree: *const Ast,
    fn_proto: Ast.full.FnProto,
    module_path: []const u8,
    self_type: ?TypeInfo,
) TypeInfo {
    const ret_node = fn_proto.ast.return_type.unwrap() orelse return .unknown;

    // The parser eats the `!` before a fallible return type and does not
    // record it in the AST, so `fn f() !Foo` reaches here as the node for
    // `Foo`. The token before the return type is the only trace of it.
    const first = tree.firstToken(ret_node);
    const payload = self.resolveReturnNode(tree, ret_node, module_path, self_type);
    if (first > 0 and tree.tokenTag(first - 1) == .bang) {
        return .{ .error_union = .{ .payload = self.ownType(payload) } };
    }

    return payload;
}

/// Resolves a return type node. `Self` and `@This()` name `self_type`, which
/// is the called type: a named container, a generic instance, or a module
/// root. Walking through error unions and optionals keeps `Error!Self` and
/// `?Self` bound the same way.
fn resolveReturnNode(
    self: *TypeResolver,
    tree: *const Ast,
    node: Ast.Node.Index,
    module_path: []const u8,
    self_type: ?TypeInfo,
) TypeInfo {
    switch (tree.nodeTag(node)) {
        .error_union => {
            const nodes = tree.nodeData(node).node_and_node;
            const payload = self.resolveReturnNode(tree, nodes[1], module_path, self_type);
            return .{ .error_union = .{ .payload = self.ownType(payload) } };
        },
        .optional_type => {
            const child = self.resolveReturnNode(
                tree,
                tree.nodeData(node).node,
                module_path,
                self_type,
            );
            return .{ .optional = .{ .child = self.ownType(child) } };
        },
        .ptr_type_aligned, .ptr_type_sentinel, .ptr_type, .ptr_type_bit_range => {
            const ptr = tree.fullPtrType(node) orelse return .unknown;
            const child = self.ownType(self.resolveReturnNode(
                tree,
                ptr.ast.child_type,
                module_path,
                self_type,
            ));
            if (tree.tokenTag(tree.nodeMainToken(node)) == .l_bracket) {
                return .{ .slice = .{ .child = child } };
            }
            return .{ .pointer = .{ .child = child, .is_const = false } };
        },
        .identifier => {
            if (self_type) |st| {
                if (mem.eql(u8, tokenText(tree, tree.nodeMainToken(node)), "Self")) {
                    return st;
                }
            }
        },
        .builtin_call_two, .builtin_call_two_comma => {
            if (self_type) |st| {
                if (mem.eql(u8, tokenText(tree, tree.nodeMainToken(node)), "@This")) {
                    return st;
                }
            }
        },
        else => {},
    }
    return self.resolveNodeType(tree, node, module_path);
}

/// Resolves a type node with `Self`/`@This()` bound to the container that
/// encloses `context_node`.
pub fn typeNodeInContext(
    self: *TypeResolver,
    module_path: []const u8,
    node: Ast.Node.Index,
    context_node: Ast.Node.Index,
) TypeInfo {
    const mod = self.graph.getModule(module_path) orelse return .unknown;
    const self_type = self.containerTypeForNode(&mod.tree, context_node, module_path);
    return self.resolveReturnNode(&mod.tree, node, module_path, self_type);
}

/// Resolves a type node with `Self`/`@This()` bound to `self_type`.
pub fn typeNodeWithSelf(
    self: *TypeResolver,
    module_path: []const u8,
    node: Ast.Node.Index,
    self_type: ?TypeInfo,
) TypeInfo {
    const mod = self.graph.getModule(module_path) orelse return .unknown;
    return self.resolveReturnNode(&mod.tree, node, module_path, self_type);
}

/// Resolves the return type of a function declaration, binding `Self` to its
/// enclosing container when there is a named one.
pub fn resolveFnReturnType(
    self: *TypeResolver,
    module_path: []const u8,
    fn_node: Ast.Node.Index,
) TypeInfo {
    const mod = self.graph.getModule(module_path) orelse return .unknown;
    const tree = &mod.tree;
    var buf: [1]Ast.Node.Index = undefined;
    const proto = tree.fullFnProto(&buf, fn_node) orelse return .unknown;
    const self_type = self.containerTypeForNode(tree, fn_node, module_path);
    return self.resolveReturnType(tree, proto, module_path, self_type);
}

/// Whether a resolved std container has a field or enum member. Null means
/// the std source is unavailable, so the caller cannot make a version claim.
pub fn stdTypeHasField(self: *TypeResolver, struct_type: TypeInfo, field_name: []const u8) ?bool {
    const s = switch (struct_type) {
        .std_type => |s| s,
        else => return null,
    };
    const scope = self.resolveStdScopePath(s.path) orelse return null;
    const mod = self.graph.getModule(scope.module_path) orelse return null;
    return findFieldNode(&mod.tree, scope.container, field_name) != null;
}

/// The type of a field declared on `struct_type`, resolved to a TypeInfo.
pub fn fieldType(self: *TypeResolver, struct_type: TypeInfo, field_name: []const u8) TypeInfo {
    switch (struct_type) {
        .std_type => |s| {
            const scope = self.resolveStdScopePath(s.path) orelse return .unknown;
            const mod = self.graph.getModule(scope.module_path) orelse return .unknown;
            const field_node = findFieldNode(&mod.tree, scope.container, field_name) orelse
                return .unknown;
            return self.resolveFieldTypeNode(&mod.tree, field_node, mod.path, struct_type);
        },
        .user_type => |u| {
            self.graph.addModulePublic(u.module_path);
            const mod = self.graph.getModule(u.module_path) orelse return .unknown;
            const tree = &mod.tree;
            const is_root = u.kind == .module or self.isRootSelfAlias(mod.path, u.name);
            const container = if (is_root) null else self.findTypeDecl(tree, u.name);
            const field_node = findFieldNode(tree, container, field_name) orelse return .unknown;
            return self.resolveFieldTypeNode(tree, field_node, mod.path, struct_type);
        },
        .type_instance => |inst| {
            const mod = self.graph.getModule(inst.container_module_path) orelse return .unknown;
            const field_node = findFieldNode(
                &mod.tree,
                inst.container_node,
                field_name,
            ) orelse return .unknown;
            return self.resolveFieldTypeNode(&mod.tree, field_node, mod.path, struct_type);
        },
        else => return .unknown,
    }
}

/// The type of a container-level `const` declaration, when it is a valid
/// target for a decl literal. `Type.init` can become `.init` only when `init`
/// is a `const` declared in `Type` and its type is `Type` itself. A container
/// can also hold constants of other types (`Ssa.no_tie: u32`), which keep the
/// qualified path because the expected type's namespace does not name them.
pub fn declLiteralType(
    self: *TypeResolver,
    receiver_type: TypeInfo,
    decl_name: []const u8,
) TypeInfo {
    switch (receiver_type) {
        .user_type => |u| {
            self.graph.addModulePublic(u.module_path);
            const mod = self.graph.getModule(u.module_path) orelse return .unknown;
            const tree = &mod.tree;
            const is_root = u.kind == .module or self.isRootSelfAlias(mod.path, u.name);
            const container = if (is_root) null else self.findTypeDecl(tree, u.name);
            return self.resolveConstDeclType(
                tree,
                container,
                mod.path,
                decl_name,
                receiver_type,
            );
        },
        .type_instance => |inst| {
            self.graph.addModulePublic(inst.container_module_path);
            const mod = self.graph.getModule(inst.container_module_path) orelse
                return .unknown;
            return self.resolveConstDeclType(
                &mod.tree,
                inst.container_node,
                mod.path,
                decl_name,
                receiver_type,
            );
        },
        else => return .unknown,
    }
}

fn resolveConstDeclType(
    self: *TypeResolver,
    tree: *const Ast,
    container: ?Ast.Node.Index,
    module_path: []const u8,
    decl_name: []const u8,
    self_type: TypeInfo,
) TypeInfo {
    const decl = self.findDeclNodeInScope(tree, container, decl_name) orelse return .unknown;
    const var_decl = tree.fullVarDecl(decl) orelse return .unknown;
    if (!tokenIs(tree, var_decl.ast.mut_token, "const")) {
        return .unknown;
    }
    if (var_decl.ast.type_node.unwrap()) |type_node| {
        return self.resolveReturnNode(tree, type_node, module_path, self_type);
    }
    const init_node = var_decl.ast.init_node.unwrap() orelse return .unknown;
    return self.resolveReturnNode(tree, init_node, module_path, self_type);
}

/// The type of a local variable or parameter named `name` at `target_node`.
pub fn localValueType(
    self: *TypeResolver,
    module_path: []const u8,
    target_node: Ast.Node.Index,
    name: []const u8,
) ?TypeInfo {
    const mod = self.graph.getModule(module_path) orelse return null;
    const tree = &mod.tree;
    const target_token = tree.nodeMainToken(target_node);

    var scope_node: ?Ast.Node.Index = null;
    var best_span: Ast.TokenIndex = std.math.maxInt(Ast.TokenIndex);
    const index = self.graph.declIndex(mod) catch return null;
    for (index.scopes) |decl| {
        if (target_token < decl.first or target_token > decl.last) continue;
        const span = decl.last - decl.first;
        if (span < best_span) {
            best_span = span;
            scope_node = decl.node;
        }
    }
    const scope = scope_node orelse return null;
    const self_type = if (tree.nodeTag(scope) == .fn_decl)
        self.containerTypeForNode(tree, scope, module_path)
    else
        null;

    if (tree.nodeTag(scope) == .fn_decl) {
        var fbuf: [1]Ast.Node.Index = undefined;
        const proto = tree.fullFnProto(&fbuf, scope) orelse return null;
        var params = proto.iterate(tree);
        while (params.next()) |param| {
            const name_token = param.name_token orelse continue;
            if (!tokenIs(tree, name_token, name)) continue;
            const type_expr = param.type_expr orelse return null;
            return self.resolveReturnNode(tree, type_expr, module_path, self_type);
        }
    }

    const fn_first = tree.firstToken(scope);
    const fn_last = tree.lastToken(scope);
    var found: ?TypeInfo = null;
    var found_token: Ast.TokenIndex = 0;
    for (index.variables) |decl| {
        if (decl.first < fn_first or decl.last > fn_last) continue;
        if (decl.first >= target_token or decl.first < found_token) continue;
        const vd = tree.fullVarDecl(decl.node) orelse continue;
        if (!tokenIs(tree, vd.ast.mut_token + 1, name)) continue;
        var info: TypeInfo = .unknown;
        if (vd.ast.type_node.unwrap()) |type_node| {
            info = self.resolveReturnNode(tree, type_node, module_path, self_type);
        } else if (vd.ast.init_node.unwrap()) |init_node| {
            info = self.resolveNodeType(tree, init_node, module_path);
        }
        if (info == .unknown) continue;
        found = info;
        found_token = decl.first;
    }
    return found;
}

fn containerTypeForNode(
    self: *TypeResolver,
    tree: *const Ast,
    node: Ast.Node.Index,
    module_path: []const u8,
) ?TypeInfo {
    const token = tree.nodeMainToken(node);
    for (tree.rootDecls()) |decl| {
        switch (tree.nodeTag(decl)) {
            .simple_var_decl, .aligned_var_decl, .local_var_decl, .global_var_decl => {
                const vd = tree.fullVarDecl(decl) orelse continue;
                const init_node = vd.ast.init_node.unwrap() orelse continue;
                if (!isContainerDecl(tree.nodeTag(init_node))) continue;
                const first = tree.firstToken(init_node);
                const last = tree.lastToken(init_node);
                if (token < first or token > last) continue;
                const name_token = vd.ast.mut_token + 1;
                return .{ .user_type = .{
                    .module_path = module_path,
                    .name = tokenText(tree, name_token),
                    .kind = .type_decl,
                } };
            },
            else => {},
        }
    }
    // File-as-struct: the root type is named by `const Name = @This();`.
    for (tree.rootDecls()) |decl| {
        switch (tree.nodeTag(decl)) {
            .simple_var_decl, .aligned_var_decl, .local_var_decl, .global_var_decl => {
                const vd = tree.fullVarDecl(decl) orelse continue;
                const init_node = vd.ast.init_node.unwrap() orelse continue;
                if (!isThisCall(tree, init_node)) continue;
                return .{ .user_type = .{
                    .module_path = module_path,
                    .name = tokenText(tree, vd.ast.mut_token + 1),
                    .kind = .type_decl,
                } };
            },
            else => {},
        }
    }

    // A method of a container returned by a type function:
    // `fn Storage(...) type { return struct { ... }; }`. Bind `Self` to a
    // symbolic instance of that type function; field lookup and method
    // resolution only need the returned container. The empty argument key is
    // deliberately not equal to any concrete call site.
    for (0..tree.nodes.len) |i| {
        const candidate: Ast.Node.Index = @fromBackingInt(@intCast(i));
        if (tree.nodeTag(candidate) != .fn_decl) continue;
        var fn_buf: [1]Ast.Node.Index = undefined;
        const proto = tree.fullFnProto(&fn_buf, candidate) orelse continue;
        if (!isTypeReturningFn(tree, proto)) continue;
        const container = self.findReturnedContainer(module_path, candidate, 0) orelse continue;
        if (!mem.eql(u8, container.module_path, module_path)) continue;
        const container_first = tree.firstToken(container.node);
        const container_last = tree.lastToken(container.node);
        if (token < container_first or token > container_last) continue;
        const name_token = proto.name_token orelse continue;
        return .{ .type_instance = .{
            .module_path = module_path,
            .name = tokenText(tree, name_token),
            .fn_node = candidate,
            .args_key = "",
            .container_module_path = container.module_path,
            .container_node = container.node,
        } };
    }
    return null;
}

fn findFieldNode(
    tree: *const Ast,
    container: ?Ast.Node.Index,
    field_name: []const u8,
) ?Ast.Node.Index {
    var buf: [2]Ast.Node.Index = undefined;
    for (scopeDecls(tree, container, &buf)) |decl| {
        switch (tree.nodeTag(decl)) {
            .container_field_init, .container_field_align, .container_field => {
                if (mem.eql(u8, tokenText(tree, tree.nodeMainToken(decl)), field_name)) {
                    return decl;
                }
            },
            else => {},
        }
    }
    return null;
}

fn resolveFieldTypeNode(
    self: *TypeResolver,
    tree: *const Ast,
    field_node: Ast.Node.Index,
    module_path: []const u8,
    self_type: TypeInfo,
) TypeInfo {
    const field = tree.fullContainerField(field_node) orelse return .unknown;
    const type_node = field.ast.type_expr.unwrap() orelse return .unknown;
    return self.resolveReturnNode(tree, type_node, module_path, self_type);
}

fn resolvePtrType(
    self: *TypeResolver,
    tree: *const Ast,
    node: Ast.Node.Index,
    module_path: []const u8,
) TypeInfo {
    const main_token = tree.nodeMainToken(node);
    const token_tag = tree.tokenTag(main_token);

    // The child is resolved, not left null: `fn f(self: *Foo)` receivers are
    // the common shape, and method lookup unwraps the pointer to `Foo`.
    const ptr = tree.fullPtrType(node) orelse return .unknown;
    const child = self.ownType(self.resolveNodeType(tree, ptr.ast.child_type, module_path));

    if (token_tag == .l_bracket) {
        return .{ .slice = .{ .child = child } };
    }

    return .{ .pointer = .{ .child = child, .is_const = false } };
}

fn resolveNumberLiteral(_: *TypeResolver, tree: *const Ast, node: Ast.Node.Index) TypeInfo {
    const main_token = tree.nodeMainToken(node);
    const text = tree.tokenSlice(main_token);

    if (mem.find(u8, text, ".") != null or
        mem.find(u8, text, "e") != null or
        mem.find(u8, text, "E") != null)
    {
        return .{ .primitive = .comptime_float };
    }

    return .{ .primitive = .comptime_int };
}

fn nodeIsTypeRef(
    self: *TypeResolver,
    tree: *const Ast,
    node: Ast.Node.Index,
    module_path: []const u8,
) bool {
    if (!self.enterResolve(tree, node)) return false;
    defer self.leaveResolve();

    return switch (tree.nodeTag(node)) {
        .simple_var_decl,
        .aligned_var_decl,
        .local_var_decl,
        .global_var_decl,
        => self.varDeclIsTypeRef(
            tree,
            node,
            module_path,
        ),
        .identifier => self.identifierIsTypeRef(tree, node, module_path),
        .field_access => self.fieldAccessIsTypeRef(tree, node, module_path),
        .builtin_call_two,
        .builtin_call_two_comma,
        .builtin_call,
        .builtin_call_comma,
        => self.builtinCallIsTypeRef(
            tree,
            node,
        ),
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
        .error_set_decl => true,
        .fn_proto, .fn_proto_multi, .fn_proto_one, .fn_proto_simple => true,
        .call_one, .call_one_comma, .call, .call_comma => blk: {
            const type_info = self.resolveFunctionCall(tree, node, module_path);
            break :blk type_info == .type_type or type_info == .type_instance;
        },
        else => false,
    };
}

fn varDeclIsTypeRef(
    self: *TypeResolver,
    tree: *const Ast,
    node: Ast.Node.Index,
    module_path: []const u8,
) bool {
    const var_decl = tree.fullVarDecl(node) orelse return false;
    if (var_decl.ast.type_node.unwrap()) |type_node| {
        if (tree.nodeTag(type_node) == .identifier) {
            return mem.eql(u8, tokenText(tree, tree.nodeMainToken(type_node)), "type");
        }
        return false;
    }
    const init_node = var_decl.ast.init_node.unwrap() orelse return false;
    return self.nodeIsTypeRef(tree, init_node, module_path);
}

fn identifierIsTypeRef(
    self: *TypeResolver,
    tree: *const Ast,
    node: Ast.Node.Index,
    module_path: []const u8,
) bool {
    const name = tokenText(tree, tree.nodeMainToken(node));
    if (resolvePrimitiveType(name) != null) return true;
    if (mem.eql(u8, name, "type")) return true;
    if (self.findRootDecl(tree, name)) |root| {
        switch (tree.nodeTag(root.node)) {
            .simple_var_decl, .aligned_var_decl, .local_var_decl, .global_var_decl => {
                return self.rootVarDeclIsTypeRef(tree, root, module_path);
            },
            else => {},
        }
    }
    if (name.len > 0 and std.ascii.isUpper(name[0]) and !mem.eql(u8, name, "Self")) {
        if (self.resolveLocalAlias(tree, node, name, module_path)) |info| {
            return isTypeInfo(info);
        }
    }
    return false;
}

fn rootVarDeclIsTypeRef(
    self: *TypeResolver,
    tree: *const Ast,
    root: RootDecl,
    module_path: []const u8,
) bool {
    var current = root;
    var cycle: NodeCycle = .init(root.node);
    while (true) {
        const var_decl = tree.fullVarDecl(current.node) orelse return false;
        if (var_decl.ast.type_node.unwrap()) |type_node| {
            // An explicitly typed value is not a type alias unless its type
            // annotation is the `type` keyword.
            if (tree.nodeTag(type_node) == .identifier) {
                return mem.eql(u8, tokenText(tree, tree.nodeMainToken(type_node)), "type");
            }
            return false;
        }
        const init_node = var_decl.ast.init_node.unwrap() orelse return false;
        const init_tag = tree.nodeTag(init_node);
        if (isContainerDecl(init_tag)) return true;
        if (init_tag != .identifier) return self.nodeIsTypeRef(tree, init_node, module_path);

        const next_name = tokenText(tree, tree.nodeMainToken(init_node));
        if (resolvePrimitiveType(next_name) != null or mem.eql(u8, next_name, "type")) return true;
        const next_root = self.findRootDecl(tree, next_name) orelse {
            return self.localAliasIsTypeRef(tree, init_node, next_name, module_path);
        };
        switch (tree.nodeTag(next_root.node)) {
            .simple_var_decl, .aligned_var_decl, .local_var_decl, .global_var_decl => {
                if (cycle.advance(next_root.node)) return false;
                current = next_root;
            },
            else => return self.localAliasIsTypeRef(tree, init_node, next_name, module_path),
        }
    }
}

fn localAliasIsTypeRef(
    self: *TypeResolver,
    tree: *const Ast,
    use_node: Ast.Node.Index,
    name: []const u8,
    module_path: []const u8,
) bool {
    if (name.len == 0 or !std.ascii.isUpper(name[0]) or mem.eql(u8, name, "Self")) {
        return false;
    }
    const info = self.resolveLocalAlias(tree, use_node, name, module_path) orelse return false;
    return isTypeInfo(info);
}

fn isTypeInfo(info: TypeInfo) bool {
    return switch (info) {
        .std_type, .user_type, .type_type, .type_instance => true,
        else => false,
    };
}

fn fieldAccessIsTypeRef(
    self: *TypeResolver,
    tree: *const Ast,
    node: Ast.Node.Index,
    module_path: []const u8,
) bool {
    const data = tree.nodeData(node).node_and_token;
    if (!self.nodeIsTypeRef(tree, data[0], module_path)) return false;
    const field_name = tokenText(tree, data[1]);

    // `State.init` is a value of type State, not the type State: check the
    // member declaration, not the type of the member's value.
    const lhs_type = self.resolveNodeType(tree, data[0], module_path);
    switch (lhs_type) {
        .user_type => |u| {
            self.graph.addModulePublic(u.module_path);
            const mod = self.graph.getModule(u.module_path) orelse return false;
            const is_module = u.kind == .module;
            const is_root = is_module or self.isRootSelfAlias(mod.path, u.name);
            const scope = if (is_root) null else self.findTypeDecl(&mod.tree, u.name);
            if (!is_root and scope == null) return false;
            const decl = self.findDeclNodeInScope(&mod.tree, scope, field_name) orelse return false;
            return self.memberDeclIsType(&mod.tree, decl, mod.path);
        },
        .type_instance => |inst| {
            const mod = self.graph.getModule(inst.container_module_path) orelse return false;
            const decl = self.findDeclNodeInScope(
                &mod.tree,
                inst.container_node,
                field_name,
            ) orelse return false;
            return self.memberDeclIsType(&mod.tree, decl, mod.path);
        },
        else => {},
    }

    const type_info = self.resolveFieldAccess(tree, node, module_path);
    return switch (type_info) {
        .std_type, .user_type, .type_type, .type_instance => true,
        else => false,
    };
}

fn memberDeclIsType(
    self: *TypeResolver,
    tree: *const Ast,
    decl: Ast.Node.Index,
    module_path: []const u8,
) bool {
    return switch (tree.nodeTag(decl)) {
        .simple_var_decl,
        .aligned_var_decl,
        .local_var_decl,
        .global_var_decl,
        => self.varDeclIsTypeRef(tree, decl, module_path),
        else => false,
    };
}

fn builtinCallIsTypeRef(_: *TypeResolver, tree: *const Ast, node: Ast.Node.Index) bool {
    const builtin_name = tokenText(tree, tree.nodeMainToken(node));
    return mem.eql(u8, builtin_name, "@import") or isTypeReturningBuiltin(builtin_name);
}

fn functionAliasChainSource(allocator: Allocator, alias_count: usize) ![:0]u8 {
    var source: std.ArrayList(u8) = .empty;
    defer source.deinit(allocator);
    try source.appendSlice(allocator, "pub fn target() void {}\n");
    var i: usize = 1;
    while (i < alias_count) : (i += 1) {
        const line = try allocator.print("const a{d} = a{d};\n", .{ i, i + 1 });
        defer allocator.free(line);
        try source.appendSlice(allocator, line);
    }
    const last = try allocator.print(
        "const a{d} = target;\n",
        .{alias_count},
    );
    defer allocator.free(last);
    try source.appendSlice(allocator, last);
    return allocator.dupeSentinel(u8, source.items, 0);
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
        "const use = T{d};\n",
        .{alias_count},
    );
    defer allocator.free(use_line);
    try source.appendSlice(allocator, use_line);
    return allocator.dupeSentinel(u8, source.items, 0);
}

test "findFnInCurrentModule: thousands-long alias chain" {
    const source = try functionAliasChainSource(testing.allocator, 2048);
    defer testing.allocator.free(source);

    var tmp_dir = testing.tmpDir(.{});
    defer tmp_dir.cleanup();
    try tmp_dir.dir.writeFile(testing.io, .{ .sub_path = "test.zig", .data = source });
    const path = try tmp_dir.dir.realPathFileAlloc(testing.io, "test.zig", testing.allocator);
    defer testing.allocator.free(path);

    var graph: ModuleGraph = try .init(testing.allocator, testing.io, path, null);
    defer graph.deinit();
    var resolver: TypeResolver = .init(testing.allocator, &graph);
    defer resolver.deinit();

    try testing.expect(resolver.findFnInCurrentModule(path, "a1") != null);
}

test "findFnInCurrentModule: alias cycle terminates" {
    const source =
        \\const a = b;
        \\const b = a;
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

    try testing.expect(resolver.findFnInCurrentModule(path, "a") == null);
}

test "resolveNodeType and isTypeRef agree on a thousands-long type-alias chain" {
    const source = try typeAliasChainSource(testing.allocator, 2048);
    defer testing.allocator.free(source);
    var tmp_dir = testing.tmpDir(.{});
    defer tmp_dir.cleanup();
    try tmp_dir.dir.writeFile(testing.io, .{ .sub_path = "test.zig", .data = source });
    const path = try tmp_dir.dir.realPathFileAlloc(testing.io, "test.zig", testing.allocator);
    defer testing.allocator.free(path);
    var graph: ModuleGraph = try .init(testing.allocator, testing.io, path, null);
    defer graph.deinit();
    var resolver: TypeResolver = .init(testing.allocator, &graph);
    defer resolver.deinit();
    const mod = graph.getModule(path).?;
    const use_decl = mod.tree.fullVarDecl(mod.tree.rootDecls()[mod.tree.rootDecls().len - 1]).?;
    const use_init = use_decl.ast.init_node.unwrap().?;

    try testing.expect(resolver.typeOf(path, use_init) == .user_type);
    try testing.expect(resolver.isTypeRef(path, use_init));
}

test "resolveNodeType and isTypeRef agree on type-alias cycles" {
    const source =
        \\const A = B;
        \\const B = A;
        \\const use = A;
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
    const mod = graph.getModule(path).?;
    const use_decl = mod.tree.fullVarDecl(mod.tree.rootDecls()[2]).?;
    const use_init = use_decl.ast.init_node.unwrap().?;

    try testing.expect(resolver.typeOf(path, use_init) == .unknown);
    try testing.expect(!resolver.isTypeRef(path, use_init));
}

test "resolveNodeType and isTypeRef distinguish explicit typed values" {
    const source =
        \\const T = struct { pub const member = 1; };
        \\const x: T = .{};
        \\const y = x;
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
    const mod = graph.getModule(path).?;
    const root_decls = mod.tree.rootDecls();
    const y_decl = mod.tree.fullVarDecl(root_decls[2]).?;
    const y_init = y_decl.ast.init_node.unwrap().?;

    try testing.expect(resolver.typeOf(path, y_init) == .user_type);
    try testing.expect(!resolver.isTypeRef(path, y_init));
    try testing.expect(resolver.typeOf(path, root_decls[1]) == .user_type);
    try testing.expect(!resolver.isTypeRef(path, root_decls[1]));
}

test "isTypeRef: local alias resolves when root name is not a variable" {
    const source =
        \\const T = struct {};
        \\fn Foo() void {}
        \\fn f() void {
        \\    const Foo = T;
        \\    const value = Foo;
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
    const mod = graph.getModule(path).?;
    var value_init: ?Ast.Node.Index = null;
    for (0..mod.tree.nodes.len) |i| {
        const node: Ast.Node.Index = @fromBackingInt(@intCast(i));
        const var_decl = mod.tree.fullVarDecl(node) orelse continue;
        if (!tokenIs(&mod.tree, var_decl.ast.mut_token + 1, "value")) continue;
        value_init = var_decl.ast.init_node.unwrap();
        break;
    }

    try testing.expect(resolver.isTypeRef(path, value_init.?));
}

test "resolve primitive types" {
    const source = "const x: u32 = 0;";

    var tree: Ast = try .parse(testing.allocator, source, .{});
    defer tree.deinit(testing.allocator);

    var tmp_dir = testing.tmpDir(.{});
    defer tmp_dir.cleanup();

    try tmp_dir.dir.writeFile(testing.io, .{ .sub_path = "test.zig", .data = source });
    const path = try tmp_dir.dir.realPathFileAlloc(testing.io, "test.zig", testing.allocator);
    defer testing.allocator.free(path);

    var graph: ModuleGraph = try .init(testing.allocator, testing.io, path, null);
    defer graph.deinit();

    var resolver: TypeResolver = .init(testing.allocator, &graph);
    defer resolver.deinit();

    const root_decls = tree.rootDecls();
    try testing.expect(root_decls.len > 0);

    const type_info = resolver.typeOf(path, root_decls[0]);
    try testing.expect(type_info == .primitive);
    try testing.expectEqual(TypeInfo.Primitive.u32, type_info.primitive);
}

test "resolve bool literal" {
    const source = "const x = true;";

    var tree: Ast = try .parse(testing.allocator, source, .{});
    defer tree.deinit(testing.allocator);

    var tmp_dir = testing.tmpDir(.{});
    defer tmp_dir.cleanup();

    try tmp_dir.dir.writeFile(testing.io, .{ .sub_path = "test.zig", .data = source });
    const path = try tmp_dir.dir.realPathFileAlloc(testing.io, "test.zig", testing.allocator);
    defer testing.allocator.free(path);

    var graph: ModuleGraph = try .init(testing.allocator, testing.io, path, null);
    defer graph.deinit();

    var resolver: TypeResolver = .init(testing.allocator, &graph);
    defer resolver.deinit();

    const root_decls = tree.rootDecls();
    const type_info = resolver.typeOf(path, root_decls[0]);
    try testing.expect(type_info == .primitive);
    try testing.expectEqual(TypeInfo.Primitive.bool, type_info.primitive);
}

test "resolve import std" {
    const source = "const std = @import(\"std\");";

    var tree: Ast = try .parse(testing.allocator, source, .{});
    defer tree.deinit(testing.allocator);

    var tmp_dir = testing.tmpDir(.{});
    defer tmp_dir.cleanup();

    try tmp_dir.dir.writeFile(testing.io, .{ .sub_path = "test.zig", .data = source });
    const path = try tmp_dir.dir.realPathFileAlloc(testing.io, "test.zig", testing.allocator);
    defer testing.allocator.free(path);

    var graph: ModuleGraph = try .init(testing.allocator, testing.io, path, null);
    defer graph.deinit();

    var resolver: TypeResolver = .init(testing.allocator, &graph);
    defer resolver.deinit();

    const root_decls = tree.rootDecls();
    const type_info = resolver.typeOf(path, root_decls[0]);
    try testing.expect(type_info == .std_type);
}

test "resolve function returns type" {
    const source = "fn MyType() type { return struct {}; }";

    var tree: Ast = try .parse(testing.allocator, source, .{});
    defer tree.deinit(testing.allocator);

    var tmp_dir = testing.tmpDir(.{});
    defer tmp_dir.cleanup();

    try tmp_dir.dir.writeFile(testing.io, .{ .sub_path = "test.zig", .data = source });
    const path = try tmp_dir.dir.realPathFileAlloc(testing.io, "test.zig", testing.allocator);
    defer testing.allocator.free(path);

    var graph: ModuleGraph = try .init(testing.allocator, testing.io, path, null);
    defer graph.deinit();

    var resolver: TypeResolver = .init(testing.allocator, &graph);
    defer resolver.deinit();

    const root_decls = tree.rootDecls();
    const type_info = resolver.typeOf(path, root_decls[0]);
    try testing.expect(type_info == .type_type);
}

test "resolve builtin type constructors" {
    // 0.16 constructors must resolve as types through the resolver too, not
    // just through Linter's syntactic fallback: with a module graph,
    // isTypeAlias asks the resolver first.
    const cases = [_][:0]const u8{
        "const T = @Int(.unsigned, 8);",
        "const T = @Vector(4, u8);",
        "const T = @Tuple(&.{ u8, u16 });",
        "const T = @FieldType(struct { x: u32 }, \"x\");",
    };
    for (cases) |source| {
        var tree: Ast = try .parse(testing.allocator, source, .{});
        defer tree.deinit(testing.allocator);

        var tmp_dir = testing.tmpDir(.{});
        defer tmp_dir.cleanup();

        try tmp_dir.dir.writeFile(testing.io, .{ .sub_path = "test.zig", .data = source });
        const path = try tmp_dir.dir.realPathFileAlloc(testing.io, "test.zig", testing.allocator);
        defer testing.allocator.free(path);

        var graph: ModuleGraph = try .init(testing.allocator, testing.io, path, null);
        defer graph.deinit();

        var resolver: TypeResolver = .init(testing.allocator, &graph);
        defer resolver.deinit();

        const type_info = resolver.typeOf(path, tree.rootDecls()[0]);
        try testing.expect(type_info == .type_type);
    }
}

test "resolve @typeInfo as value, not type" {
    // @typeInfo returns a std.builtin.Type value; treating it as a type
    // suppressed Z006 for PascalCase bindings like `const Info = ...`.
    const source = "const Info = @typeInfo(u8);";

    var tree: Ast = try .parse(testing.allocator, source, .{});
    defer tree.deinit(testing.allocator);

    var tmp_dir = testing.tmpDir(.{});
    defer tmp_dir.cleanup();

    try tmp_dir.dir.writeFile(testing.io, .{ .sub_path = "test.zig", .data = source });
    const path = try tmp_dir.dir.realPathFileAlloc(testing.io, "test.zig", testing.allocator);
    defer testing.allocator.free(path);

    var graph: ModuleGraph = try .init(testing.allocator, testing.io, path, null);
    defer graph.deinit();

    var resolver: TypeResolver = .init(testing.allocator, &graph);
    defer resolver.deinit();

    const type_info = resolver.typeOf(path, tree.rootDecls()[0]);
    try testing.expect(type_info != .type_type);
}

test "resolve number literal int" {
    const source = "const x = 42;";

    var tree: Ast = try .parse(testing.allocator, source, .{});
    defer tree.deinit(testing.allocator);

    var tmp_dir = testing.tmpDir(.{});
    defer tmp_dir.cleanup();

    try tmp_dir.dir.writeFile(testing.io, .{ .sub_path = "test.zig", .data = source });
    const path = try tmp_dir.dir.realPathFileAlloc(testing.io, "test.zig", testing.allocator);
    defer testing.allocator.free(path);

    var graph: ModuleGraph = try .init(testing.allocator, testing.io, path, null);
    defer graph.deinit();

    var resolver: TypeResolver = .init(testing.allocator, &graph);
    defer resolver.deinit();

    const root_decls = tree.rootDecls();
    const type_info = resolver.typeOf(path, root_decls[0]);
    try testing.expect(type_info == .primitive);
    try testing.expectEqual(TypeInfo.Primitive.comptime_int, type_info.primitive);
}

test "resolve number literal float" {
    const source = "const x = 3.14;";

    var tree: Ast = try .parse(testing.allocator, source, .{});
    defer tree.deinit(testing.allocator);

    var tmp_dir = testing.tmpDir(.{});
    defer tmp_dir.cleanup();

    try tmp_dir.dir.writeFile(testing.io, .{ .sub_path = "test.zig", .data = source });
    const path = try tmp_dir.dir.realPathFileAlloc(testing.io, "test.zig", testing.allocator);
    defer testing.allocator.free(path);

    var graph: ModuleGraph = try .init(testing.allocator, testing.io, path, null);
    defer graph.deinit();

    var resolver: TypeResolver = .init(testing.allocator, &graph);
    defer resolver.deinit();

    const root_decls = tree.rootDecls();
    const type_info = resolver.typeOf(path, root_decls[0]);
    try testing.expect(type_info == .primitive);
    try testing.expectEqual(TypeInfo.Primitive.comptime_float, type_info.primitive);
}

test "resolve field access on std" {
    const source =
        \\const std = @import("std");
        \\const fs = std.fs;
    ;

    var tree: Ast = try .parse(testing.allocator, source, .{});
    defer tree.deinit(testing.allocator);

    var tmp_dir = testing.tmpDir(.{});
    defer tmp_dir.cleanup();

    try tmp_dir.dir.writeFile(testing.io, .{ .sub_path = "test.zig", .data = source });
    const path = try tmp_dir.dir.realPathFileAlloc(testing.io, "test.zig", testing.allocator);
    defer testing.allocator.free(path);

    var graph: ModuleGraph = try .init(testing.allocator, testing.io, path, null);
    defer graph.deinit();

    var resolver: TypeResolver = .init(testing.allocator, &graph);
    defer resolver.deinit();

    const root_decls = tree.rootDecls();
    try testing.expect(root_decls.len >= 2);

    const type_info = resolver.typeOf(path, root_decls[1]);
    try testing.expect(type_info == .std_type);
    try testing.expectEqualStrings("fs", type_info.std_type.path);
}

test "resolve nested field access std.fs.File" {
    const source =
        \\const std = @import("std");
        \\const File = std.fs.File;
    ;

    var tree: Ast = try .parse(testing.allocator, source, .{});
    defer tree.deinit(testing.allocator);

    var tmp_dir = testing.tmpDir(.{});
    defer tmp_dir.cleanup();

    try tmp_dir.dir.writeFile(testing.io, .{ .sub_path = "test.zig", .data = source });
    const path = try tmp_dir.dir.realPathFileAlloc(testing.io, "test.zig", testing.allocator);
    defer testing.allocator.free(path);

    var graph: ModuleGraph = try .init(testing.allocator, testing.io, path, null);
    defer graph.deinit();

    var resolver: TypeResolver = .init(testing.allocator, &graph);
    defer resolver.deinit();

    const root_decls = tree.rootDecls();
    try testing.expect(root_decls.len >= 2);

    const type_info = resolver.typeOf(path, root_decls[1]);
    try testing.expect(type_info == .std_type);
    try testing.expectEqualStrings("fs.File", type_info.std_type.path);
}

test "resolve field access on aliased std import" {
    const source =
        \\const stdlib = @import("std");
        \\const fs = stdlib.fs;
    ;

    var tree: Ast = try .parse(testing.allocator, source, .{});
    defer tree.deinit(testing.allocator);

    var tmp_dir = testing.tmpDir(.{});
    defer tmp_dir.cleanup();

    try tmp_dir.dir.writeFile(testing.io, .{ .sub_path = "test.zig", .data = source });
    const path = try tmp_dir.dir.realPathFileAlloc(testing.io, "test.zig", testing.allocator);
    defer testing.allocator.free(path);

    var graph: ModuleGraph = try .init(testing.allocator, testing.io, path, null);
    defer graph.deinit();

    var resolver: TypeResolver = .init(testing.allocator, &graph);
    defer resolver.deinit();

    const root_decls = tree.rootDecls();
    try testing.expect(root_decls.len >= 2);

    const type_info = resolver.typeOf(path, root_decls[1]);
    try testing.expect(type_info == .std_type);
    try testing.expectEqualStrings("fs", type_info.std_type.path);
}

test "resolve nested field access on aliased std import" {
    const source =
        \\const stdlib = @import("std");
        \\const File = stdlib.fs.File;
    ;

    var tree: Ast = try .parse(testing.allocator, source, .{});
    defer tree.deinit(testing.allocator);

    var tmp_dir = testing.tmpDir(.{});
    defer tmp_dir.cleanup();

    try tmp_dir.dir.writeFile(testing.io, .{ .sub_path = "test.zig", .data = source });
    const path = try tmp_dir.dir.realPathFileAlloc(testing.io, "test.zig", testing.allocator);
    defer testing.allocator.free(path);

    var graph: ModuleGraph = try .init(testing.allocator, testing.io, path, null);
    defer graph.deinit();

    var resolver: TypeResolver = .init(testing.allocator, &graph);
    defer resolver.deinit();

    const root_decls = tree.rootDecls();
    try testing.expect(root_decls.len >= 2);

    const type_info = resolver.typeOf(path, root_decls[1]);
    try testing.expect(type_info == .std_type);
    try testing.expectEqualStrings("fs.File", type_info.std_type.path);
}

test "resolve field access on builtin import is unknown" {
    const source =
        \\const builtin = @import("builtin");
        \\const direct = @import("builtin").mode;
        \\const aliased = builtin.mode;
    ;

    var tree: Ast = try .parse(testing.allocator, source, .{});
    defer tree.deinit(testing.allocator);

    var tmp_dir = testing.tmpDir(.{});
    defer tmp_dir.cleanup();

    try tmp_dir.dir.writeFile(testing.io, .{ .sub_path = "test.zig", .data = source });
    const path = try tmp_dir.dir.realPathFileAlloc(testing.io, "test.zig", testing.allocator);
    defer testing.allocator.free(path);

    var graph: ModuleGraph = try .init(testing.allocator, testing.io, path, null);
    defer graph.deinit();

    var resolver: TypeResolver = .init(testing.allocator, &graph);
    defer resolver.deinit();

    const root_decls = tree.rootDecls();
    try testing.expect(root_decls.len >= 3);

    try testing.expect(resolver.typeOf(path, root_decls[1]) == .unknown);
    try testing.expect(resolver.typeOf(path, root_decls[2]) == .unknown);
}

test "resolve string literal" {
    const source = "const s = \"hello\";";

    var tree: Ast = try .parse(testing.allocator, source, .{});
    defer tree.deinit(testing.allocator);

    var tmp_dir = testing.tmpDir(.{});
    defer tmp_dir.cleanup();

    try tmp_dir.dir.writeFile(testing.io, .{ .sub_path = "test.zig", .data = source });
    const path = try tmp_dir.dir.realPathFileAlloc(testing.io, "test.zig", testing.allocator);
    defer testing.allocator.free(path);

    var graph: ModuleGraph = try .init(testing.allocator, testing.io, path, null);
    defer graph.deinit();

    var resolver: TypeResolver = .init(testing.allocator, &graph);
    defer resolver.deinit();

    const root_decls = tree.rootDecls();
    const type_info = resolver.typeOf(path, root_decls[0]);
    try testing.expect(type_info == .slice);
}

test "resolve function declaration" {
    const source = "fn foo() void {}";

    var tree: Ast = try .parse(testing.allocator, source, .{});
    defer tree.deinit(testing.allocator);

    var tmp_dir = testing.tmpDir(.{});
    defer tmp_dir.cleanup();

    try tmp_dir.dir.writeFile(testing.io, .{ .sub_path = "test.zig", .data = source });
    const path = try tmp_dir.dir.realPathFileAlloc(testing.io, "test.zig", testing.allocator);
    defer testing.allocator.free(path);

    var graph: ModuleGraph = try .init(testing.allocator, testing.io, path, null);
    defer graph.deinit();

    var resolver: TypeResolver = .init(testing.allocator, &graph);
    defer resolver.deinit();

    const root_decls = tree.rootDecls();
    const type_info = resolver.typeOf(path, root_decls[0]);
    try testing.expect(type_info == .function);
}

test "find method in user type" {
    const source =
        \\const MyType = struct {
        \\    value: u32,
        \\    pub fn getValue(self: *@This()) u32 {
        \\        return self.value;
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

    const user_type: TypeInfo = .{ .user_type = .{
        .module_path = path,
        .name = "MyType",
        .kind = .type_decl,
    } };
    const method_def = resolver.findMethodDef(user_type, "getValue");

    try testing.expect(method_def != null);
    const tree = &graph.getModule(path).?.tree;
    try testing.expectEqual(2, tree.tokenLocation(0, method_def.?.name_token).line);
}

test "find method not found returns null" {
    const source =
        \\const MyType = struct {
        \\    value: u32,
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

    const user_type: TypeInfo = .{ .user_type = .{
        .module_path = path,
        .name = "MyType",
        .kind = .type_decl,
    } };
    const method_def = resolver.findMethodDef(user_type, "nonexistent");

    try testing.expect(method_def == null);
}

test "find method in std_type without zig_lib_path returns null" {
    var tmp_dir = testing.tmpDir(.{});
    defer tmp_dir.cleanup();

    try tmp_dir.dir.writeFile(testing.io, .{ .sub_path = "test.zig", .data = "const x = 1;" });
    const path = try tmp_dir.dir.realPathFileAlloc(testing.io, "test.zig", testing.allocator);
    defer testing.allocator.free(path);

    // No zig_lib_path, so stdlib can't be resolved
    var graph: ModuleGraph = try .init(testing.allocator, testing.io, path, null);
    defer graph.deinit();

    var resolver: TypeResolver = .init(testing.allocator, &graph);
    defer resolver.deinit();

    const std_type: TypeInfo = .{ .std_type = .{ .path = "fs.File" } };
    const method_def = resolver.findMethodDef(std_type, "read");

    try testing.expect(method_def == null);
}

test "resolve function call return type" {
    const source =
        \\fn getCount() u32 {
        \\    return 42;
        \\}
        \\const x = getCount();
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

    const root_decls = graph.getModule(path).?.tree.rootDecls();
    const type_info = resolver.typeOf(path, root_decls[1]);
    try testing.expect(type_info == .primitive);
    try testing.expectEqual(TypeInfo.Primitive.u32, type_info.primitive);
}

// The resolver reads the calling module's tree again after the return type
// loaded another module, which here grows the module map.
test "resolve function call whose return type loads a module" {
    const source =
        \\fn open() !@import("late.zig") {}
        \\const x = open();
    ;

    var tmp_dir = testing.tmpDir(.{});
    defer tmp_dir.cleanup();

    try tmp_dir.dir.writeFile(testing.io, .{ .sub_path = "test.zig", .data = source });
    try tmp_dir.dir.writeFile(testing.io, .{ .sub_path = "late.zig", .data = "a: u8" });
    const path = try tmp_dir.dir.realPathFileAlloc(testing.io, "test.zig", testing.allocator);
    defer testing.allocator.free(path);

    // The graph loads the imports of files in the zig lib directory late.
    const dir = Io.Dir.path.dirname(path).?;
    var graph: ModuleGraph = try .init(testing.allocator, testing.io, path, dir);
    defer graph.deinit();
    while (graph.modules.available > 0) {
        var name_buf: [16]u8 = undefined;
        const name = try mem.print(&name_buf, "{d}.zig", .{graph.moduleCount()});
        try tmp_dir.dir.writeFile(testing.io, .{ .sub_path = name, .data = "" });
        const filler = try tmp_dir.dir.realPathFileAlloc(testing.io, name, testing.allocator);
        defer testing.allocator.free(filler);
        graph.addModulePublic(filler);
    }

    var resolver: TypeResolver = .init(testing.allocator, &graph);
    defer resolver.deinit();

    const capacity = graph.modules.capacity();
    const root_decls = graph.getModule(path).?.tree.rootDecls();
    const type_info = resolver.typeOf(path, root_decls[1]);
    try testing.expect(graph.modules.capacity() > capacity);
    try testing.expect(type_info == .error_union);
    try testing.expect(type_info.error_union.payload.?.* == .user_type);
}

test "resolve function call returning bool" {
    const source =
        \\fn isValid() bool {
        \\    return true;
        \\}
        \\const x = isValid();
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

    const root_decls = graph.getModule(path).?.tree.rootDecls();
    const type_info = resolver.typeOf(path, root_decls[1]);
    try testing.expect(type_info == .primitive);
    try testing.expectEqual(TypeInfo.Primitive.bool, type_info.primitive);
}

test "resolve method call return type" {
    const source =
        \\const MyType = struct {
        \\    value: u32,
        \\    pub fn getValue(self: *@This()) u32 {
        \\        return self.value;
        \\    }
        \\};
        \\const obj: MyType = undefined;
        \\const x = obj.getValue();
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

    const root_decls = graph.getModule(path).?.tree.rootDecls();
    const type_info = resolver.typeOf(path, root_decls[2]);
    try testing.expect(type_info == .primitive);
    try testing.expectEqual(TypeInfo.Primitive.u32, type_info.primitive);
}

test "resolve type-returning function call" {
    const source =
        \\fn MyType() type {
        \\    return struct {};
        \\}
        \\const T = MyType();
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

    const root_decls = graph.getModule(path).?.tree.rootDecls();
    const type_info = resolver.typeOf(path, root_decls[1]);
    try testing.expect(type_info == .type_instance);
}

test "resolve unknown function call" {
    const source =
        \\const x = unknownFn();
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

    const root_decls = graph.getModule(path).?.tree.rootDecls();
    const type_info = resolver.typeOf(path, root_decls[0]);
    try testing.expect(type_info == .unknown);
}

test "isTypeRef: struct declaration" {
    const source = "const Foo = struct { value: u32 };";

    var tmp_dir = testing.tmpDir(.{});
    defer tmp_dir.cleanup();

    try tmp_dir.dir.writeFile(testing.io, .{ .sub_path = "test.zig", .data = source });
    const path = try tmp_dir.dir.realPathFileAlloc(testing.io, "test.zig", testing.allocator);
    defer testing.allocator.free(path);

    var graph: ModuleGraph = try .init(testing.allocator, testing.io, path, null);
    defer graph.deinit();

    var resolver: TypeResolver = .init(testing.allocator, &graph);
    defer resolver.deinit();

    const root_decls = graph.getModule(path).?.tree.rootDecls();
    try testing.expect(resolver.isTypeRef(path, root_decls[0]));
}

test "isTypeRef: instance with type annotation" {
    const source =
        \\const Foo = struct {};
        \\const obj: Foo = .{};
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

    const root_decls = graph.getModule(path).?.tree.rootDecls();
    try testing.expect(resolver.isTypeRef(path, root_decls[0]));
    try testing.expect(!resolver.isTypeRef(path, root_decls[1]));
}

test "isTypeRef: primitive typed variable" {
    const source = "const x: u32 = 5;";

    var tmp_dir = testing.tmpDir(.{});
    defer tmp_dir.cleanup();

    try tmp_dir.dir.writeFile(testing.io, .{ .sub_path = "test.zig", .data = source });
    const path = try tmp_dir.dir.realPathFileAlloc(testing.io, "test.zig", testing.allocator);
    defer testing.allocator.free(path);

    var graph: ModuleGraph = try .init(testing.allocator, testing.io, path, null);
    defer graph.deinit();

    var resolver: TypeResolver = .init(testing.allocator, &graph);
    defer resolver.deinit();

    const root_decls = graph.getModule(path).?.tree.rootDecls();
    try testing.expect(!resolver.isTypeRef(path, root_decls[0]));
}

test "isTypeRef: explicit type annotation" {
    const source = "const T: type = u32;";

    var tmp_dir = testing.tmpDir(.{});
    defer tmp_dir.cleanup();

    try tmp_dir.dir.writeFile(testing.io, .{ .sub_path = "test.zig", .data = source });
    const path = try tmp_dir.dir.realPathFileAlloc(testing.io, "test.zig", testing.allocator);
    defer testing.allocator.free(path);

    var graph: ModuleGraph = try .init(testing.allocator, testing.io, path, null);
    defer graph.deinit();

    var resolver: TypeResolver = .init(testing.allocator, &graph);
    defer resolver.deinit();

    const root_decls = graph.getModule(path).?.tree.rootDecls();
    try testing.expect(resolver.isTypeRef(path, root_decls[0]));
}

test "isTypeRef: enum declaration" {
    const source = "const E = enum { a, b, c };";

    var tmp_dir = testing.tmpDir(.{});
    defer tmp_dir.cleanup();

    try tmp_dir.dir.writeFile(testing.io, .{ .sub_path = "test.zig", .data = source });
    const path = try tmp_dir.dir.realPathFileAlloc(testing.io, "test.zig", testing.allocator);
    defer testing.allocator.free(path);

    var graph: ModuleGraph = try .init(testing.allocator, testing.io, path, null);
    defer graph.deinit();

    var resolver: TypeResolver = .init(testing.allocator, &graph);
    defer resolver.deinit();

    const root_decls = graph.getModule(path).?.tree.rootDecls();
    try testing.expect(resolver.isTypeRef(path, root_decls[0]));
}

test "isTypeRef: function call returning type" {
    const source =
        \\fn MyType() type {
        \\    return struct {};
        \\}
        \\const T = MyType();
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

    const root_decls = graph.getModule(path).?.tree.rootDecls();
    try testing.expect(resolver.isTypeRef(path, root_decls[1]));
}

test "isTypeRef: function call returning value" {
    const source =
        \\fn getValue() u32 {
        \\    return 5;
        \\}
        \\const x = getValue();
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

    const root_decls = graph.getModule(path).?.tree.rootDecls();
    try testing.expect(!resolver.isTypeRef(path, root_decls[1]));
}

test "isTypeRef: identifier resolving to struct" {
    const source =
        \\const Foo = struct {};
        \\const Bar = Foo;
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

    const mod = graph.getModule(path).?;
    const root_decls = mod.tree.rootDecls();
    const var_decl = mod.tree.fullVarDecl(root_decls[1]).?;
    const init_node = var_decl.ast.init_node.unwrap().?;
    try testing.expect(resolver.isTypeRef(path, init_node));
}

test "isTypeRef: identifier resolving to instance" {
    const source =
        \\const x: u32 = 5;
        \\const y = x;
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

    const mod = graph.getModule(path).?;
    const root_decls = mod.tree.rootDecls();
    const var_decl = mod.tree.fullVarDecl(root_decls[1]).?;
    const init_node = var_decl.ast.init_node.unwrap().?;
    try testing.expect(!resolver.isTypeRef(path, init_node));
}

test "findFnInCurrentModule: type function" {
    const source =
        \\/// Deprecated: use NewList
        \\pub fn OldList(comptime T: type) type {
        \\    return struct { items: []T };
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

    const method_def = resolver.findFnInCurrentModule(path, "OldList");
    try testing.expect(method_def != null);
}

test "findFnInCurrentModule: direct function" {
    const source =
        \\/// Deprecated: use newFunc
        \\pub fn oldFunc() void {}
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

    const method_def = resolver.findFnInCurrentModule(path, "oldFunc");
    try testing.expect(method_def != null);
}

test "findFnInCurrentModule: const alias to function" {
    const source =
        \\/// Deprecated: use newFunc
        \\pub fn oldFunc() void {}
        \\pub const aliasFunc = oldFunc;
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

    const method_def = resolver.findFnInCurrentModule(path, "aliasFunc");
    try testing.expect(method_def != null);
    // Should resolve to oldFunc's node, not the alias
    const mod = graph.getModule(path).?;
    const doc_comments = @import("doc_comments.zig");
    const doc = doc_comments.getDocComment(testing.allocator, &mod.tree, method_def.?.node);
    defer if (doc) |d| testing.allocator.free(d);
    try testing.expect(doc != null);
    try testing.expect(mem.find(u8, doc.?, "Deprecated") != null);
}

test "resolve self-referential declarations without recursing" {
    const sources = [_][:0]const u8{
        "const testing = testing;",
        "const a = b;\nconst b = a;",
        "const Foo = Foo.Bar;",
        "const a: a = undefined;",
    };
    for (sources) |source| {
        var tree: Ast = try .parse(testing.allocator, source, .{});
        defer tree.deinit(testing.allocator);

        var tmp_dir = testing.tmpDir(.{});
        defer tmp_dir.cleanup();

        try tmp_dir.dir.writeFile(testing.io, .{ .sub_path = "test.zig", .data = source });
        const path = try tmp_dir.dir.realPathFileAlloc(testing.io, "test.zig", testing.allocator);
        defer testing.allocator.free(path);

        var graph: ModuleGraph = try .init(testing.allocator, testing.io, path, null);
        defer graph.deinit();

        var resolver: TypeResolver = .init(testing.allocator, &graph);
        defer resolver.deinit();

        const decl = tree.rootDecls()[0];
        const type_info = resolver.typeOf(path, decl);
        try testing.expect(type_info == .unknown);
        try testing.expect(!resolver.isTypeRef(path, decl));
    }
}

test "resolve self-referential struct field without recursing" {
    const source = "const Node = struct { next: ?*Node };";

    var tree: Ast = try .parse(testing.allocator, source, .{});
    defer tree.deinit(testing.allocator);

    var tmp_dir = testing.tmpDir(.{});
    defer tmp_dir.cleanup();

    try tmp_dir.dir.writeFile(testing.io, .{ .sub_path = "test.zig", .data = source });
    const path = try tmp_dir.dir.realPathFileAlloc(testing.io, "test.zig", testing.allocator);
    defer testing.allocator.free(path);

    var graph: ModuleGraph = try .init(testing.allocator, testing.io, path, null);
    defer graph.deinit();

    var resolver: TypeResolver = .init(testing.allocator, &graph);
    defer resolver.deinit();

    const type_info = resolver.typeOf(path, tree.rootDecls()[0]);
    try testing.expect(type_info == .user_type);
}

test "findFnInCurrentModule stops on a self alias" {
    const source = "const foo = foo;";

    var tree: Ast = try .parse(testing.allocator, source, .{});
    defer tree.deinit(testing.allocator);

    var tmp_dir = testing.tmpDir(.{});
    defer tmp_dir.cleanup();

    try tmp_dir.dir.writeFile(testing.io, .{ .sub_path = "test.zig", .data = source });
    const path = try tmp_dir.dir.realPathFileAlloc(testing.io, "test.zig", testing.allocator);
    defer testing.allocator.free(path);

    var graph: ModuleGraph = try .init(testing.allocator, testing.io, path, null);
    defer graph.deinit();

    var resolver: TypeResolver = .init(testing.allocator, &graph);
    defer resolver.deinit();

    try testing.expect(resolver.findFnInCurrentModule(path, "foo") == null);
}

test "tokenIs compares whole identifiers" {
    const source = "const ab = 1; const @\"a b\" = 2;";
    var tree: Ast = try .parse(testing.allocator, source, .{});
    defer tree.deinit(testing.allocator);

    try testing.expect(tokenIs(&tree, 1, "ab"));
    try testing.expect(!tokenIs(&tree, 1, "a"));
    try testing.expect(!tokenIs(&tree, 1, "abc"));
    try testing.expect(!tokenIs(&tree, 1, ""));
    try testing.expect(tokenIs(&tree, 6, "@\"a b\""));
    try testing.expect(!tokenIs(&tree, 6, "@\"a"));
}
