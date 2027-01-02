//! Configuration file loading and parsing for ziglint.
//! Supports .ziglint.zon config files with rule-specific settings.

const std = @import("std");
const Io = std.Io;
const mem = std.mem;
const Allocator = mem.Allocator;
const testing = std.testing;

const Rule = @import("rules.zig").Rule;

const Config = @This();

/// Global settings
// ast-grep-ignore: public-struct-field-default -- an empty config is the default one
paths: []const []const u8 = &.{},

/// Per-rule configuration
// ast-grep-ignore: public-struct-field-default -- an empty config is the default one
rules: Rule.Config = .{},

/// Returns the effective line length limit for Z024.
pub fn getLineLength(self: *const Config) u32 {
    return self.rules.Z024.max_length;
}

/// Check if a rule is enabled (considering config).
pub fn isRuleEnabled(self: *const Config, rule: Rule) bool {
    const info = @typeInfo(Rule).@"enum";
    inline for (info.field_names, info.field_values) |name, value| {
        if (value == @backingInt(rule)) {
            return @field(self.rules, name).enabled;
        }
    }
    return true;
}

/// Set whether a rule is enabled.
pub fn setRuleEnabled(self: *Config, rule: Rule, enabled: bool) void {
    const info = @typeInfo(Rule).@"enum";
    inline for (info.field_names, info.field_values) |name, value| {
        if (value == @backingInt(rule)) {
            @field(self.rules, name).enabled = enabled;
            return;
        }
    }
}

/// A config with every rule disabled except `rule`. The formatter uses this so
/// a save only sorts imports; it never applies a deletion fix.
pub fn onlyRule(comptime rule: Rule) Config {
    var config: Config = .{};
    const info = @typeInfo(Rule).@"enum";
    inline for (info.field_names) |name| {
        @field(config.rules, name).enabled = false;
    }
    @field(config.rules, @tagName(rule)).enabled = true;
    return config;
}

/// Load config from .ziglint.zon file, searching from start_path up to root.
/// A missing file selects the default config. A file that cannot be read or
/// parsed returns error.InvalidConfig.
pub fn load(allocator: Allocator, io: Io, start_path: ?[]const u8) !Config {
    return loadWithDiagnostic(allocator, io, start_path, null);
}

/// Like `load`, but writes a diagnostic for an invalid file to `diagnostic`.
pub fn loadWithDiagnostic(
    allocator: Allocator,
    io: Io,
    start_path: ?[]const u8,
    diagnostic: ?*Io.Writer,
) !Config {
    const config_path = try findConfigFile(allocator, io, start_path) orelse return .{};
    defer allocator.free(config_path);

    return parseConfigFile(allocator, io, config_path, diagnostic);
}

/// Find .ziglint.zon by walking up from start_path.
fn findConfigFile(allocator: Allocator, io: Io, start_path: ?[]const u8) !?[]const u8 {
    const path = start_path orelse {
        return findConfigInDir(allocator, io, ".");
    };

    const owned_path = Io.Dir.cwd().realPathFileAlloc(io, path, allocator) catch null;
    defer if (owned_path) |p| allocator.free(p);

    var current: []const u8 = if (owned_path) |p| p else path;
    while (true) {
        if (try findConfigInDir(allocator, io, current)) |config_path| {
            return config_path;
        }

        const parent = Io.Dir.path.dirname(current) orelse break;
        if (mem.eql(u8, parent, current)) break;
        current = parent;
    }

    return null;
}

fn findConfigInDir(allocator: Allocator, io: Io, dir_path: []const u8) !?[]const u8 {
    const config_path = try Io.Dir.path.join(allocator, &.{ dir_path, ".ziglint.zon" });
    errdefer allocator.free(config_path);

    Io.Dir.cwd().access(io, config_path, .{}) catch {
        allocator.free(config_path);
        return null;
    };

    return config_path;
}

/// ZON schema for the config file
const ZonConfig = struct {
    paths: ?[]const []const u8 = null,
    rules: ?Rule.Config = null,
};

