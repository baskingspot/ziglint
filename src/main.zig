//! ziglint - A linter for Zig source code

const std = @import("std");
const testing = std.testing;
const Io = std.Io;
const Allocator = std.mem.Allocator;
const print = std.debug.print;
const cli = @import("cli");
const build_options = @import("build_options");
pub const version = build_options.version;

const FileConfig = @import("Config.zig");
const Linter = @import("Linter.zig");
const ModuleGraph = @import("ModuleGraph.zig");
const explain = @import("explain.zig");
const fixer = @import("fixer.zig");
const rule_docs = @import("rule_docs.zig");
const rules = @import("rules.zig");
const TypeResolver = @import("TypeResolver.zig");

// ast-grep-ignore: public-struct-field-default -- an options bag; the default is no flags
pub const Config = struct {
    zig_lib_path: ?[]const u8 = null,
    paths: []const []const u8 = &.{},
    only_rules: []const rules.Rule = &.{},
    ignored_rules: []const rules.Rule = &.{},
    file_config: FileConfig = .{},
    verbose: bool = false,
    /// Apply rule fixes in place before reporting. Files are only rewritten
    /// when a rule actually produced an edit and the result parses.
    fix: bool = false,
    explain_rule: ?rules.Rule = null,
    list_rules: bool = false,
};

pub fn main(init: std.process.Init) !u8 {
    const allocator = init.arena.allocator();
    const io = init.io;

    const stderr_file = Io.File.stderr();
    const use_color = detectColorSupport(io, stderr_file, init.environ_map);

    var stderr_buf: [4096]u8 = undefined;
    var stderr_writer = stderr_file.writer(io, &stderr_buf);
    const stderr = &stderr_writer.interface;
    defer stderr.flush() catch {};

    // `initAllocator`, not `init`: this ships a Windows build, and the
    // allocation-free POSIX constructor does not compile there.
    var args = try cli.Args.initAllocator(init.minimal.args, allocator);
    defer args.deinit();

    var config = parseArgs(allocator, &args, stderr) catch |err| switch (err) {
        error.HelpOrVersion => return 0,
        error.InvalidArgs => return 1,
        else => return err,
    };

    // Load config file from first CLI path (or current directory)
    const start_path = if (config.paths.len > 0) config.paths[0] else null;
    config.file_config = FileConfig.load(allocator, io, start_path) catch .{};

    if (config.explain_rule != null or config.list_rules) {
        return printRuleHelp(io, &config, init.environ_map);
    }

    applyOnlyRules(&config);

    // Use CLI paths, then config file paths, then default to "."
    if (config.paths.len == 0) {
        if (config.file_config.paths.len > 0) {
            config.paths = config.file_config.paths;
        } else {
            config.paths = &.{"."};
        }
    }

    const zig_lib_path = config.zig_lib_path orelse detectZigLibPath(allocator, io, stderr) catch null;

    const total_timer = timerStart(io, config.verbose);

    var total_issues: usize = 0;
    for (config.paths) |path| {
        const abs_path = Io.Dir.cwd().realPathFileAlloc(io, path, allocator) catch path;
        const project_root = findProjectRoot(io, abs_path);
        total_issues += try lintPath(allocator, io, path, zig_lib_path, &config, use_color, project_root, stderr);
    }

    if (config.verbose and total_timer != null) {
        const total_ms = @as(f64, @floatFromInt(timerRead(io, total_timer.?))) / 1_000_000.0;
        const dim = if (use_color) "\x1b[2m" else "";
        const cyan = if (use_color) "\x1b[36m" else "";
        const reset = if (use_color) "\x1b[0m" else "";
        try stderr.print("\n{s}{s}Total time:{s} {s}{d:.2}ms{s}\n", .{ dim, cyan, reset, cyan, total_ms, reset });
    }

    return if (total_issues > 0) 1 else 0;
}

fn detectColorSupport(io: Io, file: Io.File, environ_map: *const std.process.Environ.Map) bool {
    // NO_COLOR takes precedence (https://no-color.org/)
    if (environ_map.get("NO_COLOR") != null) return false;
    if (environ_map.get("FORCE_COLOR") != null) return true;
    // Otherwise, use color if stdout is a TTY
    return file.isTty(io) catch false;
}

