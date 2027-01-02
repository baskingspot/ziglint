//! ziglint - A linter for Zig source code

const std = @import("std");
const print = std.debug.print;
const heap = std.heap;
const Io = std.Io;
const mem = std.mem;
const Allocator = mem.Allocator;
const process = std.process;
const testing = std.testing;
const builtin = @import("builtin");
const build_options = @import("build_options");

const cli = @import("cli");

const FileConfig = @import("Config.zig");
const explain = @import("explain.zig");
const fixer = @import("fixer.zig");
const Linter = @import("Linter.zig");
const lsp_server = @import("lsp.zig");
const ModuleGraph = @import("ModuleGraph.zig");
const rule_docs = @import("rule_docs.zig");
const rules = @import("rules.zig");
const Session = @import("Session.zig");
const zig_env = @import("zig_env.zig");

pub const version = build_options.version;

/// Output format for lint findings.
pub const OutputFormat = enum { text, json };

// ast-grep-ignore: public-struct-field-default -- an options bag; the default is no flags
pub const Config = struct {
    zig_lib_path: ?[]const u8 = null,
    /// `--format`: text is one line per finding; json is one object per
    /// finding on stdout.
    output_format: OutputFormat = .text,
    /// Where JSON findings go. `main` points it at stdout; tests can supply
    /// a buffer.
    json_writer: ?*Io.Writer = null,
    paths: []const []const u8 = &.{},
    only_rules: []const rules.Rule = &.{},
    ignored_rules: []const rules.Rule = &.{},
    file_config: FileConfig = .{},
    verbose: bool = false,
    /// Apply rule fixes in place before reporting. Files are only rewritten
    /// when a rule actually produced an edit and the result parses.
    fix: bool = false,
    /// `ziglint fmt`: sort imports and run `zig fmt`. With `stdin`, the buffer
    /// comes from stdin and the result goes to stdout.
    format: bool = false,
    /// `ziglint lsp`: run the language server on stdin/stdout.
    lsp: bool = false,
    stdin: bool = false,
    /// With `fmt`, list files that would change; do not write.
    check: bool = false,
    explain_rule: ?rules.Rule = null,
    list_rules: bool = false,
    /// Environment for package module lookup. Set by `main`; null in tests.
    environ_map: ?*const process.Environ.Map = null,
};

pub fn main(init: process.Init) !u8 {
    const allocator = init.arena.allocator();
    const io = init.io;

    const stderr_file: Io.File = .stderr();
    const use_color = detectColorSupport(io, stderr_file, init.environ_map);

    var stderr_buf: [4096]u8 = undefined;
    var stderr_writer = stderr_file.writer(io, &stderr_buf);
    const stderr = &stderr_writer.interface;
    defer stderr.flush() catch {};

    // `initAllocator`, not `init`: this ships a Windows build, and the
    // allocation-free POSIX constructor does not compile there.
    var args: cli.Args = try .initAllocator(init.minimal.args, allocator);
    defer args.deinit();

    return run(allocator, init.gpa, io, &args, init.environ_map, use_color, stderr);
}

fn run(
    allocator: Allocator,
    gpa: Allocator,
    io: Io,
    args: *cli.Args,
    environ_map: *const process.Environ.Map,
    use_color: bool,
    stderr: *Io.Writer,
) !u8 {
    var config = parseArgs(allocator, args, stderr) catch |err| switch (err) {
        error.HelpOrVersion => return 0,
        error.InvalidArgs => return 1,
        else => return err,
    };
    config.environ_map = environ_map;

    var json_buf: [64 * 1024]u8 = undefined;
    var json_writer = Io.File.stdout().writer(io, &json_buf);
    if (config.output_format == .json) config.json_writer = &json_writer.interface;
    defer if (config.output_format == .json) json_writer.interface.flush() catch {};

    // Load config file from first CLI path (or current directory)
    const start_path = if (config.paths.len > 0) config.paths[0] else null;
    config.file_config = FileConfig.loadWithDiagnostic(
        allocator,
        io,
        start_path,
        stderr,
    ) catch |err| switch (err) {
        error.InvalidConfig => return 1,
        error.OutOfMemory => return err,
    };

    if (config.lsp) {
        try lsp_server.run(gpa, io, environ_map);
        return 0;
    }

    if (config.format) {
        if (!config.stdin) resolvePaths(&config);
        return runFormat(allocator, io, &config);
    }
    if (config.stdin or config.check) {
        if (config.stdin) print("error: --stdin requires the fmt command\n", .{});
        if (config.check) print("error: --check requires the fmt command\n", .{});
        return 1;
    }

    if (config.explain_rule != null or config.list_rules) {
        return printRuleHelp(io, &config, environ_map);
    }

    applyOnlyRules(&config);

    resolvePaths(&config);

    const zig_lib_path = config.zig_lib_path orelse detectZigLibPath(
        allocator,
        io,
        stderr,
    ) catch null;

    const total_timer = timerStart(io, config.verbose);

    var total_issues: usize = 0;
    for (config.paths) |path| {
        const abs_path = Io.Dir.cwd().realPathFileAlloc(io, path, allocator) catch path;
        const project_root = findProjectRoot(io, abs_path);
        total_issues += try lintPath(
            allocator,
            io,
            path,
            zig_lib_path,
            &config,
            use_color,
            project_root,
            stderr,
        );
    }

    if (config.verbose and total_timer != null) {
        const total_ms = @as(f64, @floatFromInt(timerRead(io, total_timer.?))) / 1_000_000.0;
        const dim = if (use_color) "\x1b[2m" else "";
        const cyan = if (use_color) "\x1b[36m" else "";
        const reset = if (use_color) "\x1b[0m" else "";
        try stderr.print(
            "\n{s}{s}Total time:{s} {s}{d:.2}ms{s}\n",
            .{ dim, cyan, reset, cyan, total_ms, reset },
        );
    }

    return exitCode(total_issues);
}

fn exitCode(total_issues: usize) u8 {
    return if (total_issues > 0) 1 else 0;
}

/// Use CLI paths, then config file paths, then the current directory.
fn resolvePaths(config: *Config) void {
    if (config.paths.len != 0) return;
    if (config.file_config.paths.len > 0) {
        config.paths = config.file_config.paths;
    } else {
        config.paths = &.{"."};
    }
}

fn detectColorSupport(io: Io, file: Io.File, environ_map: *const process.Environ.Map) bool {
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
        const build_zig = Io.Dir.path.join(
            heap.page_allocator,
            &.{ path, "build.zig" },
        ) catch return null;
        defer heap.page_allocator.free(build_zig);

        if (Io.Dir.cwd().access(io, build_zig, .{})) |_| {
            return heap.page_allocator.dupe(u8, path) catch null;
        } else |_| {}

        // Move up one directory
        const parent = Io.Dir.path.dirname(path) orelse return null;
        if (mem.eql(u8, parent, path)) return null; // at root
        path = parent;
    }
}

