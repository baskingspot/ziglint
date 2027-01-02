//! A language server for ziglint.
//!
//! This server is an add-on to zls, not a replacement. It publishes ziglint
//! diagnostics and offers the fixes ziglint already knows how to compute:
//! a quick fix per diagnostic, a fix-all action, and import organization.
//! It never formats the whole document and never implements completion,
//! navigation, or symbols.

const std = @import("std");
const Io = std.Io;
const mem = std.mem;
const Allocator = mem.Allocator;
const process = std.process;
const testing = std.testing;
const Ast = std.zig.Ast;
const builtin = @import("builtin");
const version = @import("build_options").version;

const protocol = @import("lsp");

const Config = @import("Config.zig");
const fixer = @import("fixer.zig");
const Linter = @import("Linter.zig");
const ModuleGraph = @import("ModuleGraph.zig");
const TypeResolver = @import("TypeResolver.zig");
const zig_env = @import("zig_env.zig");

const Document = struct {
    allocator: Allocator,
    uri: []u8,
    path: []u8,
    text: [:0]u8,
    version: i32,
    config_arena: std.heap.ArenaAllocator,
    config: Config,
    in_scope: bool,

    fn init(
        allocator: Allocator,
        io: Io,
        uri: []const u8,
        text: []const u8,
        version_number: i32,
        path: []const u8,
        root_path: ?[]const u8,
    ) !*Document {
        const self = try allocator.create(Document);
        errdefer allocator.destroy(self);

        const uri_copy = try allocator.dupe(u8, uri);
        errdefer allocator.free(uri_copy);

        const path_copy = try allocator.dupe(u8, path);
        errdefer allocator.free(path_copy);

        const text_copy = try allocator.dupeSentinel(u8, text, 0);
        errdefer allocator.free(text_copy);

        var config_arena: std.heap.ArenaAllocator = .init(allocator);
        errdefer config_arena.deinit();

        const config = if (path.len == 0)
            Config{}
        else config: {
            // The CLI does not load config for LSP. Report a parse error on
            // stderr and keep running with defaults, as the LSP did before.
            var diagnostic_buf: [4096]u8 = undefined;
            var diagnostic_writer = Io.File.stderr().writer(io, &diagnostic_buf);
            defer diagnostic_writer.interface.flush() catch {};
            break :config Config.loadWithDiagnostic(
                config_arena.allocator(),
                io,
                path,
                &diagnostic_writer.interface,
            ) catch Config{};
        };

        self.* = .{
            .allocator = allocator,
            .uri = uri_copy,
            .path = path_copy,
            .text = text_copy,
            .version = version_number,
            .config_arena = config_arena,
            .config = config,
            .in_scope = isZigFile(path) and inLintScope(
                allocator,
                io,
                root_path,
                path,
                config.paths,
            ),
        };
        return self;
    }

    fn deinit(self: *Document) void {
        const allocator = self.allocator;
        self.config_arena.deinit();
        allocator.free(self.text);
        allocator.free(self.path);
        allocator.free(self.uri);
        allocator.destroy(self);
    }

    fn replaceText(self: *Document, text: []const u8) !void {
        const replacement = try self.allocator.dupeSentinel(u8, text, 0);
        self.allocator.free(self.text);
        self.text = replacement;
    }
};

