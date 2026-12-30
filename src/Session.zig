//! The files that one run lints together, with everything they import.
//!
//! The command and the library (`root.zig`) both lint through this, so they
//! resolve the same types and report the same diagnostics.

const std = @import("std");
const assert = std.debug.assert;
const Io = std.Io;
const Allocator = std.mem.Allocator;

const Config = @import("Config.zig");
const Linter = @import("Linter.zig");
const ModuleGraph = @import("ModuleGraph.zig");
const TypeResolver = @import("TypeResolver.zig");

const Session = @This();

allocator: Allocator,
io: Io,
/// Without it, `std` is not resolved and rules that need its types say less.
zig_lib_path: ?[]const u8,
environ_map: ?*const std.process.Environ.Map,
/// Null until a file loads.
graph: ?ModuleGraph,
/// Points into `graph`, so it is made by the first `linter` call.
resolver: ?TypeResolver,

pub fn init(
    allocator: Allocator,
    io: Io,
    zig_lib_path: ?[]const u8,
    environ_map: ?*const std.process.Environ.Map,
) Session {
    return .{
        .allocator = allocator,
        .io = io,
        .zig_lib_path = zig_lib_path,
        .environ_map = environ_map,
        .graph = null,
        .resolver = null,
    };
}

pub fn deinit(self: *Session) void {
    if (self.resolver) |*resolver| resolver.deinit();
    if (self.graph) |*graph| graph.deinit();
    self.* = undefined;
}

/// Load a file and its imports. Load every file before the first `linter`
/// call. A file that does not load is one `linter` returns null for.
pub fn load(self: *Session, path: []const u8) void {
    assert(self.resolver == null);
    if (self.graph) |*graph| return graph.addModulePublic(path);
    self.graph = ModuleGraph.initEnv(
        self.allocator,
        self.io,
        path,
        self.zig_lib_path,
        self.environ_map,
    ) catch null;
}

/// Lint `source` instead of what is on disk for a loaded file. Files that
/// import it see `source` too.
pub fn setSource(self: *Session, path: []const u8, source: [:0]const u8) !void {
    assert(self.resolver == null);
    const graph = if (self.graph) |*graph| graph else return;
    graph.setModuleSource(path, source) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        // Not on disk, so nothing imports it and `linter` returns null.
        else => {},
    };
}

/// A linter for one loaded file, ready for `lint`, or null when the file did
/// not load. It borrows from the session. The session must not move afterwards.
pub fn linter(self: *Session, path: []const u8, config: *const Config) ?Linter {
    const graph = if (self.graph) |*graph| graph else return null;
    const module = graph.getModule(path) orelse return null;
    if (self.resolver == null) self.resolver = .init(self.allocator, graph);
    return .initWithBorrowedTree(
        self.allocator,
        module.source,
        module.path,
        module.tree,
        &self.resolver.?,
        module.path,
        config,
    );
}