fn makeRelativePath(path: []const u8, project_root: ?[]const u8) []const u8 {
    const root = project_root orelse return path;
    if (mem.startsWith(u8, path, root)) {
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
    return .now(io, .awake);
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
    var seen_fmt = false;

    while (args.next()) |tok| switch (tok) {
        .positional => |path| {
            if (!seen_fmt and !config.format and mem.eql(u8, path, "fmt")) {
                config.format = true;
                seen_fmt = true;
            } else if (!config.lsp and mem.eql(u8, path, "lsp")) {
                config.lsp = true;
            } else {
                try paths.append(allocator, path);
            }
        },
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
            } else if (opt.is("format", null)) {
                const raw = args.takeValue(opt) orelse {
                    try writer.writeAll("error: --format requires a value (json or text)\n");
                    return error.InvalidArgs;
                };
                if (mem.eql(u8, raw, "json")) {
                    config.output_format = .json;
                } else if (mem.eql(u8, raw, "text")) {
                    config.output_format = .text;
                } else {
                    try writer.print(
                        "error: unknown format '{s}' (expected 'json' or 'text')\n",
                        .{raw},
                    );
                    return error.InvalidArgs;
                }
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
            } else if (opt.isSwitch("stdin", null)) {
                config.stdin = true;
            } else if (opt.isSwitch("check", null)) {
                config.check = true;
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
        if (mem.eql(u8, code, name)) {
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
    return zig_env.detect(allocator, io) catch |err| {
        try writer.print("warning: could not run 'zig env': {}\n", .{err});
        return null;
    };
}

fn lintPath(
    allocator: Allocator,
    io: Io,
    path: []const u8,
    zig_lib_path: ?[]const u8,
    config: *const Config,
    use_color: bool,
    project_root: ?[]const u8,
    writer: *Io.Writer,
) !usize {
    const stat = Io.Dir.cwd().statFile(io, path, .{}) catch |err| {
        try writer.print("error: cannot access '{s}': {}\n", .{ path, err });
        return 1;
    };

    if (stat.kind == .directory) {
        return lintDirectory(
            allocator,
            io,
            path,
            zig_lib_path,
            config,
            use_color,
            project_root,
            writer,
        );
    }

    return lintFile(allocator, io, path, zig_lib_path, config, use_color, project_root, writer);
}

fn lintDirectory(
    allocator: Allocator,
    io: Io,
    path: []const u8,
    zig_lib_path: ?[]const u8,
    config: *const Config,
    use_color: bool,
    project_root: ?[]const u8,
    writer: *Io.Writer,
) !usize {
    var dir = Io.Dir.cwd().openDir(io, path, .{ .iterate = true }) catch |err| {
        try writer.print("error: cannot open directory '{s}': {}\n", .{ path, err });
        return 1;
    };
    defer dir.close(io);

    const gitignore = loadGitignore(allocator, io, dir);
    defer if (gitignore) |g| allocator.free(g);

    // Collect all Zig and ZON files first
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
        if (!isZigOrZon(entry.basename)) continue;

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
            try fixOne(allocator, io, file_path, zig_lib_path, config, project_root, writer);
        }
    }

    const dim = if (use_color) "\x1b[2m" else "";
    const cyan = if (use_color) "\x1b[36m" else "";
    const reset = if (use_color) "\x1b[0m" else "";

    if (config.verbose) {
        try writer.print(
            "{s}┌─ {s}{s}{s} ({d} files)\n",
            .{ dim, reset, path, reset, files.items.len },
        );
    }

    const timer = timerStart(io, config.verbose);

    const graph_start = if (timer) |t| timerRead(io, t) else 0;
    var session: Session = .init(allocator, io, zig_lib_path, config.environ_map);
    defer session.deinit();
    for (files.items) |file_path| session.load(file_path);

    if (config.verbose and timer != null) {
        const elapsed = timerRead(io, timer.?) - graph_start;
        try writer.print(
            "{s}│ module graph:  {s}{d:>7.2}ms{s}\n",
            .{ dim, cyan, @as(f64, @floatFromInt(elapsed)) / 1_000_000.0, reset },
        );
    }

    var total: usize = 0;
    for (files.items) |file_path| {
        total += try lintFileInSession(
            allocator,
            io,
            file_path,
            &session,
            config,
            use_color,
            project_root,
            writer,
        );
    }

    if (config.verbose and timer != null) {
        const total_time = timerRead(io, timer.?);
        try writer.print(
            "{s}└─ total:        {s}{d:>7.2}ms{s}\n",
            .{ dim, cyan, @as(f64, @floatFromInt(total_time)) / 1_000_000.0, reset },
        );
    }

    return total;
}

fn shouldSkip(path: []const u8, gitignore: ?[]const u8) bool {
    var iter = mem.splitScalar(u8, path, Io.Dir.path.sep);
    while (iter.next()) |component| {
        if (mem.startsWith(u8, component, ".")) return true;
        if (mem.eql(u8, component, "zig-cache")) return true;
        if (mem.eql(u8, component, "zig-out")) return true;
        if (mem.eql(u8, component, "zig-pkg")) return true;
    }

    if (gitignore) |patterns| {
        var lines = mem.splitScalar(u8, patterns, '\n');
        while (lines.next()) |line| {
            const pattern = mem.trim(u8, line, &std.ascii.whitespace);
            if (pattern.len == 0 or pattern[0] == '#') continue;
            if (matchesGitignore(path, pattern)) return true;
        }
    }

    return false;
}

fn matchesGitignore(path: []const u8, pattern: []const u8) bool {
    const clean_pattern = if (mem.endsWith(u8, pattern, "/"))
        pattern[0 .. pattern.len - 1]
    else
        pattern;

    if (mem.startsWith(u8, clean_pattern, "/")) {
        return mem.startsWith(u8, path, clean_pattern[1..]);
    }

    var iter = mem.splitScalar(u8, path, Io.Dir.path.sep);
    while (iter.next()) |component| {
        if (mem.eql(u8, component, clean_pattern)) return true;
    }

    return mem.find(u8, path, clean_pattern) != null;
}

fn loadGitignore(allocator: Allocator, io: Io, dir: Io.Dir) ?[]const u8 {
    return dir.readFileAlloc(io, ".gitignore", allocator, .limited(1024 * 64)) catch null;
}

fn lintFile(
    allocator: Allocator,
    io: Io,
    path: []const u8,
    zig_lib_path: ?[]const u8,
    config: *const Config,
    use_color: bool,
    project_root: ?[]const u8,
    writer: *Io.Writer,
) !usize {
    if (config.fix) try fixOne(allocator, io, path, zig_lib_path, config, project_root, writer);

    const timer = timerStart(io, config.verbose);

    const dim = if (use_color) "\x1b[2m" else "";
    const cyan = if (use_color) "\x1b[36m" else "";
    const reset = if (use_color) "\x1b[0m" else "";

    if (config.verbose) {
        try writer.print("{s}┌─ {s}{s}{s}\n", .{ dim, reset, path, reset });
    }

    const graph_start = if (timer) |t| timerRead(io, t) else 0;
    var session: Session = .init(allocator, io, zig_lib_path, config.environ_map);
    defer session.deinit();
    session.load(path);

    if (config.verbose and timer != null) {
        const elapsed = timerRead(io, timer.?) - graph_start;
        try writer.print(
            "{s}│ module graph:  {s}{d:>7.2}ms{s}\n",
            .{ dim, cyan, @as(f64, @floatFromInt(elapsed)) / 1_000_000.0, reset },
        );
    }

    const result = try lintFileInSession(
        allocator,
        io,
        path,
        &session,
        config,
        use_color,
        project_root,
        writer,
    );

    if (config.verbose and timer != null) {
        const total = timerRead(io, timer.?);
        try writer.print(
            "{s}└─ total:        {s}{d:>7.2}ms{s}\n",
            .{ dim, cyan, @as(f64, @floatFromInt(total)) / 1_000_000.0, reset },
        );
    }

    return result;
}

fn lintFileSimple(
    allocator: Allocator,
    io: Io,
    path: []const u8,
    config: *const Config,
    use_color: bool,
    project_root: ?[]const u8,
    writer: *Io.Writer,
) !usize {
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

fn lintFileInSession(
    allocator: Allocator,
    io: Io,
    path: []const u8,
    session: *Session,
    config: *const Config,
    use_color: bool,
    project_root: ?[]const u8,
    writer: *Io.Writer,
) !usize {
    var linter = session.linter(path, &config.file_config) orelse {
        return lintFileSimple(allocator, io, path, config, use_color, project_root, writer);
    };

    const dim = if (use_color) "\x1b[2m" else "";
    const cyan = if (use_color) "\x1b[36m" else "";
    const reset = if (use_color) "\x1b[0m" else "";

    defer linter.deinit();

    linter.io = io;
    linter.verbose = config.verbose;
    linter.use_color = use_color;

    const timer = timerStart(io, config.verbose);
    linter.lint();

    if (config.verbose and timer != null) {
        const elapsed = timerRead(io, timer.?);
        try writer.print(
            "{s}│ linting:       {s}{d:>7.2}ms{s}\n",
            .{ dim, cyan, @as(f64, @floatFromInt(elapsed)) / 1_000_000.0, reset },
        );
    }

    return writeDiagnostics(linter.diagnostics.items, config, use_color, project_root, writer);
}

/// Applies rule fixes to one file. Failures are reported per file instead of
/// aborting the run: one unreadable path should not skip the rest.
fn fixOne(
    allocator: Allocator,
    io: Io,
    path: []const u8,
    zig_lib_path: ?[]const u8,
    config: *const Config,
    project_root: ?[]const u8,
    writer: *Io.Writer,
) !void {
    // The graph is built before the fix passes so semantic rules such as
    // Z038 can offer their edits. Without it the pass is syntactic only.
    var graph: ?ModuleGraph = ModuleGraph.initEnv(
        allocator,
        io,
        path,
        zig_lib_path,
        config.environ_map,
    ) catch null;
    defer if (graph) |*g| g.deinit();

    const filter: fixer.Filter = .{
        .config = &config.file_config,
        .ignored_rules = config.ignored_rules,
        .semantics = if (graph) |*g|
            .{ .graph = g, .module_path = path }
        else
            null,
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

fn writeDiagnostics(
    diagnostics: []Linter.Diagnostic,
    config: *const Config,
    use_color: bool,
    project_root: ?[]const u8,
    writer: *Io.Writer,
) !usize {
    mem.sort(Linter.Diagnostic, diagnostics, {}, diagnosticBefore);

    var count: usize = 0;
    var rule_counts: std.AutoHashMap(rules.Rule, usize) = .init(heap.page_allocator);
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
            if (config.output_format == .json) {
                var message: Io.Writer.Allocating = .init(heap.page_allocator);
                defer message.deinit();
                try diag.rule.writeMessage(&message.writer, diag.context, false);
                try writeJsonFinding(
                    config.json_writer orelse writer,
                    diag,
                    display_path,
                    message.written(),
                );
            } else {
                try diag.write(writer, use_color, display_path);
            }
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
            try writer.print(
                "{s}│   {s}{s}{s}: {d}{s}\n",
                .{ dim, yellow, entry.key_ptr.code(), reset, entry.value_ptr.*, reset },
            );
        }
    }

    return count;
}

fn diagnosticBefore(_: void, a: Linter.Diagnostic, b: Linter.Diagnostic) bool {
    if (a.line != b.line) return a.line < b.line;
    if (a.column != b.column) return a.column < b.column;
    const a_rule = @backingInt(a.rule);
    const b_rule = @backingInt(b.rule);
    if (a_rule != b_rule) return a_rule < b_rule;
    return mem.lessThan(u8, a.context, b.context);
}

/// One JSON object per line with the five promised keys: code, path, line,
/// column, and message.
fn writeJsonFinding(
    writer: *Io.Writer,
    diag: Linter.Diagnostic,
    display_path: []const u8,
    message: []const u8,
) !void {
    var json: std.json.Stringify = .{ .writer = writer };
    try json.beginObject();
    try json.objectField("code");
    try json.write(diag.rule.code());
    try json.objectField("path");
    try json.write(display_path);
    try json.objectField("line");
    try json.write(diag.line);
    try json.objectField("column");
    try json.write(diag.column);
    try json.objectField("message");
    try json.write(message);
    try json.endObject();
    try writer.writeByte('\n');
}

/// Prints `--explain` / `--list-rules` output to stdout and returns the exit code.
fn printRuleHelp(io: Io, config: *const Config, environ_map: *const process.Environ.Map) !u8 {
    const stdout_file: Io.File = .stdout();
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

fn formatBuffer(
    allocator: Allocator,
    io: Io,
    source: [:0]const u8,
    file_config: *const FileConfig,
    ignored_rules: []const rules.Rule,
    sort_imports: bool,
) ![]u8 {
    var input: []const u8 = source;
    var sorted: ?[:0]u8 = null;
    defer if (sorted) |text| allocator.free(text);

    if (sort_imports) {
        var rule_config: FileConfig = .onlyRule(.Z039);
        if (!file_config.isRuleEnabled(.Z039)) rule_config.setRuleEnabled(.Z039, false);

        var stats: fixer.Stats = .{};
        const filter: fixer.Filter = .{
            .config = &rule_config,
            .ignored_rules = ignored_rules,
        };
        sorted = fixer.fixSource(allocator, source, filter, &stats) catch null;
        if (sorted) |text| input = text;
    }

    return runZigFmt(allocator, io, input, false);
}

fn runFormat(allocator: Allocator, io: Io, config: *const Config) !u8 {
    if (config.stdin) {
        if (config.check) {
            print("error: --check does not apply to --stdin\n", .{});
            return 1;
        }
        if (config.paths.len != 0) {
            print("error: --stdin does not take paths\n", .{});
            return 1;
        }
        return runFormatStdin(allocator, io, config);
    }
    return runFormatPaths(allocator, io, config);
}

fn runFormatPaths(allocator: Allocator, io: Io, config: *const Config) !u8 {
    var failures: usize = 0;
    for (config.paths) |path| {
        failures += try formatPath(allocator, io, path, config);
    }
    return if (failures > 0) 1 else 0;
}

fn formatPath(allocator: Allocator, io: Io, path: []const u8, config: *const Config) !usize {
    const stat = Io.Dir.cwd().statFile(io, path, .{}) catch |err| {
        print("error: cannot access '{s}': {}\n", .{ path, err });
        return 1;
    };
    if (stat.kind == .directory) return formatDirectory(allocator, io, path, config);
    return formatFile(allocator, io, path, config);
}

fn formatDirectory(allocator: Allocator, io: Io, path: []const u8, config: *const Config) !usize {
    var dir = Io.Dir.cwd().openDir(io, path, .{ .iterate = true }) catch |err| {
        print("error: cannot open directory '{s}': {}\n", .{ path, err });
        return 1;
    };
    defer dir.close(io);

    const gitignore = loadGitignore(allocator, io, dir);
    defer if (gitignore) |g| allocator.free(g);

    var files: std.ArrayList([]const u8) = .empty;
    defer {
        for (files.items) |file| allocator.free(file);
        files.deinit(allocator);
    }

    var walker = dir.walk(allocator) catch |err| {
        print("error: cannot walk directory '{s}': {}\n", .{ path, err });
        return 1;
    };
    defer walker.deinit();

    while (true) {
        const entry = walker.next(io) catch |err| {
            print("error: cannot walk directory '{s}': {}\n", .{ path, err });
            return 1;
        } orelse break;
        if (shouldSkip(entry.path, gitignore)) continue;
        if (entry.kind != .file) continue;
        if (!isZigOrZon(entry.basename)) continue;

        const full_path = Io.Dir.path.join(allocator, &.{ path, entry.path }) catch continue;
        files.append(allocator, full_path) catch {
            allocator.free(full_path);
            continue;
        };
    }

    mem.sort([]const u8, files.items, {}, lessThanPath);
    var failures: usize = 0;
    for (files.items) |file_path| {
        failures += try formatFile(allocator, io, file_path, config);
    }
    return failures;
}

fn formatFile(allocator: Allocator, io: Io, path: []const u8, config: *const Config) !usize {
    const is_zon = mem.endsWith(u8, path, ".zon");
    if (!mem.endsWith(u8, path, ".zig") and !is_zon) {
        print("error: not a Zig or ZON file: '{s}'\n", .{path});
        return 1;
    }

    const max_bytes = 16 * 1024 * 1024;
    const source = Io.Dir.cwd().readFileAllocOptions(
        io,
        path,
        allocator,
        .limited(max_bytes),
        .@"1",
        0,
    ) catch |err| {
        print("error: cannot read '{s}': {}\n", .{ path, err });
        return 1;
    };
    defer allocator.free(source);

    const sort_imports = inLintScope(allocator, io, path, config.file_config.paths);
    const formatted = if (is_zon)
        runZigFmt(allocator, io, source, true) catch |err| {
            print("error: cannot format '{s}': {}\n", .{ path, err });
            return 1;
        }
    else
        formatBuffer(
            allocator,
            io,
            source,
            &config.file_config,
            config.ignored_rules,
            sort_imports,
        ) catch |err| {
            print("error: cannot format '{s}': {}\n", .{ path, err });
            return 1;
        };
    defer allocator.free(formatted);

    if (mem.eql(u8, formatted, source)) return 0;

    if (config.check) {
        print("would format: {s}\n", .{path});
        return 1;
    }

    Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = formatted }) catch |err| {
        print("error: cannot write '{s}': {}\n", .{ path, err });
        return 1;
    };
    print("formatted: {s}\n", .{path});
    return 0;
}

fn inLintScope(allocator: Allocator, io: Io, path: []const u8, scopes: []const []const u8) bool {
    if (scopes.len == 0) return true;

    var arena_state: heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const absolute = Io.Dir.cwd().realPathFileAlloc(io, path, arena) catch path;
    for (scopes) |scope| {
        const absolute_scope = Io.Dir.cwd().realPathFileAlloc(io, scope, arena) catch scope;

        if (mem.eql(u8, absolute, absolute_scope)) return true;
        if (absolute.len > absolute_scope.len and
            mem.startsWith(u8, absolute, absolute_scope) and
            absolute[absolute_scope.len] == Io.Dir.path.sep) return true;
    }
    return false;
}

fn isZigOrZon(basename: []const u8) bool {
    return mem.endsWith(u8, basename, ".zig") or mem.endsWith(u8, basename, ".zon");
}

fn lessThanPath(_: void, a: []const u8, b: []const u8) bool {
    return mem.lessThan(u8, a, b);
}

/// `ziglint fmt --stdin`: apply only Z039, then let the project's `zig fmt`
/// own the layout. Diagnostics never touch stdout; a parse error or a missing
/// `zig` passes the original buffer through unchanged.
fn runFormatStdin(allocator: Allocator, io: Io, config: *const Config) !u8 {
    var stdout_buf: [64 * 1024]u8 = undefined;
    var stdout_writer = Io.File.stdout().writer(io, &stdout_buf);
    const stdout = &stdout_writer.interface;
    defer stdout.flush() catch {};

    const max_bytes = 16 * 1024 * 1024;
    var stdin_buf: [64 * 1024]u8 = undefined;
    var stdin_reader = Io.File.stdin().reader(io, &stdin_buf);
    const raw = stdin_reader.interface.allocRemaining(allocator, .limited(max_bytes)) catch |err| {
        print("ziglint fmt: cannot read stdin: {}\n", .{err});
        return 1;
    };
    defer allocator.free(raw);
    const source = allocator.dupeSentinel(u8, raw, 0) catch return 1;
    defer allocator.free(source);

    const formatted = formatBuffer(
        allocator,
        io,
        source,
        &config.file_config,
        config.ignored_rules,
        true,
    ) catch |err| {
        print("ziglint fmt: zig fmt failed: {}\n", .{err});
        try stdout.writeAll(source);
        return 0;
    };
    defer allocator.free(formatted);

    try stdout.writeAll(formatted);
    return 0;
}

fn runZigFmt(allocator: Allocator, io: Io, input: []const u8, zon: bool) ![]u8 {
    const zig_exe = if (builtin.os.tag == .windows) "zig.exe" else "zig";
    const argv: []const []const u8 = if (zon)
        &.{ zig_exe, "fmt", "--zon", "--stdin" }
    else
        &.{ zig_exe, "fmt", "--stdin" };
    var child = try process.spawn(io, .{
        .argv = argv,
        .stdin = .pipe,
        .stdout = .pipe,
        .stderr = .pipe,
    });
    defer child.kill(io);
    defer if (child.stdin) |file| file.close(io);
    defer if (child.stdout) |file| file.close(io);
    defer if (child.stderr) |file| file.close(io);

    {
        var buffer: [4096]u8 = undefined;
        var writer = child.stdin.?.writer(io, &buffer);
        try writer.interface.writeAll(input);
        try writer.interface.flush();
        child.stdin.?.close(io);
        child.stdin = null;
    }

    const max_bytes = 16 * 1024 * 1024;
    var out_buf: [64 * 1024]u8 = undefined;
    var out_reader = child.stdout.?.reader(io, &out_buf);
    const out = try out_reader.interface.allocRemaining(allocator, .limited(max_bytes));
    child.stdout.?.close(io);
    child.stdout = null;

    var err_buf: [4096]u8 = undefined;
    var err_reader = child.stderr.?.reader(io, &err_buf);
    const child_err = err_reader.interface.allocRemaining(
        allocator,
        .limited(64 * 1024),
    ) catch try allocator.dupe(u8, "");
    defer allocator.free(child_err);
    child.stderr.?.close(io);
    child.stderr = null;

    const term = try child.wait(io);
    const ok = switch (term) {
        .exited => |code| code == 0,
        else => false,
    };
    if (!ok) {
        if (child_err.len > 0) print("{s}", .{child_err});
        allocator.free(out);
        return error.ZigFmtFailed;
    }
    return out;
}

test "fmt --stdin parses" {
    var buf: [256]u8 = undefined;
    var writer: Io.Writer = .fixed(&buf);
    var args: cli.Args = .fromSlice(&.{ "fmt", "--stdin" });
    const config = try parseArgs(testing.allocator, &args, &writer);

    try testing.expect(config.format);
    try testing.expect(config.stdin);
    try testing.expectEqual(0, config.paths.len);
}

test "fmt keeps a path after the command" {
    var buf: [256]u8 = undefined;
    var writer: Io.Writer = .fixed(&buf);
    var args: cli.Args = .fromSlice(&.{ "fmt", "src" });
    var arena_state: heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const config = try parseArgs(arena_state.allocator(), &args, &writer);

    try testing.expect(config.format);
    try testing.expectEqual(1, config.paths.len);
    try testing.expectEqualStrings("src", config.paths[0]);
}

test "formatBuffer sorts imports and delegates layout" {
    const source = try testing.allocator.dupeSentinel(
        u8,
        "const zzz = @import(\"zzz.zig\");\nconst std = @import(\"std\");\n",
        0,
    );
    defer testing.allocator.free(source);
    const file_config: FileConfig = .{};

    const formatted = try formatBuffer(
        testing.allocator,
        testing.io,
        source,
        &file_config,
        &.{},
        true,
    );
    defer testing.allocator.free(formatted);

    try testing.expectEqualStrings(
        "const std = @import(\"std\");\n\nconst zzz = @import(\"zzz.zig\");\n",
        formatted,
    );

    const again_source = try testing.allocator.dupeSentinel(u8, formatted, 0);
    defer testing.allocator.free(again_source);
    const again = try formatBuffer(
        testing.allocator,
        testing.io,
        again_source,
        &file_config,
        &.{},
        true,
    );
    defer testing.allocator.free(again);
    try testing.expectEqualStrings(formatted, again);
}

test "formatBuffer sorts aliases by resolved path" {
    const source = try testing.allocator.dupeSentinel(
        u8,
        "const std = @import(\"std\");\n" ++
            "const Allocator = std.mem.Allocator;\n" ++
            "const print = std.debug.print;\n",
        0,
    );
    defer testing.allocator.free(source);
    const file_config: FileConfig = .{};

    const formatted = try formatBuffer(
        testing.allocator,
        testing.io,
        source,
        &file_config,
        &.{},
        true,
    );
    defer testing.allocator.free(formatted);

    try testing.expectEqualStrings(
        "const std = @import(\"std\");\n" ++
            "const print = std.debug.print;\n" ++
            "const Allocator = std.mem.Allocator;\n",
        formatted,
    );
}

test "formatBuffer separates public re-exports" {
    const source = try testing.allocator.dupeSentinel(
        u8,
        "const std = @import(\"std\");\npub const Config = @import(\"Config.zig\");\n",
        0,
    );
    defer testing.allocator.free(source);
    const file_config: FileConfig = .{};

    const formatted = try formatBuffer(
        testing.allocator,
        testing.io,
        source,
        &file_config,
        &.{},
        true,
    );
    defer testing.allocator.free(formatted);

    try testing.expectEqualStrings(
        "const std = @import(\"std\");\n\npub const Config = @import(\"Config.zig\");\n",
        formatted,
    );
}

test "formatBuffer keeps an alias with its parent" {
    const source = try testing.allocator.dupeSentinel(
        u8,
        "const stdx = @import(\"stdx\");\n" ++
            "const testingx = @import(\"testingx\");\n" ++
            "const net = stdx.net;\n",
        0,
    );
    defer testing.allocator.free(source);
    const file_config: FileConfig = .{};

    const formatted = try formatBuffer(
        testing.allocator,
        testing.io,
        source,
        &file_config,
        &.{},
        true,
    );
    defer testing.allocator.free(formatted);

    try testing.expectEqualStrings(
        "const stdx = @import(\"stdx\");\n" ++
            "const net = stdx.net;\n" ++
            "const testingx = @import(\"testingx\");\n",
        formatted,
    );
}

test "formatBuffer leaves an alias below code" {
    const source = try testing.allocator.dupeSentinel(
        u8,
        "const std = @import(\"std\");\nconst Io = std.Io;\n" ++
            "\npub fn main() void {}\n\nconst net = Io.net;\n",
        0,
    );
    defer testing.allocator.free(source);
    const file_config: FileConfig = .{};

    const formatted = try formatBuffer(
        testing.allocator,
        testing.io,
        source,
        &file_config,
        &.{},
        true,
    );
    defer testing.allocator.free(formatted);

    try testing.expectEqualStrings(
        "const std = @import(\"std\");\nconst Io = std.Io;\n" ++
            "\npub fn main() void {}\n\nconst net = Io.net;\n",
        formatted,
    );
}

test "formatBuffer respects an ignored Z039" {
    const source = try testing.allocator.dupeSentinel(
        u8,
        "const zzz = @import(\"zzz.zig\");\nconst std = @import(\"std\");\n",
        0,
    );
    defer testing.allocator.free(source);
    const file_config: FileConfig = .{};

    const formatted = try formatBuffer(
        testing.allocator,
        testing.io,
        source,
        &file_config,
        &.{.Z039},
        true,
    );
    defer testing.allocator.free(formatted);

    try testing.expectEqualStrings(
        "const zzz = @import(\"zzz.zig\");\nconst std = @import(\"std\");\n",
        formatted,
    );
}

test "fmt --check parses" {
    var buf: [256]u8 = undefined;
    var writer: Io.Writer = .fixed(&buf);
    var args: cli.Args = .fromSlice(&.{ "fmt", "--check" });
    const config = try parseArgs(testing.allocator, &args, &writer);

    try testing.expect(config.format);
    try testing.expect(config.check);
    try testing.expect(!config.stdin);
    try testing.expectEqual(0, config.paths.len);
}

test "formatFile sorts only the lint paths by default" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(testing.io, "src");
    try tmp.dir.createDirPath(testing.io, "other");
    try tmp.dir.writeFile(testing.io, .{
        .sub_path = "src/a.zig",
        .data = "const zzz = @import(\"zzz.zig\");\nconst std = @import(\"std\");\n",
    });
    try tmp.dir.writeFile(testing.io, .{
        .sub_path = "other/b.zig",
        .data = "const zzz = @import(\"zzz.zig\");\nconst std = @import(\"std\");\n",
    });
    const src_path = try tmp.dir.realPathFileAlloc(testing.io, "src", testing.allocator);
    defer testing.allocator.free(src_path);
    const a_path = try tmp.dir.realPathFileAlloc(testing.io, "src/a.zig", testing.allocator);
    defer testing.allocator.free(a_path);
    const b_path = try tmp.dir.realPathFileAlloc(testing.io, "other/b.zig", testing.allocator);
    defer testing.allocator.free(b_path);
    const scopes = [_][]const u8{src_path};
    const config: Config = .{ .file_config = .{ .paths = &scopes } };

    try testing.expectEqual(
        @as(usize, 0),
        try formatFile(testing.allocator, testing.io, a_path, &config),
    );
    try testing.expectEqual(
        @as(usize, 0),
        try formatFile(testing.allocator, testing.io, b_path, &config),
    );

    const a = try tmp.dir.readFileAlloc(testing.io, "src/a.zig", testing.allocator, .limited(4096));
    defer testing.allocator.free(a);
    try testing.expectEqualStrings(
        "const std = @import(\"std\");\n\nconst zzz = @import(\"zzz.zig\");\n",
        a,
    );

    const b = try tmp.dir.readFileAlloc(
        testing.io,
        "other/b.zig",
        testing.allocator,
        .limited(4096),
    );
    defer testing.allocator.free(b);
    try testing.expectEqualStrings(
        "const zzz = @import(\"zzz.zig\");\nconst std = @import(\"std\");\n",
        b,
    );
}