pub const Handler = struct {
    allocator: Allocator,
    io: Io,
    transport: *protocol.Transport,
    documents: std.StringHashMapUnmanaged(*Document),
    offset_encoding: protocol.offsets.Encoding,
    zig_lib_path: ?[]const u8,
    root_path: ?[]const u8,
    environ_map: ?*const process.Environ.Map,

    pub fn init(
        allocator: Allocator,
        io: Io,
        transport: *protocol.Transport,
        zig_lib_path: ?[]const u8,
        environ_map: ?*const process.Environ.Map,
    ) Handler {
        return .{
            .allocator = allocator,
            .io = io,
            .transport = transport,
            .documents = .empty,
            .offset_encoding = .@"utf-16",
            .zig_lib_path = zig_lib_path,
            .root_path = null,
            .environ_map = environ_map,
        };
    }

    pub fn deinit(self: *Handler) void {
        var it = self.documents.iterator();
        while (it.next()) |entry| entry.value_ptr.*.deinit();
        self.documents.deinit(self.allocator);
        if (self.zig_lib_path) |path| self.allocator.free(path);
        if (self.root_path) |path| self.allocator.free(path);
        self.* = undefined;
    }

    pub fn initialize(
        self: *Handler,
        _: Allocator,
        params: protocol.types.InitializeParams,
    ) protocol.types.InitializeResult {
        if (params.capabilities.general) |general| {
            if (general.positionEncodings) |encodings| {
                for (encodings) |encoding| {
                    self.offset_encoding = switch (encoding) {
                        .@"utf-8" => .@"utf-8",
                        .@"utf-16" => .@"utf-16",
                        .@"utf-32" => .@"utf-32",
                        .custom_value => continue,
                    };
                    break;
                }
            }
        }

        const root_uri: ?[]const u8 = params.rootUri orelse blk: {
            const folders = params.workspaceFolders orelse break :blk null;
            if (folders.len == 0) break :blk null;
            break :blk folders[0].uri;
        };
        if (root_uri) |uri| {
            if (uriToPath(self.allocator, uri) catch null) |root| {
                if (self.root_path) |old| self.allocator.free(old);
                self.root_path = root;
            }
        } else if (params.rootPath) |root| {
            if (self.root_path) |old| self.allocator.free(old);
            self.root_path = self.allocator.dupe(u8, root) catch null;
        }

        const capabilities: protocol.types.ServerCapabilities = .{
            .positionEncoding = switch (self.offset_encoding) {
                .@"utf-8" => .@"utf-8",
                .@"utf-16" => .@"utf-16",
                .@"utf-32" => .@"utf-32",
            },
            .textDocumentSync = .{
                .text_document_sync_options = .{
                    .openClose = true,
                    .change = .Full,
                },
            },
            .codeActionProvider = .{
                .code_action_options = .{
                    .codeActionKinds = &.{
                        .quickfix,
                        .@"source.fixAll",
                        .{ .custom_value = "source.fixAll.ziglint" },
                        .@"source.organizeImports",
                        .{ .custom_value = "source.organizeImports.ziglint" },
                    },
                },
            },
        };

        if (builtin.mode == .debug) {
            protocol.basic_server.validateServerCapabilities(Handler, capabilities);
        }

        return .{
            .capabilities = capabilities,
            .serverInfo = .{
                .name = "ziglint",
                .version = version,
            },
        };
    }

    pub fn initialized(
        _: *Handler,
        _: Allocator,
        _: protocol.types.InitializedParams,
    ) void {}

    pub fn shutdown(
        _: *Handler,
        _: Allocator,
        _: void,
    ) ?void {
        return null;
    }

    pub fn exit(
        _: *Handler,
        _: Allocator,
        _: void,
    ) void {}

    pub fn onResponse(
        _: *Handler,
        _: Allocator,
        _: protocol.JsonRPCMessage.Response,
    ) void {}

    pub fn @"textDocument/didOpen"(
        self: *Handler,
        arena: Allocator,
        params: protocol.types.TextDocument.DidOpenParams,
    ) !void {
        const item = params.textDocument;
        const path = try uriToPath(arena, item.uri) orelse "";

        const document = try Document.init(
            self.allocator,
            self.io,
            item.uri,
            item.text,
            item.version,
            path,
            self.root_path,
        );
        errdefer document.deinit();

        if (self.documents.fetchRemove(item.uri)) |old| {
            old.value.deinit();
        }
        try self.documents.put(self.allocator, document.uri, document);

        try self.publish(arena, document);
    }

    pub fn @"textDocument/didChange"(
        self: *Handler,
        arena: Allocator,
        params: protocol.types.TextDocument.DidChangeParams,
    ) !void {
        const document = self.documents.get(params.textDocument.uri) orelse return;

        var text: std.ArrayList(u8) = .empty;
        defer text.deinit(self.allocator);
        try text.appendSlice(self.allocator, document.text);

        for (params.contentChanges) |change| {
            switch (change) {
                .text_document_content_change_whole_document => |whole| {
                    text.clearRetainingCapacity();
                    try text.appendSlice(self.allocator, whole.text);
                },
                .text_document_content_change_partial => |partial| {
                    const loc = protocol.offsets.rangeToLoc(
                        text.items,
                        partial.range,
                        self.offset_encoding,
                    );
                    try text.replaceRange(
                        self.allocator,
                        loc.start,
                        loc.end - loc.start,
                        partial.text,
                    );
                },
            }
        }

        try document.replaceText(text.items);
        document.version = params.textDocument.version;
        try self.publish(arena, document);
    }

    pub fn @"textDocument/didClose"(
        self: *Handler,
        arena: Allocator,
        params: protocol.types.TextDocument.DidCloseParams,
    ) !void {
        const entry = self.documents.fetchRemove(params.textDocument.uri) orelse return;
        const document = entry.value;

        try self.transport.writeNotification(
            self.io,
            self.allocator,
            "textDocument/publishDiagnostics",
            protocol.types.publish_diagnostics.Params,
            .{
                .uri = document.uri,
                .version = document.version,
                .diagnostics = &.{},
            },
            .{ .emit_null_optional_fields = false },
        );
        _ = arena;

        document.deinit();
    }

    pub fn @"textDocument/codeAction"(
        self: *Handler,
        arena: Allocator,
        params: protocol.types.CodeAction.Params,
    ) !?[]const protocol.types.CodeAction.Result {
        const document = self.documents.get(params.textDocument.uri) orelse return null;
        if (!document.in_scope) return null;

        var actions: std.ArrayList(protocol.types.CodeAction.Result) = .empty;

        if (requestedKind(
            params.context.only,
            .@"source.organizeImports",
            .{ .custom_value = "source.organizeImports.ziglint" },
        )) |kind| {
            if (try self.organizeImports(arena, document)) |edit| {
                try actions.append(arena, .{ .code_action = .{
                    .title = "Organize imports",
                    .kind = kind,
                    .edit = edit,
                    .isPreferred = true,
                } });
            }
        }

        if (requestedKind(
            params.context.only,
            .@"source.fixAll",
            .{ .custom_value = "source.fixAll.ziglint" },
        )) |kind| {
            if (try self.fixAll(arena, document)) |edit| {
                try actions.append(arena, .{ .code_action = .{
                    .title = "Fix all ziglint issues",
                    .kind = kind,
                    .edit = edit,
                    .isPreferred = true,
                } });
            }
        }

        if (allowsKind(params.context.only, .quickfix)) {
            try self.quickFixes(arena, document, params.range, &actions);
        }

        const result = try actions.toOwnedSlice(arena);
        return if (result.len == 0) null else result;
    }

    fn publish(self: *Handler, arena: Allocator, document: *Document) !void {
        if (!document.in_scope) {
            try self.transport.writeNotification(
                self.io,
                self.allocator,
                "textDocument/publishDiagnostics",
                protocol.types.publish_diagnostics.Params,
                .{
                    .uri = document.uri,
                    .version = document.version,
                    .diagnostics = &.{},
                },
                .{ .emit_null_optional_fields = false },
            );
            return;
        }

        var linted = lintDocument(
            arena,
            self.io,
            document,
            self.zig_lib_path,
            self.environ_map,
        );
        defer linted.deinit();
        linted.linter.lint();

        var diagnostics: std.ArrayList(protocol.types.Diagnostic) = .empty;
        for (linted.linter.diagnostics.items) |diagnostic| {
            if (!document.config.isRuleEnabled(diagnostic.rule)) continue;
            const code = diagnostic.rule.code();
            const href_code = try arena.alloc(u8, code.len);
            for (code, 0..) |c, i| href_code[i] = std.ascii.toLower(c);
            try diagnostics.append(arena, .{
                .range = diagnosticRange(
                    document.text,
                    diagnostic.line,
                    diagnostic.column,
                    self.offset_encoding,
                ),
                .severity = .Warning,
                .code = .{ .string = diagnostic.rule.code() },
                .codeDescription = .{
                    .href = try arena.print(
                        "https://baskingspot.dev/ziglint/rules/{s}/",
                        .{href_code},
                    ),
                },
                .source = "ziglint",
                .message = .{ .string = try diagnosticMessage(arena, diagnostic) },
            });
        }

        try self.transport.writeNotification(
            self.io,
            self.allocator,
            "textDocument/publishDiagnostics",
            protocol.types.publish_diagnostics.Params,
            .{
                .uri = document.uri,
                .version = document.version,
                .diagnostics = diagnostics.items,
            },
            .{ .emit_null_optional_fields = false },
        );
    }

    fn organizeImports(
        self: *Handler,
        arena: Allocator,
        document: *Document,
    ) !?protocol.types.WorkspaceEdit {
        if (!document.config.isRuleEnabled(.Z039)) return null;

        var config: Config = .onlyRule(.Z039);
        var stats: fixer.Stats = .{};
        const fixed = try fixer.fixSource(arena, document.text, .{ .config = &config }, &stats);
        const text = fixed orelse return null;
        if (mem.eql(u8, text, document.text)) return null;
        const edit = try self.fullEdit(arena, document, text);
        return edit;
    }

    fn fixAll(
        self: *Handler,
        arena: Allocator,
        document: *Document,
    ) !?protocol.types.WorkspaceEdit {
        var config = document.config;
        config.setRuleEnabled(.Z039, false);

        var maybe_graph: ?*ModuleGraph = null;
        if (document.path.len != 0) {
            if (createGraph(
                arena,
                self.io,
                document.path,
                self.zig_lib_path,
                self.environ_map,
            )) |graph| {
                if (graph.setModuleSource(document.path, document.text)) |_| {
                    maybe_graph = graph;
                } else |_| {}
            }
        }

        const filter: fixer.Filter = .{
            .config = &config,
            .semantics = if (maybe_graph) |graph|
                .{ .graph = graph, .module_path = document.path }
            else
                null,
        };
        var stats: fixer.Stats = .{};
        const fixed = try fixer.fixSource(arena, document.text, filter, &stats);
        const text = fixed orelse return null;
        if (mem.eql(u8, text, document.text)) return null;
        const edit = try self.fullEdit(arena, document, text);
        return edit;
    }

    fn quickFixes(
        self: *Handler,
        arena: Allocator,
        document: *Document,
        requested_range: protocol.types.Range,
        actions: *std.ArrayList(protocol.types.CodeAction.Result),
    ) !void {
        var linted = lintDocument(
            arena,
            self.io,
            document,
            self.zig_lib_path,
            self.environ_map,
        );
        defer linted.deinit();
        linted.linter.lint();

        for (linted.linter.diagnostics.items) |diagnostic| {
            if (diagnostic.fixes.len == 0) continue;
            if (!document.config.isRuleEnabled(diagnostic.rule)) continue;

            const range = diagnosticRange(
                document.text,
                diagnostic.line,
                diagnostic.column,
                self.offset_encoding,
            );
            if (!rangesOverlap(range, requested_range)) continue;

            const maybe_fixed = applyDiagnosticFixes(
                arena,
                document.text,
                diagnostic.fixes,
            ) catch continue;
            const fixed = maybe_fixed orelse continue;
            const edit = try self.fullEdit(arena, document, fixed);
            try actions.append(arena, .{ .code_action = .{
                .title = try arena.print("Apply {s} fix", .{diagnostic.rule.code()}),
                .kind = .quickfix,
                .edit = edit,
                .isPreferred = true,
            } });
        }
    }

    fn fullEdit(
        self: *Handler,
        arena: Allocator,
        document: *Document,
        text: []const u8,
    ) !protocol.types.WorkspaceEdit {
        const edits = try arena.alloc(protocol.types.TextEdit, 1);
        edits[0] = .{
            .range = .{
                .start = .{ .line = 0, .character = 0 },
                .end = protocol.offsets.indexToPosition(
                    document.text,
                    document.text.len,
                    self.offset_encoding,
                ),
            },
            .newText = text,
        };

        var changes: std.json.ArrayHashMap([]const protocol.types.TextEdit) = .{};
        try changes.map.put(arena, document.uri, edits);
        return .{ .changes = changes };
    }
};