fn findProjectRoot(io: Io, start_path: []const u8) ?[]const u8 {
    var path = start_path;
    while (true) {
        // Check if build.zig exists in this directory
        const build_zig = Io.Dir.path.join(std.heap.page_allocator, &.{ path, "build.zig" }) catch return null;
        defer std.heap.page_allocator.free(build_zig);

        if (Io.Dir.cwd().access(io, build_zig, .{})) |_| {
            return std.heap.page_allocator.dupe(u8, path) catch null;
        } else |_| {}

        // Move up one directory
        const parent = Io.Dir.path.dirname(path) orelse return null;
        if (std.mem.eql(u8, parent, path)) return null; // at root
        path = parent;
    }
}

fn makeRelativePath(path: []const u8, project_root: ?[]const u8) []const u8 {
    const root = project_root orelse return path;
    if (std.mem.startsWith(u8, path, root)) {
        var rel = path[root.len..];
        // Skip leading path separator
        if (rel.len > 0 and rel[0] == Io.Dir.path.sep) {
            rel = rel[1..];
        }
        if (rel.len > 0) return rel;
    }
    return path;
}

fn timerStart(io: Io, enabled: bool) ?Io.Clock.Timestamp {
    if (!enabled) return null;
    return Io.Clock.Timestamp.now(io, .awake);
}

fn timerRead(io: Io, timer: Io.Clock.Timestamp) u64 {
    const elapsed_ns = timer.untilNow(io).raw.toNanoseconds();
    return @intCast(@max(elapsed_ns, 0));
}

fn parseArgs(allocator: Allocator, args: *cli.Args, writer: *Io.Writer) !Config {
    var config: Config = .{};
    var paths: std.ArrayList([]const u8) = .empty;
    var only_rules: std.ArrayList(rules.Rule) = .empty;
    var ignored_rules: std.ArrayList(rules.Rule) = .empty;

    while (args.next()) |tok| switch (tok) {
        .positional => |path| try paths.append(allocator, path),
        .option => |opt| {
            if (opt.is("zig-lib-path", null)) {
                config.zig_lib_path = args.takeValue(opt) orelse {
                    try writer.writeAll("error: --zig-lib-path requires a path argument\n");
                    return error.InvalidArgs;
                };
            } else if (opt.is("only", null)) {
                const raw = args.takeValue(opt) orelse {
                    try writer.writeAll("error: --only requires a rule code (e.g., Z001)\n");
                    return error.InvalidArgs;
                };
                const rule = parseRuleCode(raw) orelse {
                    try writer.print("error: unknown rule code '{s}'\n", .{raw});
                    return error.InvalidArgs;
                };
                try only_rules.append(allocator, rule);
            } else if (opt.is("ignore", null)) {
                const raw = args.takeValue(opt) orelse {
                    try writer.writeAll("error: --ignore requires a rule code (e.g., Z001)\n");
                    return error.InvalidArgs;
                };
                const rule = parseRuleCode(raw) orelse {
                    try writer.print("error: unknown rule code '{s}'\n", .{raw});
                    return error.InvalidArgs;
                };
                try ignored_rules.append(allocator, rule);
            } else if (opt.is("explain", null)) {
                const raw = args.takeValue(opt) orelse {
                    try writer.writeAll("error: --explain requires a rule code (e.g., Z024)\n");
                    return error.InvalidArgs;
                };
                config.explain_rule = parseRuleCode(raw) orelse {
                    try writer.print("error: unknown rule code '{s}'\n", .{raw});
                    return error.InvalidArgs;
                };
            } else if (opt.isSwitch("list-rules", null)) {
                config.list_rules = true;
            } else if (opt.isSwitch("verbose", null)) {
                config.verbose = true;
            } else if (opt.isSwitch("fix", null)) {
                config.fix = true;
            } else if (opt.isSwitch("help", 'h')) {
                try printUsage(writer);
                return error.HelpOrVersion;
            } else if (opt.isSwitch("version", 'v')) {
                try printVersion(writer);
                return error.HelpOrVersion;
            } else {
                try writer.print("error: unknown option '{f}'\n", .{opt});
                return error.InvalidArgs;
            }
        },
    };

    config.paths = paths.items;
    config.only_rules = only_rules.items;
    config.ignored_rules = ignored_rules.items;
    return config;
}

fn parseRuleCode(code: []const u8) ?rules.Rule {
    const info = @typeInfo(rules.Rule).@"enum";
    inline for (info.field_names, info.field_values) |name, value| {
        if (std.mem.eql(u8, code, name)) {
            return @fromBackingInt(value);
        }
    }
    return null;
}