test "formatFile sorts a .zig path" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{
        .sub_path = "a.zig",
        .data = "const zzz = @import(\"zzz.zig\");\nconst std = @import(\"std\");\n",
    });
    const path = try tmp.dir.realPathFileAlloc(testing.io, "a.zig", testing.allocator);
    defer testing.allocator.free(path);
    const config: Config = .{};

    try testing.expectEqual(
        @as(usize, 0),
        try formatFile(testing.allocator, testing.io, path, &config),
    );

    const result = try tmp.dir.readFileAlloc(
        testing.io,
        "a.zig",
        testing.allocator,
        .limited(4096),
    );
    defer testing.allocator.free(result);
    try testing.expectEqualStrings(
        "const std = @import(\"std\");\n\nconst zzz = @import(\"zzz.zig\");\n",
        result,
    );
}

test "formatFile --check does not write" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{
        .sub_path = "a.zig",
        .data = "const zzz = @import(\"zzz.zig\");\nconst std = @import(\"std\");\n",
    });
    const path = try tmp.dir.realPathFileAlloc(testing.io, "a.zig", testing.allocator);
    defer testing.allocator.free(path);
    const config: Config = .{ .check = true };

    try testing.expectEqual(
        @as(usize, 1),
        try formatFile(testing.allocator, testing.io, path, &config),
    );

    const result = try tmp.dir.readFileAlloc(
        testing.io,
        "a.zig",
        testing.allocator,
        .limited(4096),
    );
    defer testing.allocator.free(result);
    try testing.expectEqualStrings(
        "const zzz = @import(\"zzz.zig\");\nconst std = @import(\"std\");\n",
        result,
    );
}