pub fn run(
    allocator: Allocator,
    io: Io,
    environ_map: ?*const process.Environ.Map,
) !void {
    var read_buffer: [4096]u8 = undefined;
    var stdio: protocol.Transport.Stdio = .init(&read_buffer, Io.File.stdin(), Io.File.stdout());
    const zig_lib_path = zig_env.detect(allocator, io) catch null;
    var handler: Handler = .init(allocator, io, &stdio.transport, zig_lib_path, environ_map);
    defer handler.deinit();

    try protocol.basic_server.run(io, allocator, &stdio.transport, &handler, std.log.err);
}

/// The CLI uses a module graph and type resolver for semantic rules. The
/// server must use the same setup; otherwise a rule such as Z012 can answer
/// differently in the editor and in CI.
const Linted = struct {
    linter: Linter,
    graph: ?*ModuleGraph,
    resolver: ?*TypeResolver,

    fn deinit(self: *Linted) void {
        self.linter.deinit();
        if (self.resolver) |resolver| resolver.deinit();
        if (self.graph) |graph| graph.deinit();
        self.* = undefined;
    }
};

fn lintDocument(
    arena: Allocator,
    io: Io,
    document: *Document,
    zig_lib_path: ?[]const u8,
    environ_map: ?*const process.Environ.Map,
) Linted {
    var graph: ?*ModuleGraph = null;
    var resolver: ?*TypeResolver = null;

    if (document.path.len != 0) {
        graph = createGraph(arena, io, document.path, zig_lib_path, environ_map);
        if (graph) |module_graph| {
            // The editor buffer can differ from disk. Align the graph tree
            // with the text the linter parses before any node-index lookup.
            const buffer_applied = if (module_graph.setModuleSource(
                document.path,
                document.text,
            )) |_| true else |_| false;
            if (buffer_applied) {
                const type_resolver = arena.create(TypeResolver) catch null;
                if (type_resolver) |resolver_value| {
                    resolver_value.* = TypeResolver.init(arena, module_graph);
                    resolver = resolver_value;
                }
            }
        }
    }

    const linter = if (resolver) |type_resolver|
        Linter.initWithSemantics(
            arena,
            document.text,
            document.path,
            type_resolver,
            document.path,
            &document.config,
        )
    else
        Linter.init(arena, document.text, document.path, &document.config);

    return .{ .linter = linter, .graph = graph, .resolver = resolver };
}