fn applyOnlyRules(config: *Config) void {
    if (config.only_rules.len == 0) return;

    const info = @typeInfo(rules.Rule).@"enum";
    inline for (info.field_values) |value| {
        const rule: rules.Rule = @fromBackingInt(value);
        config.file_config.setRuleEnabled(rule, false);
    }

    for (config.only_rules) |rule| {
        config.file_config.setRuleEnabled(rule, true);
    }

    // Keep --ignore behavior consistent when used with --only.
    for (config.ignored_rules) |rule| {
        config.file_config.setRuleEnabled(rule, false);
    }
}

fn detectZigLibPath(allocator: Allocator, io: Io, writer: *Io.Writer) !?[]const u8 {
    const result = std.process.run(allocator, io, .{
        .argv = &.{ "zig", "env" },
        .stdout_limit = .limited(64 * 1024),
        .stderr_limit = .limited(4 * 1024),
    }) catch |err| {
        try writer.print("warning: could not run 'zig env': {}\n", .{err});
        return null;
    };
    defer allocator.free(result.stdout);
    defer allocator.free(result.stderr);

    switch (result.term) {
        .exited => |code| if (code != 0) return null,
        else => return null,
    }

    return parseLibDirFromZigEnv(allocator, result.stdout);
}

fn parseLibDirFromZigEnv(allocator: Allocator, output: []const u8) ?[]const u8 {
    const needle = ".lib_dir = \"";
    const start_idx = std.mem.find(u8, output, needle) orelse return null;
    const value_start = start_idx + needle.len;
    const end_idx = std.mem.findPos(u8, output, value_start, "\"") orelse return null;
    return allocator.dupe(u8, output[value_start..end_idx]) catch null;
}

fn lintPath(allocator: Allocator, io: Io, path: []const u8, zig_lib_path: ?[]const u8, config: *const Config, use_color: bool, project_root: ?[]const u8, writer: *Io.Writer) !usize {
    const stat = Io.Dir.cwd().statFile(io, path, .{}) catch |err| {
        try writer.print("error: cannot access '{s}': {}\n", .{ path, err });
        return 1;
    };

    if (stat.kind == .directory) {
        return lintDirectory(allocator, io, path, zig_lib_path, config, use_color, project_root, writer);
    }

    return lintFile(allocator, io, path, zig_lib_path, config, use_color, project_root, writer);
}