test "formatFile formats a .zon path" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{
        .sub_path = "build.zig.zon",
        .data = ".{  .name = .fmttest,   .paths = .{\"\"} }\n",
    });
    const path = try tmp.dir.realPathFileAlloc(testing.io, "build.zig.zon", testing.allocator);
    defer testing.allocator.free(path);
    const config: Config = .{};

    try testing.expectEqual(
        @as(usize, 0),
        try formatFile(testing.allocator, testing.io, path, &config),
    );

    const result = try tmp.dir.readFileAlloc(
        testing.io,
        "build.zig.zon",
        testing.allocator,
        .limited(4096),
    );
    defer testing.allocator.free(result);
    try testing.expectEqualStrings(".{ .name = .fmttest, .paths = .{\"\"} }\n", result);
}

fn printUsage(writer: *Io.Writer) !void {
    try writer.writeAll(
        \\Usage: ziglint [options] <paths...>
        \\       ziglint fmt [--check] [paths...]
        \\       ziglint fmt --stdin
        \\
        \\Lint Zig source files for style and correctness issues.
        \\
        \\Commands:
        \\  fmt                   Format imports and layout. Paths default like lint.
        \\  lsp                   Run the language server on stdin/stdout.
        \\
        \\Options:
        \\  --explain <rule>      Print documentation for a rule (e.g., Z024).
        \\  --list-rules          List all rules with their titles.
        \\  --only <rule>         Lint only this rule (e.g., Z001). Can be repeated.
        \\                        Runs the rule even if the config disables it.
        \\  --ignore <rule>       Ignore a rule (e.g., Z001). Can be repeated.
        \\  --fix                 Apply the fixes rules offer, then report what is left.
        \\                        Only rewrites a file whose result still parses.
        \\  --stdin               With `fmt`, read the buffer from stdin and write stdout.
        \\  --check               With `fmt`, list files that would change; do not write.
        \\  --zig-lib-path <path> Override the path to the Zig standard library.
        \\                        Auto-detected from 'zig env' if not specified.
        \\  --format <fmt>        Lint output format: text (default) or json, one
        \\                        object per finding on stdout.
        \\  --verbose             Show detailed timing and progress information.
        \\  -h, --help            Show this help message.
        \\  -v, --version         Show version.
        \\
        \\Directories are scanned recursively for .zig and .zon files; `fmt` handles both.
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
    _ = lsp_server;
    _ = @import("rules.zig");
    _ = @import("doc_comments.zig");
    _ = @import("TypeResolver.zig");
    _ = zig_env;
    _ = @import("doc_tests.zig");
    _ = explain;
    _ = rule_docs;
}

test "inaccessible source path counts as a failure" {
    var buffer: [256]u8 = undefined;
    var writer: Io.Writer = .fixed(&buffer);
    const issues = try lintPath(
        testing.allocator,
        testing.io,
        "/dev/null/missing.zig",
        null,
        &.{},
        false,
        null,
        &writer,
    );
    try testing.expectEqual(@as(usize, 1), issues);
}

test "unreadable file counts as a failure" {
    var buffer: [256]u8 = undefined;
    var writer: Io.Writer = .fixed(&buffer);
    // `/dev/null` is a character device, so nothing can exist below it: the
    // read fails after a path lookup that would otherwise look fine.
    const issues = try lintFileSimple(
        testing.allocator,
        testing.io,
        "/dev/null/missing.zig",
        &.{},
        false,
        null,
        &writer,
    );
    try testing.expectEqual(@as(usize, 1), issues);
}

test "directory that cannot be opened counts as a failure" {
    var buffer: [256]u8 = undefined;
    var writer: Io.Writer = .fixed(&buffer);
    const issues = try lintDirectory(
        testing.allocator,
        testing.io,
        "/dev/null/missing",
        null,
        &.{},
        false,
        null,
        &writer,
    );
    try testing.expectEqual(@as(usize, 1), issues);
}

test "shouldSkip ignores zig-pkg and build output" {
    try testing.expect(shouldSkip("zig-cache/tmp/a.zig", null));
    try testing.expect(shouldSkip("zig-out/bin/a.zig", null));
    try testing.expect(shouldSkip("zig-pkg/translate_c-0.1.0/src/root.zig", null));
    try testing.expect(shouldSkip("packages/zig-pkg/aro/src/root.zig", null));
    try testing.expect(!shouldSkip("src/main.zig", null));
    try testing.expect(!shouldSkip("src/zig-pkg.zig", null));
}

test "lintDirectory skips zig-pkg without a config" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(testing.io, "zig-pkg/dep/src");
    try tmp.dir.writeFile(testing.io, .{
        .sub_path = "zig-pkg/dep/src/bad.zig",
        .data = "pub fn BadName() void {}\n",
    });
    const path = try testing.allocator.print(
        ".zig-cache/tmp/{s}",
        .{tmp.sub_path},
    );
    defer testing.allocator.free(path);

    var buffer: [256]u8 = undefined;
    var writer: Io.Writer = .fixed(&buffer);
    const config: Config = .{};
    try testing.expectEqual(
        @as(usize, 0),
        try lintDirectory(
            testing.allocator,
            testing.io,
            path,
            null,
            &config,
            false,
            null,
            &writer,
        ),
    );
    try testing.expectEqualStrings("", writer.buffered());
}