fn createGraph(
    arena: Allocator,
    io: Io,
    path: []const u8,
    zig_lib_path: ?[]const u8,
    environ_map: ?*const process.Environ.Map,
) ?*ModuleGraph {
    const graph = arena.create(ModuleGraph) catch return null;
    graph.* = ModuleGraph.initEnv(arena, io, path, zig_lib_path, environ_map) catch return null;
    return graph;
}

fn isZigFile(path: []const u8) bool {
    return mem.endsWith(u8, path, ".zig");
}

/// Mirrors the CLI's scope check. Config paths are relative to the workspace
/// root from `initialize`, so an editor that starts the server in another
/// directory still gets the project's lint scope.
fn inLintScope(
    allocator: Allocator,
    io: Io,
    root_path: ?[]const u8,
    path: []const u8,
    scopes: []const []const u8,
) bool {
    if (scopes.len == 0) return true;

    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const root = root_path orelse ".";
    const absolute = Io.Dir.cwd().realPathFileAlloc(io, path, arena) catch path;
    for (scopes) |scope| {
        const resolved = if (Io.Dir.path.isAbsolute(scope))
            scope
        else
            Io.Dir.path.join(arena, &.{ root, scope }) catch scope;
        const absolute_scope = Io.Dir.cwd().realPathFileAlloc(io, resolved, arena) catch resolved;

        if (mem.eql(u8, absolute, absolute_scope)) return true;
        if (absolute.len > absolute_scope.len and
            mem.startsWith(u8, absolute, absolute_scope) and
            absolute[absolute_scope.len] == Io.Dir.path.sep) return true;
    }
    return false;
}