fn lintDirectory(allocator: Allocator, io: Io, path: []const u8, zig_lib_path: ?[]const u8, config: *const Config, use_color: bool, project_root: ?[]const u8, writer: *Io.Writer) !usize {
    var dir = Io.Dir.cwd().openDir(io, path, .{ .iterate = true }) catch |err| {
        try writer.print("error: cannot open directory '{s}': {}\n", .{ path, err });
        return 1;
    };
    defer dir.close(io);

    const gitignore = loadGitignore(allocator, io, dir);
    defer if (gitignore) |g| allocator.free(g);

    // Collect all .zig files first
    var files: std.ArrayList([]const u8) = .empty;
    defer {
        for (files.items) |f| allocator.free(f);
        files.deinit(allocator);
    }

    var walker = dir.walk(allocator) catch |err| {
        try writer.print("error: cannot walk directory '{s}': {}\n", .{ path, err });
        return 1;
    };
    defer walker.deinit();

    while (true) {
        // A failed `next` used to end the walk silently, which reports success
        // for the files it never reached.
        const entry = walker.next(io) catch |err| {
            try writer.print("error: cannot walk directory '{s}': {}\n", .{ path, err });
            return 1;
        } orelse break;
        if (shouldSkip(entry.path, gitignore)) continue;
        if (entry.kind != .file) continue;
        if (!std.mem.endsWith(u8, entry.basename, ".zig")) continue;

        const full_path = Io.Dir.path.join(allocator, &.{ path, entry.path }) catch continue;
        files.append(allocator, full_path) catch {
            allocator.free(full_path);
            continue;
        };
    }

    if (files.items.len == 0) return 0;

    // Fix before the module graph is built so it reads the final sources.
    if (config.fix) {
        for (files.items) |file_path| {
            try fixOne(allocator, io, file_path, config, project_root, writer);
        }
    }

    const dim = if (use_color) "\x1b[2m" else "";
    const cyan = if (use_color) "\x1b[36m" else "";
    const reset = if (use_color) "\x1b[0m" else "";

    if (config.verbose) {
        try writer.print("{s}┌─ {s}{s}{s} ({d} files)\n", .{ dim, reset, path, reset, files.items.len });
    }

    const timer = timerStart(io, config.verbose);

    // Build module graph once using first file as root, then add all others
    const graph_start = if (timer) |t| timerRead(io, t) else 0;
    var graph = ModuleGraph.init(allocator, io, files.items[0], zig_lib_path) catch {
        // Fall back to per-file linting without semantics
        if (config.verbose) {
            try writer.print("{s}│ module graph failed, using simple linting{s}\n", .{ dim, reset });
        }
        var total: usize = 0;
        for (files.items) |file_path| {
            total += try lintFileSimple(allocator, io, file_path, config, use_color, project_root, writer);
        }
        return total;
    };
    defer graph.deinit();

    if (config.verbose and timer != null) {
        const elapsed = timerRead(io, timer.?) - graph_start;
        try writer.print("{s}│ module graph:  {s}{d:>7.2}ms{s}\n", .{ dim, cyan, @as(f64, @floatFromInt(elapsed)) / 1_000_000.0, reset });
    }

    // Add remaining files to the graph
    const add_start = if (timer) |t| timerRead(io, t) else 0;
    for (files.items[1..]) |file_path| {
        graph.addModulePublic(file_path);
    }

    if (config.verbose and timer != null and files.items.len > 1) {
        const elapsed = timerRead(io, timer.?) - add_start;
        try writer.print("{s}│ add files:     {s}{d:>7.2}ms{s} ({d} files)\n", .{ dim, cyan, @as(f64, @floatFromInt(elapsed)) / 1_000_000.0, reset, files.items.len - 1 });
    }

    const resolver_start = if (timer) |t| timerRead(io, t) else 0;
    var resolver: TypeResolver = .init(allocator, &graph);
    defer resolver.deinit();

    if (config.verbose and timer != null) {
        const elapsed = timerRead(io, timer.?) - resolver_start;
        try writer.print("{s}│ type resolver: {s}{d:>7.2}ms{s}\n", .{ dim, cyan, @as(f64, @floatFromInt(elapsed)) / 1_000_000.0, reset });
    }

    var total: usize = 0;
    for (files.items) |file_path| {
        total += try lintFileWithGraph(allocator, io, file_path, &graph, &resolver, config, use_color, project_root, writer);
    }

    if (config.verbose and timer != null) {
        const total_time = timerRead(io, timer.?);
        try writer.print("{s}└─ total:        {s}{d:>7.2}ms{s}\n", .{ dim, cyan, @as(f64, @floatFromInt(total_time)) / 1_000_000.0, reset });
    }

    return total;
}

fn shouldSkip(path: []const u8, gitignore: ?[]const u8) bool {
    var iter = std.mem.splitScalar(u8, path, Io.Dir.path.sep);
    while (iter.next()) |component| {
        if (std.mem.startsWith(u8, component, ".")) return true;
        if (std.mem.eql(u8, component, "zig-cache")) return true;
        if (std.mem.eql(u8, component, "zig-out")) return true;
    }

    if (gitignore) |patterns| {
        var lines = std.mem.splitScalar(u8, patterns, '\n');
        while (lines.next()) |line| {
            const pattern = std.mem.trim(u8, line, &std.ascii.whitespace);
            if (pattern.len == 0 or pattern[0] == '#') continue;
            if (matchesGitignore(path, pattern)) return true;
        }
    }

    return false;
}

fn matchesGitignore(path: []const u8, pattern: []const u8) bool {
    const clean_pattern = if (std.mem.endsWith(u8, pattern, "/"))
        pattern[0 .. pattern.len - 1]
    else
        pattern;

    if (std.mem.startsWith(u8, clean_pattern, "/")) {
        return std.mem.startsWith(u8, path, clean_pattern[1..]);
    }

    var iter = std.mem.splitScalar(u8, path, Io.Dir.path.sep);
    while (iter.next()) |component| {
        if (std.mem.eql(u8, component, clean_pattern)) return true;
    }

    return std.mem.find(u8, path, clean_pattern) != null;
}

fn loadGitignore(allocator: Allocator, io: Io, dir: Io.Dir) ?[]const u8 {
    return dir.readFileAlloc(io, ".gitignore", allocator, .limited(1024 * 64)) catch null;
}