test "lintDirectory includes zon files" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{
        .sub_path = "build.zig.zon",
        .data = ".{ .optimize = ." ++ "ReleaseFast }\n", // ziglint-ignore: Z041
    });
    const path = try testing.allocator.print(
        ".zig-cache/tmp/{s}",
        .{tmp.sub_path},
    );
    defer testing.allocator.free(path);

    var buffer: [1024]u8 = undefined;
    var writer: Io.Writer = .fixed(&buffer);
    const config: Config = .{};
    try testing.expectEqual(
        @as(usize, 1),
        try lintDirectory(
            testing.allocator,
            testing.io,
            path,
            null,
            &config,
            false,
            null,
            &writer,
        ),
    );
    try testing.expect(mem.find(u8, writer.buffered(), "Z041") != null);
}

test "parseLibDirFromZigEnv" {
    const output =
        \\.{
        \\    .zig_exe = "/usr/bin/zig",
        \\    .lib_dir = "/usr/lib/zig",
        \\    .std_dir = "/usr/lib/zig/std",
        \\}
    ;
    const result = zig_env.parseLibDir(testing.allocator, output);
    defer if (result) |r| testing.allocator.free(r);
    try testing.expectEqualStrings("/usr/lib/zig", result.?);
}

test "parseLibDirFromZigEnv: missing field" {
    const output = ".{ .zig_exe = \"/usr/bin/zig\" }";
    try testing.expectEqual(null, zig_env.parseLibDir(testing.allocator, output));
}