fn diagnosticMessage(allocator: Allocator, diagnostic: Linter.Diagnostic) ![]const u8 {
    var writer: Io.Writer.Allocating = .init(allocator);
    defer writer.deinit();
    try diagnostic.rule.writeMessage(&writer.writer, diagnostic.context, false);
    const message = try allocator.dupe(u8, writer.written());
    return message;
}

fn diagnosticRange(
    text: []const u8,
    line: u32,
    column: u32,
    encoding: protocol.offsets.Encoding,
) protocol.types.Range {
    const bounds = lineBounds(text, line -| 1);
    const start_index = bounds.start + @min(@as(usize, column -| 1), bounds.end - bounds.start);
    return .{
        .start = protocol.offsets.indexToPosition(text, start_index, encoding),
        .end = protocol.offsets.indexToPosition(text, bounds.end, encoding),
    };
}

fn lineBounds(text: []const u8, line: u32) struct { start: usize, end: usize } {
    var current: u32 = 0;
    var start: usize = 0;

    while (current < line) {
        const newline = mem.findScalar(u8, text[start..], '\n') orelse
            return .{ .start = text.len, .end = text.len };
        start += newline + 1;
        current += 1;
    }

    const relative_end = mem.findScalar(u8, text[start..], '\n') orelse text.len - start;
    var end = start + relative_end;
    if (end > start and text[end - 1] == '\r') end -= 1;
    return .{ .start = start, .end = end };
}