fn lintFile(allocator: Allocator, io: Io, path: []const u8, zig_lib_path: ?[]const u8, config: *const Config, use_color: bool, project_root: ?[]const u8, writer: *Io.Writer) !usize {
    if (config.fix) try fixOne(allocator, io, path, config, project_root, writer);

    const timer = timerStart(io, config.verbose);

    const dim = if (use_color) "\x1b[2m" else "";
    const cyan = if (use_color) "\x1b[36m" else "";
    const reset = if (use_color) "\x1b[0m" else "";

    if (config.verbose) {
        try writer.print("{s}┌─ {s}{s}{s}\n", .{ dim, reset, path, reset });
    }

    const graph_start = if (timer) |t| timerRead(io, t) else 0;
    var graph = ModuleGraph.init(allocator, io, path, zig_lib_path) catch {
        return lintFileSimple(allocator, io, path, config, use_color, project_root, writer);
    };
    defer graph.deinit();

    if (config.verbose and timer != null) {
        const elapsed = timerRead(io, timer.?) - graph_start;
        try writer.print("{s}│ module graph:  {s}{d:>7.2}ms{s}\n", .{ dim, cyan, @as(f64, @floatFromInt(elapsed)) / 1_000_000.0, reset });
    }

    const resolver_start = if (timer) |t| timerRead(io, t) else 0;
    var resolver: TypeResolver = .init(allocator, &graph);
    defer resolver.deinit();

    if (config.verbose and timer != null) {
        const elapsed = timerRead(io, timer.?) - resolver_start;
        try writer.print("{s}│ type resolver: {s}{d:>7.2}ms{s}\n", .{ dim, cyan, @as(f64, @floatFromInt(elapsed)) / 1_000_000.0, reset });
    }

    const result = try lintFileWithGraph(allocator, io, path, &graph, &resolver, config, use_color, project_root, writer);

    if (config.verbose and timer != null) {
        const total = timerRead(io, timer.?);
        try writer.print("{s}└─ total:        {s}{d:>7.2}ms{s}\n", .{ dim, cyan, @as(f64, @floatFromInt(total)) / 1_000_000.0, reset });
    }

    return result;
}

fn lintFileSimple(allocator: Allocator, io: Io, path: []const u8, config: *const Config, use_color: bool, project_root: ?[]const u8, writer: *Io.Writer) !usize {
    const source = Io.Dir.cwd().readFileAllocOptions(
        io,
        path,
        allocator,
        .limited(1024 * 1024 * 16),
        .@"1",
        0,
    ) catch |err| {
        try writer.print("error: cannot read '{s}': {}\n", .{ path, err });
        return 1;
    };
    defer allocator.free(source);

    var linter: Linter = .init(allocator, source, path, &config.file_config);
    defer linter.deinit();
    linter.io = io;
    linter.lint();
    return writeDiagnostics(linter.diagnostics.items, config, use_color, project_root, writer);
}

fn lintFileWithGraph(allocator: Allocator, io: Io, path: []const u8, graph: *ModuleGraph, resolver: *TypeResolver, config: *const Config, use_color: bool, project_root: ?[]const u8, writer: *Io.Writer) !usize {
    const mod = graph.getModule(path) orelse {
        return lintFileSimple(allocator, io, path, config, use_color, project_root, writer);
    };

    const dim = if (use_color) "\x1b[2m" else "";
    const cyan = if (use_color) "\x1b[36m" else "";
    const reset = if (use_color) "\x1b[0m" else "";

    var linter: Linter = .initWithSemantics(allocator, mod.source, mod.path, resolver, mod.path, &config.file_config);
    defer linter.deinit();

    linter.io = io;
    linter.verbose = config.verbose;
    linter.use_color = use_color;

    const timer = timerStart(io, config.verbose);
    linter.lint();

    if (config.verbose and timer != null) {
        const elapsed = timerRead(io, timer.?);
        try writer.print("{s}│ linting:       {s}{d:>7.2}ms{s}\n", .{ dim, cyan, @as(f64, @floatFromInt(elapsed)) / 1_000_000.0, reset });
    }

    return writeDiagnostics(linter.diagnostics.items, config, use_color, project_root, writer);
}