fn parseConfigFile(
    allocator: Allocator,
    io: Io,
    path: []const u8,
    diagnostic: ?*Io.Writer,
) !Config {
    const source = Io.Dir.cwd().readFileAllocOptions(
        io,
        path,
        allocator,
        .limited(1024 * 1024),
        .@"1",
        0,
    ) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            if (diagnostic) |writer| {
                writer.print("{s}: error: cannot read config: {}\n", .{ path, err }) catch
                    return error.InvalidConfig;
            }
            return error.InvalidConfig;
        },
    };
    defer allocator.free(source);

    return parseConfigSource(allocator, source, path, diagnostic);
}

fn parseConfigSource(
    allocator: Allocator,
    source: [:0]const u8,
    path: []const u8,
    diagnostic: ?*Io.Writer,
) !Config {
    // The parse results live in an arena the caller owns, and here that is a
    // scratch arena: only the strings survive, copied into `allocator`.
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var diagnostics: std.zon.parse.Diagnostics = undefined;
    const zon_config = std.zon.parse.fromSlice(ZonConfig, .{
        .gpa = arena,
        .arena = arena,
        .source = source,
        .diagnostics = &diagnostics,
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.ParseZon => {
            if (diagnostic) |writer| {
                writer.print("{f}\n", .{diagnostics.fmt(path)}) catch
                    return error.InvalidConfig;
            }
            return error.InvalidConfig;
        },
    };

    var config: Config = .{};

    if (zon_config.paths) |zon_paths| {
        const paths = try allocator.alloc([]const u8, zon_paths.len);
        var filled: usize = 0;
        errdefer {
            for (paths[0..filled]) |p| allocator.free(p);
            allocator.free(paths);
        }
        for (zon_paths, 0..) |p, i| {
            paths[i] = try allocator.dupe(u8, p);
            filled = i + 1;
        }
        config.paths = paths;
    }

    if (zon_config.rules) |zon_rules| {
        config.rules = zon_rules;
        const modules = config.rules.Z044.modules;
        if (!(modules.len == 1 and mem.eql(u8, modules[0], "std"))) {
            if (modules.len == 0) {
                config.rules.Z044.modules = &.{};
            } else {
                const copied = try allocator.alloc([]const u8, modules.len);
                var filled: usize = 0;
                errdefer {
                    for (copied[0..filled]) |item| allocator.free(item);
                    allocator.free(copied);
                }
                for (modules, 0..) |module, i| {
                    copied[i] = try allocator.dupe(u8, module);
                    filled = i + 1;
                }
                config.rules.Z044.modules = copied;
            }
        }
    }

    return config;
}

// Tests
test "default config" {
    const config: Config = .{};
    try testing.expectEqual(120, config.getLineLength());
    try testing.expect(config.isRuleEnabled(.Z001));
    try testing.expect(config.isRuleEnabled(.Z024));
    try testing.expect(!config.isRuleEnabled(.Z033));
    try testing.expect(!config.isRuleEnabled(.Z042));
}

test "parse simple config" {
    const source =
        \\.{
        \\    .rules = .{
        \\        .Z024 = .{ .max_length = 100 },
        \\    },
        \\}
    ;
    const config = try parseConfigSource(testing.allocator, source, "test.ziglint.zon", null);
    try testing.expectEqual(100, config.getLineLength());
}

test "parse rules config" {
    const source =
        \\.{
        \\    .rules = .{
        \\        .Z001 = .{ .enabled = false },
        \\        .Z024 = .{ .max_length = 80 },
        \\    },
        \\}
    ;
    const config = try parseConfigSource(testing.allocator, source, "test.ziglint.zon", null);
    try testing.expect(!config.isRuleEnabled(.Z001));
    try testing.expect(config.isRuleEnabled(.Z024));
    try testing.expectEqual(80, config.getLineLength());
}

test "runtime rule check" {
    const config: Config = .{};
    const rule: Rule = .Z001;
    try testing.expect(config.isRuleEnabled(rule));
}

test "set rule enabled" {
    var config: Config = .{};

    try testing.expect(!config.isRuleEnabled(.Z033));
    config.setRuleEnabled(.Z033, true);
    try testing.expect(config.isRuleEnabled(.Z033));

    try testing.expect(!config.isRuleEnabled(.Z042));
    config.setRuleEnabled(.Z042, true);
    try testing.expect(config.isRuleEnabled(.Z042));

    try testing.expect(config.isRuleEnabled(.Z001));
    config.setRuleEnabled(.Z001, false);
    try testing.expect(!config.isRuleEnabled(.Z001));
}

test "onlyRule enables one rule" {
    const config: Config = .onlyRule(.Z039);
    try testing.expect(config.isRuleEnabled(.Z039));
    try testing.expect(!config.isRuleEnabled(.Z001));
    try testing.expect(!config.isRuleEnabled(.Z033));
    try testing.expect(!config.isRuleEnabled(.Z042));
}

test "parse paths config" {
    const source =
        \\.{
        \\    .paths = .{
        \\        "src",
        \\        "lib",
        \\    },
        \\}
    ;
    const config = try parseConfigSource(testing.allocator, source, "test.ziglint.zon", null);
    defer {
        for (config.paths) |item| testing.allocator.free(item);
        testing.allocator.free(config.paths);
    }
    try testing.expectEqual(2, config.paths.len);
    try testing.expectEqualStrings("src", config.paths[0]);
    try testing.expectEqualStrings("lib", config.paths[1]);
}

test "parse Z044 modules config" {
    const source =
        \\.{
        \\    .rules = .{
        \\        .Z044 = .{ .modules = .{ "std", "stdx" } },
        \\    },
        \\}
    ;
    const config = try parseConfigSource(testing.allocator, source, "test.ziglint.zon", null);
    defer {
        for (config.rules.Z044.modules) |item| testing.allocator.free(item);
        testing.allocator.free(config.rules.Z044.modules);
    }
    try testing.expectEqual(2, config.rules.Z044.modules.len);
    try testing.expectEqualStrings("std", config.rules.Z044.modules[0]);
    try testing.expectEqualStrings("stdx", config.rules.Z044.modules[1]);
}

test "load keeps defaults when config is absent" {
    // testing.tmpDir lives under the repo's .zig-cache, where the repo's own
    // .ziglint.zon is an ancestor. Use the system temp dir to test absence.
    const base = testing.environ.getAlloc(testing.allocator, "TMPDIR") catch
        testing.environ.getAlloc(testing.allocator, "TMP") catch
        testing.environ.getAlloc(testing.allocator, "TEMP") catch
        try testing.allocator.dupe(u8, "/tmp");
    defer testing.allocator.free(base);

    var random_bytes: [8]u8 = undefined;
    testing.io.random(&random_bytes);
    const hex = std.fmt.bytesToHex(random_bytes, .lower);
    const name = try testing.allocator.print("ziglint-config-{s}", .{hex[0..]});
    defer testing.allocator.free(name);

    var base_dir = try Io.Dir.cwd().openDir(testing.io, base, .{});
    defer base_dir.close(testing.io);
    try base_dir.createDirPath(testing.io, name);
    defer base_dir.deleteTree(testing.io, name) catch {};
    const root = try base_dir.realPathFileAlloc(testing.io, name, testing.allocator);
    defer testing.allocator.free(root);

    var diagnostic_buf: [256]u8 = undefined;
    var diagnostic: Io.Writer = .fixed(&diagnostic_buf);
    const config: Config = try .loadWithDiagnostic(
        testing.allocator,
        testing.io,
        root,
        &diagnostic,
    );

    try testing.expectEqual(120, config.getLineLength());
    try testing.expect(config.isRuleEnabled(.Z001));
    try testing.expectEqualStrings("", diagnostic.buffered());
}

test "load rejects an invalid config with a diagnostic" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{
        .sub_path = ".ziglint.zon",
        .data = ".{ .rules = ",
    });
    const root = try tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
    defer testing.allocator.free(root);

    var diagnostic_buf: [1024]u8 = undefined;
    var diagnostic: Io.Writer = .fixed(&diagnostic_buf);

    try testing.expectError(
        error.InvalidConfig,
        Config.loadWithDiagnostic(testing.allocator, testing.io, root, &diagnostic),
    );
    try testing.expect(mem.find(u8, diagnostic.buffered(), ".ziglint.zon") != null);
    try testing.expect(mem.find(u8, diagnostic.buffered(), "error:") != null);
}

test "load rejects a config key it does not recognize" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{
        .sub_path = ".ziglint.zon",
        .data = ".{ .exclude = .{ \"src\" } }\n",
    });
    const root = try tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
    defer testing.allocator.free(root);

    try testing.expectError(
        error.InvalidConfig,
        Config.load(testing.allocator, testing.io, root),
    );
}