fn rangesOverlap(a: protocol.types.Range, b: protocol.types.Range) bool {
    return protocol.offsets.orderPosition(a.start, b.end) != .gt and
        protocol.offsets.orderPosition(b.start, a.end) != .gt;
}

fn allowsKind(
    only: ?[]const protocol.types.CodeAction.Kind,
    kind: protocol.types.CodeAction.Kind,
) bool {
    const requested = only orelse return true;
    for (requested) |candidate| {
        if (candidate.eql(kind)) return true;
        switch (candidate) {
            .source => switch (kind) {
                .@"source.fixAll", .@"source.organizeImports" => return true,
                else => {},
            },
            else => {},
        }
    }
    return false;
}

/// Pick the kind the client asked for. The ziglint-specific kind lets an
/// editor request only this server's action when zls offers a generic one
/// with the same name.
fn requestedKind(
    only: ?[]const protocol.types.CodeAction.Kind,
    generic: protocol.types.CodeAction.Kind,
    custom: protocol.types.CodeAction.Kind,
) ?protocol.types.CodeAction.Kind {
    const requested = only orelse return custom;

    var wants_generic = false;
    for (requested) |candidate| {
        if (candidate.eql(custom)) return custom;
        if (candidate.eql(generic)) wants_generic = true;
        switch (candidate) {
            .source => wants_generic = true,
            else => {},
        }
    }
    return if (wants_generic) generic else null;
}

fn applyDiagnosticFixes(
    allocator: Allocator,
    source: [:0]const u8,
    fixes: []const Linter.Fix,
) !?[:0]u8 {
    if (fixes.len == 0) return null;

    const sorted = try allocator.dupe(Linter.Fix, fixes);
    mem.sort(Linter.Fix, sorted, {}, fixLessThan);

    var result: std.ArrayList(u8) = .empty;
    var cursor: usize = 0;
    for (sorted) |fix| {
        const start = @min(@as(usize, fix.start), source.len);
        const end = @min(@as(usize, fix.end), source.len);
        if (start < cursor or end < start) continue;
        try result.appendSlice(allocator, source[cursor..start]);
        try result.appendSlice(allocator, fix.replacement);
        cursor = end;
    }
    try result.appendSlice(allocator, source[cursor..]);

    if (mem.eql(u8, result.items, source)) return null;

    const fixed = try result.toOwnedSliceSentinel(allocator, 0);
    var tree = Ast.parse(allocator, fixed, .{}) catch {
        allocator.free(fixed);
        return null;
    };
    defer tree.deinit(allocator);
    if (tree.errors.len != 0) {
        allocator.free(fixed);
        return null;
    }
    return fixed;
}