test "--explain parses a rule code" {
    var buf: [256]u8 = undefined;
    var writer: Io.Writer = .fixed(&buf);
    var args: cli.Args = .fromSlice(&.{ "--explain", "Z024" });
    const config = try parseArgs(testing.allocator, &args, &writer);

    try testing.expectEqual(rules.Rule.Z024, config.explain_rule.?);
    try testing.expect(!config.list_rules);
}

test "--explain without a code is an argument error" {
    var buf: [256]u8 = undefined;
    var writer: Io.Writer = .fixed(&buf);

    try testing.expectError(
        error.InvalidArgs,
        blk: {
            var args: cli.Args = .fromSlice(&.{"--explain"});
            break :blk parseArgs(testing.allocator, &args, &writer);
        },
    );
}

test "--explain rejects an unknown rule code" {
    var buf: [256]u8 = undefined;
    var writer: Io.Writer = .fixed(&buf);

    try testing.expectError(
        error.InvalidArgs,
        blk: {
            var args: cli.Args = .fromSlice(&.{ "--explain", "Z999" });
            break :blk parseArgs(testing.allocator, &args, &writer);
        },
    );
}

test "--list-rules sets the flag" {
    var buf: [256]u8 = undefined;
    var writer: Io.Writer = .fixed(&buf);
    var args: cli.Args = .fromSlice(&.{"--list-rules"});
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

test "--format=json parses an inline value" {
    var arena_state: heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    var buf: [256]u8 = undefined;
    var writer: Io.Writer = .fixed(&buf);
    var args: cli.Args = .fromSlice(&.{ "--format=json", "src" });
    const config = try parseArgs(arena_state.allocator(), &args, &writer);

    try testing.expectEqual(OutputFormat.json, config.output_format);
    try testing.expectEqual(1, config.paths.len);
    try testing.expectEqualStrings("src", config.paths[0]);
}

test "--format accepts text and rejects other values" {
    var buf: [256]u8 = undefined;
    var writer: Io.Writer = .fixed(&buf);
    var args: cli.Args = .fromSlice(&.{ "--format", "text" });
    const config = try parseArgs(testing.allocator, &args, &writer);
    try testing.expectEqual(OutputFormat.text, config.output_format);

    var bad_buf: [256]u8 = undefined;
    var bad_writer: Io.Writer = .fixed(&bad_buf);
    try testing.expectError(
        error.InvalidArgs,
        blk: {
            var bad_args: cli.Args = .fromSlice(&.{"--format=xml"});
            break :blk parseArgs(testing.allocator, &bad_args, &bad_writer);
        },
    );
    try testing.expect(mem.find(u8, bad_writer.buffered(), "unknown format") != null);
}

test "--format without a value is an argument error" {
    var buf: [256]u8 = undefined;
    var writer: Io.Writer = .fixed(&buf);
    try testing.expectError(
        error.InvalidArgs,
        blk: {
            var args: cli.Args = .fromSlice(&.{"--format"});
            break :blk parseArgs(testing.allocator, &args, &writer);
        },
    );
}

test "writeDiagnostics JSON writes one object per finding in line order" {
    var diagnostics = [_]Linter.Diagnostic{
        .{ .path = "src/a.zig", .line = 5, .column = 4, .rule = .Z001, .context = "BadName" },
        .{ .path = "src/a.zig", .line = 2, .column = 1, .rule = .Z039, .context = "" },
    };
    var out_buf: [1024]u8 = undefined;
    var out: Io.Writer = .fixed(&out_buf);
    var err_buf: [1024]u8 = undefined;
    var err: Io.Writer = .fixed(&err_buf);
    var config: Config = .{ .output_format = .json, .json_writer = &out };

    const count = try writeDiagnostics(diagnostics[0..], &config, false, null, &err);
    try testing.expectEqual(@as(usize, 2), count);
    try testing.expectEqualStrings(
        "{\"code\":\"Z039\",\"path\":\"src/a.zig\",\"line\":2,\"column\":1," ++
            "\"message\":\"import block is not sorted\"}\n" ++
            "{\"code\":\"Z001\",\"path\":\"src/a.zig\",\"line\":5,\"column\":4," ++
            "\"message\":\"function 'BadName' should be camelCase\"}\n",
        out.buffered(),
    );
    try testing.expectEqualStrings("", err.buffered());
}

test "writeDiagnostics JSON writes nothing when there are no findings" {
    var none: [0]Linter.Diagnostic = .{};
    var out_buf: [256]u8 = undefined;
    var out: Io.Writer = .fixed(&out_buf);
    var err_buf: [256]u8 = undefined;
    var err: Io.Writer = .fixed(&err_buf);
    var config: Config = .{ .output_format = .json, .json_writer = &out };

    const count = try writeDiagnostics(none[0..], &config, false, null, &err);
    try testing.expectEqual(@as(usize, 0), count);
    try testing.expectEqualStrings("", out.buffered());
}

test "writeDiagnostics JSON honors only, ignore, and config filters" {
    var diagnostics = [_]Linter.Diagnostic{
        .{ .path = "a.zig", .line = 1, .column = 1, .rule = .Z001, .context = "BadName" },
        .{ .path = "a.zig", .line = 2, .column = 1, .rule = .Z039, .context = "" },
    };
    var out_buf: [1024]u8 = undefined;
    var out: Io.Writer = .fixed(&out_buf);
    var err_buf: [256]u8 = undefined;
    var err: Io.Writer = .fixed(&err_buf);

    var only_config: Config = .{
        .output_format = .json,
        .json_writer = &out,
        .only_rules = &.{.Z039},
    };
    applyOnlyRules(&only_config);
    const only_count = try writeDiagnostics(diagnostics[0..], &only_config, false, null, &err);
    try testing.expectEqual(@as(usize, 1), only_count);
    try testing.expect(mem.find(u8, out.buffered(), "\"code\":\"Z039\"") != null);
    try testing.expect(mem.find(u8, out.buffered(), "\"code\":\"Z001\"") == null);

    var filtered_buf: [1024]u8 = undefined;
    var filtered_out: Io.Writer = .fixed(&filtered_buf);
    var filtered_config: Config = .{
        .output_format = .json,
        .json_writer = &filtered_out,
        .ignored_rules = &.{.Z039},
    };
    filtered_config.file_config.setRuleEnabled(.Z001, false);
    const filtered_count = try writeDiagnostics(
        diagnostics[0..],
        &filtered_config,
        false,
        null,
        &err,
    );
    try testing.expectEqual(@as(usize, 0), filtered_count);
    try testing.expectEqualStrings("", filtered_out.buffered());
}

test "writeJsonFinding escapes strings" {
    var out_buf: [512]u8 = undefined;
    var out: Io.Writer = .fixed(&out_buf);
    const diag: Linter.Diagnostic = .{
        .path = "a.zig",
        .line = 1,
        .column = 2,
        .rule = .Z039,
        .context = "",
    };
    try writeJsonFinding(&out, diag, "a\"b.zig", "say \"hi\"\n");

    var arena_state: heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const Parsed = struct {
        code: []const u8,
        path: []const u8,
        line: u32,
        column: u32,
        message: []const u8,
    };
    const parsed = try std.json.parseFromSliceLeaky(
        Parsed,
        arena_state.allocator(),
        out.buffered(),
        .{},
    );
    try testing.expectEqualStrings("a\"b.zig", parsed.path);
    try testing.expectEqualStrings("say \"hi\"\n", parsed.message);
}

test "lintPath JSON emits findings and returns their count" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{
        .sub_path = "main.zig",
        .data = "pub fn BadName() void {}\npub const long_variable_name = 1;\n",
    });
    const root = try tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
    defer testing.allocator.free(root);
    const path = try tmp.dir.realPathFileAlloc(testing.io, "main.zig", testing.allocator);
    defer testing.allocator.free(path);

    var out_buf: [2048]u8 = undefined;
    var out: Io.Writer = .fixed(&out_buf);
    var err_buf: [1024]u8 = undefined;
    var err: Io.Writer = .fixed(&err_buf);
    var config: Config = .{ .output_format = .json, .json_writer = &out };
    config.file_config.rules.Z024.max_length = 24;

    const issues = try lintPath(
        testing.allocator,
        testing.io,
        path,
        null,
        &config,
        false,
        root,
        &err,
    );
    try testing.expectEqual(@as(usize, 2), issues);
    try testing.expectEqual(@as(u8, 1), exitCode(issues));

    var lines = mem.splitScalar(u8, out.buffered(), '\n');
    const first = lines.next().?;
    const second = lines.next().?;
    try testing.expectStringStartsWith(
        first,
        "{\"code\":\"Z001\",\"path\":\"main.zig\",\"line\":1,",
    );
    try testing.expectStringStartsWith(
        second,
        "{\"code\":\"Z024\",\"path\":\"main.zig\",\"line\":2,",
    );
    try testing.expectEqualStrings("", lines.next().?);
}