/// Applies rule fixes to one file. Failures are reported per file instead of
/// aborting the run: one unreadable path should not skip the rest.
fn fixOne(allocator: Allocator, io: Io, path: []const u8, config: *const Config, project_root: ?[]const u8, writer: *Io.Writer) !void {
    const filter: fixer.Filter = .{
        .config = &config.file_config,
        .ignored_rules = config.ignored_rules,
    };

    const stats = fixer.fixFile(allocator, io, path, filter) catch |err| {
        try writer.print("error: cannot fix '{s}': {}\n", .{ path, err });
        return;
    };

    if (!stats.changed) return;
    try writer.print("fixed: {s} ({d} fixes, {d} passes)\n", .{
        makeRelativePath(path, project_root),
        stats.fixes_applied,
        stats.passes,
    });
}

fn writeDiagnostics(diagnostics: []const Linter.Diagnostic, config: *const Config, use_color: bool, project_root: ?[]const u8, writer: *Io.Writer) !usize {
    var count: usize = 0;
    var rule_counts = std.AutoHashMap(rules.Rule, usize).init(std.heap.page_allocator);
    defer rule_counts.deinit();

    for (diagnostics) |diag| {
        // Track rule counts for verbose output
        if (config.verbose) {
            const entry = rule_counts.getOrPut(diag.rule) catch continue;
            if (!entry.found_existing) {
                entry.value_ptr.* = 0;
            }
            entry.value_ptr.* += 1;
        }

        // Check CLI ignore list
        var ignored = false;
        for (config.ignored_rules) |ignored_rule| {
            if (diag.rule == ignored_rule) {
                ignored = true;
                break;
            }
        }
        // Check config file rule enabled state
        if (!ignored and !config.file_config.isRuleEnabled(diag.rule)) {
            ignored = true;
        }
        if (!ignored) {
            const display_path = makeRelativePath(diag.path, project_root);
            try diag.write(writer, use_color, display_path);
            count += 1;
        }
    }

    // Print rule summary if verbose
    if (config.verbose and rule_counts.count() > 0) {
        const dim = if (use_color) "\x1b[2m" else "";
        const yellow = if (use_color) "\x1b[33m" else "";
        const reset = if (use_color) "\x1b[0m" else "";

        try writer.print("{s}│ rules:{s}\n", .{ dim, reset });
        var iter = rule_counts.iterator();
        while (iter.next()) |entry| {
            try writer.print("{s}│   {s}{s}{s}: {d}{s}\n", .{ dim, yellow, entry.key_ptr.code(), reset, entry.value_ptr.*, reset });
        }
    }

    return count;
}

/// Prints `--explain` / `--list-rules` output to stdout and returns the exit code.
fn printRuleHelp(io: Io, config: *const Config, environ_map: *const std.process.Environ.Map) !u8 {
    const stdout_file = Io.File.stdout();
    const use_color = detectColorSupport(io, stdout_file, environ_map);

    var buf: [8192]u8 = undefined;
    var writer = stdout_file.writer(io, &buf);
    const out = &writer.interface;
    defer out.flush() catch {};

    if (config.explain_rule) |rule| {
        try explain.printRule(out, rule, &config.file_config, use_color);
    } else {
        try explain.printIndex(out, use_color);
    }

    return 0;
}

fn printUsage(writer: *Io.Writer) !void {
    try writer.writeAll(
        \\Usage: ziglint [options] <paths...>
        \\
        \\Lint Zig source files for style and correctness issues.
        \\
        \\Options:
        \\  --explain <rule>      Print documentation for a rule (e.g., Z024).
        \\  --list-rules          List all rules with their titles.
        \\  --only <rule>         Lint only this rule (e.g., Z001). Can be repeated.
        \\                        Runs the rule even if the config disables it.
        \\  --ignore <rule>       Ignore a rule (e.g., Z001). Can be repeated.
        \\  --fix                 Apply the fixes rules offer, then report what is left.
        \\                        Only rewrites a file whose result still parses.
        \\  --zig-lib-path <path> Override the path to the Zig standard library.
        \\                        Auto-detected from 'zig env' if not specified.
        \\  --verbose             Show detailed timing and progress information.
        \\  -h, --help            Show this help message.
        \\  -v, --version         Show version.
        \\
        \\Directories are scanned recursively for .zig files.
        \\
    );
}

fn printVersion(writer: *Io.Writer) !void {
    try writer.writeAll("ziglint " ++ version ++ "\n");
}