fn fixLessThan(_: void, a: Linter.Fix, b: Linter.Fix) bool {
    if (a.start != b.start) return a.start < b.start;
    return a.end < b.end;
}

fn uriToPath(allocator: Allocator, uri: []const u8) !?[]u8 {
    const prefix = "file://";
    if (!mem.startsWith(u8, uri, prefix)) return null;

    var path: std.ArrayList(u8) = .empty;
    var index: usize = prefix.len;
    while (index < uri.len) {
        if (uri[index] == '%' and index + 2 < uri.len) {
            const high = std.fmt.charToDigit(uri[index + 1], 16) catch {
                try path.append(allocator, uri[index]);
                index += 1;
                continue;
            };
            const low = std.fmt.charToDigit(uri[index + 2], 16) catch {
                try path.append(allocator, uri[index]);
                index += 1;
                continue;
            };
            try path.append(allocator, @intCast(high * 16 + low));
            index += 3;
            continue;
        }
        try path.append(allocator, uri[index]);
        index += 1;
    }

    const result = try path.toOwnedSlice(allocator);
    return result;
}

test "lintDocument uses the unsaved buffer tree for semantics" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{
        .sub_path = "buffer.zig",
        .data = "pub fn main() void {}\n",
    });
    const path = try tmp.dir.realPathFileAlloc(testing.io, "buffer.zig", testing.allocator);
    defer testing.allocator.free(path);

    const buffer_source =
        \\const std = @import("std");
        \\const testing = std.testing;
        \\pub fn main() void {
        \\    _ = std;
        \\}
        \\test "check" {
        \\    try std.testing.expect(true);
        \\}
    ;
    const document = try Document.init(
        testing.allocator,
        testing.io,
        "file:///tmp/buffer.zig",
        buffer_source,
        2,
        path,
        null,
    );
    defer document.deinit();

    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    var linted = lintDocument(arena_state.allocator(), testing.io, document, null, null);
    defer linted.deinit();
    try testing.expect(linted.resolver != null);
    linted.linter.lint();
}

test "uriToPath decodes a file URI" {
    const path = try uriToPath(testing.allocator, "file:///tmp/a%20b.zig");
    defer testing.allocator.free(path.?);
    try testing.expectEqualStrings("/tmp/a b.zig", path.?);
}

test "uriToPath rejects a non-file URI" {
    try testing.expect((try uriToPath(testing.allocator, "untitled:foo")) == null);
}

test "only .zig files are linted" {
    try testing.expect(isZigFile("src/main.zig"));
    try testing.expect(!isZigFile("build.zig.zon"));
    try testing.expect(!isZigFile("README.md"));
}

test "lineBounds returns the requested line" {
    const bounds = lineBounds("one\r\ntwo\nthree", 1);
    try testing.expectEqualStrings("two", "one\r\ntwo\nthree"[bounds.start..bounds.end]);
}

test "diagnosticRange uses UTF-16 positions" {
    const text = "const x = \"😀\"; const Foo = @import(\"foo\");\n";
    const range = diagnosticRange(text, 1, 25, .@"utf-16");
    try testing.expectEqual(22, range.start.character);
    try testing.expectEqual(43, range.end.character);
}

test "requestedKind prefers the ziglint action" {
    const custom: protocol.types.CodeAction.Kind = .{
        .custom_value = "source.organizeImports.ziglint",
    };
    const generic: protocol.types.CodeAction.Kind = .@"source.organizeImports";
    const selected = requestedKind(&.{custom}, generic, custom).?;
    try testing.expect(selected.eql(custom));
}