test "lintPath JSON is empty and returns zero for a clean file" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{
        .sub_path = "clean.zig",
        .data = "pub fn clean() void {}\n",
    });
    const root = try tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
    defer testing.allocator.free(root);
    const path = try tmp.dir.realPathFileAlloc(testing.io, "clean.zig", testing.allocator);
    defer testing.allocator.free(path);

    var out_buf: [256]u8 = undefined;
    var out: Io.Writer = .fixed(&out_buf);
    var err_buf: [256]u8 = undefined;
    var err: Io.Writer = .fixed(&err_buf);
    var config: Config = .{ .output_format = .json, .json_writer = &out };

    const issues = try lintPath(
        testing.allocator,
        testing.io,
        path,
        null,
        &config,
        false,
        root,
        &err,
    );
    try testing.expectEqual(@as(usize, 0), issues);
    try testing.expectEqual(@as(u8, 0), exitCode(issues));
    try testing.expectEqualStrings("", out.buffered());
}

test "exitCode maps findings to status 1" {
    try testing.expectEqual(@as(u8, 0), exitCode(0));
    try testing.expectEqual(@as(u8, 1), exitCode(1));
    try testing.expectEqual(@as(u8, 1), exitCode(7));
}

fn runCliWithConfig(config_source: []const u8, stderr: *Io.Writer) !u8 {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{
        .sub_path = ".ziglint.zon",
        .data = config_source,
    });
    const root = try tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
    defer testing.allocator.free(root);

    var args: cli.Args = .fromSlice(&.{root});
    var environ_map: process.Environ.Map = .init(testing.allocator);
    defer environ_map.deinit();
    var arena_state: heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    return run(
        arena_state.allocator(),
        testing.allocator,
        testing.io,
        &args,
        &environ_map,
        false,
        stderr,
    );
}

test "CLI rejects an invalid config with exit 1 and a diagnostic" {
    var stderr_buf: [2048]u8 = undefined;
    var stderr: Io.Writer = .fixed(&stderr_buf);

    const status = try runCliWithConfig(".{ .rules = ", &stderr);

    try testing.expectEqual(@as(u8, 1), status);
    try testing.expect(mem.find(u8, stderr.buffered(), ".ziglint.zon") != null);
    try testing.expect(mem.find(u8, stderr.buffered(), "error:") != null);
}

test "CLI rejects an unknown config key with exit 1 and a diagnostic" {
    var stderr_buf: [2048]u8 = undefined;
    var stderr: Io.Writer = .fixed(&stderr_buf);

    const status = try runCliWithConfig(".{ .exclude = .{ \"src\" } }\n", &stderr);

    try testing.expectEqual(@as(u8, 1), status);
    try testing.expect(mem.find(u8, stderr.buffered(), ".ziglint.zon") != null);
    try testing.expect(mem.find(u8, stderr.buffered(), "unexpected field 'exclude'") != null);
}