test {
    _ = Linter;
    _ = ModuleGraph;
    _ = FileConfig;
    _ = fixer;
    _ = @import("rules.zig");
    _ = @import("doc_comments.zig");
    _ = @import("TypeResolver.zig");
    _ = @import("doc_tests.zig");
    _ = explain;
    _ = rule_docs;
}

test "inaccessible source path counts as a failure" {
    var buffer: [256]u8 = undefined;
    var writer = Io.Writer.fixed(&buffer);
    const issues = try lintPath(testing.allocator, testing.io, "/dev/null/missing.zig", null, &.{}, false, null, &writer);
    try testing.expectEqual(@as(usize, 1), issues);
}

test "unreadable file counts as a failure" {
    var buffer: [256]u8 = undefined;
    var writer = Io.Writer.fixed(&buffer);
    // `/dev/null` is a character device, so nothing can exist below it: the
    // read fails after a path lookup that would otherwise look fine.
    const issues = try lintFileSimple(testing.allocator, testing.io, "/dev/null/missing.zig", &.{}, false, null, &writer);
    try testing.expectEqual(@as(usize, 1), issues);
}

test "directory that cannot be opened counts as a failure" {
    var buffer: [256]u8 = undefined;
    var writer = Io.Writer.fixed(&buffer);
    const issues = try lintDirectory(testing.allocator, testing.io, "/dev/null/missing", null, &.{}, false, null, &writer);
    try testing.expectEqual(@as(usize, 1), issues);
}

test "parseLibDirFromZigEnv" {
    const output =
        \\.{
        \\    .zig_exe = "/usr/bin/zig",
        \\    .lib_dir = "/usr/lib/zig",
        \\    .std_dir = "/usr/lib/zig/std",
        \\}
    ;
    const result = parseLibDirFromZigEnv(testing.allocator, output);
    defer if (result) |r| testing.allocator.free(r);
    try testing.expectEqualStrings("/usr/lib/zig", result.?);
}

test "parseLibDirFromZigEnv: missing field" {
    const output = ".{ .zig_exe = \"/usr/bin/zig\" }";
    try testing.expectEqual(null, parseLibDirFromZigEnv(testing.allocator, output));
}

test "--explain parses a rule code" {
    var buf: [256]u8 = undefined;
    var writer = Io.Writer.fixed(&buf);
    var args = cli.Args.fromSlice(&.{ "--explain", "Z024" });
    const config = try parseArgs(testing.allocator, &args, &writer);

    try testing.expectEqual(rules.Rule.Z024, config.explain_rule.?);
    try testing.expect(!config.list_rules);
}

test "--explain without a code is an argument error" {
    var buf: [256]u8 = undefined;
    var writer = Io.Writer.fixed(&buf);

    try testing.expectError(
        error.InvalidArgs,
        blk: {
            var args = cli.Args.fromSlice(&.{"--explain"});
            break :blk parseArgs(testing.allocator, &args, &writer);
        },
    );
}

test "--explain rejects an unknown rule code" {
    var buf: [256]u8 = undefined;
    var writer = Io.Writer.fixed(&buf);

    try testing.expectError(
        error.InvalidArgs,
        blk: {
            var args = cli.Args.fromSlice(&.{ "--explain", "Z999" });
            break :blk parseArgs(testing.allocator, &args, &writer);
        },
    );
}

test "--list-rules sets the flag" {
    var buf: [256]u8 = undefined;
    var writer = Io.Writer.fixed(&buf);
    var args = cli.Args.fromSlice(&.{"--list-rules"});
    const config = try parseArgs(testing.allocator, &args, &writer);

    try testing.expect(config.list_rules);
    try testing.expectEqual(null, config.explain_rule);
}

test "applyOnlyRules enables selected rules" {
    var config: Config = .{
        .only_rules = &.{ .Z001, .Z033 },
    };

    applyOnlyRules(&config);

    try testing.expect(config.file_config.isRuleEnabled(.Z001));
    try testing.expect(config.file_config.isRuleEnabled(.Z033));
    try testing.expect(!config.file_config.isRuleEnabled(.Z002));
}

test "applyOnlyRules keeps ignore precedence" {
    var config: Config = .{
        .only_rules = &.{ .Z001, .Z002 },
        .ignored_rules = &.{.Z002},
    };

    applyOnlyRules(&config);

    try testing.expect(config.file_config.isRuleEnabled(.Z001));
    try testing.expect(!config.file_config.isRuleEnabled(.Z002));
    try testing.expect(!config.file_config.isRuleEnabled(.Z003));
}
