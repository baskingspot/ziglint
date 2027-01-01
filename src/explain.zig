//! `--explain` and `--list-rules` output.
//!
//! The body comes from the same markdown the doc tests run, so the explanation
//! a user reads is the one CI validated. The header adds what a doc file cannot
//! know: the rule's state and configuration for the project being linted.

const std = @import("std");
const print = std.debug.print;
const Io = std.Io;
const mem = std.mem;
const testing = std.testing;

const FileConfig = @import("Config.zig");
const rule_docs = @import("rule_docs.zig");
const rules = @import("rules.zig");

const yellow = "\x1b[33m";
const dim = "\x1b[2m";
const reset = "\x1b[0m";

/// One line per rule: code, title, and whether the default disables it.
pub fn printIndex(writer: *Io.Writer, use_color: bool) !void {
    const y = if (use_color) yellow else "";
    const d = if (use_color) dim else "";
    const r = if (use_color) reset else "";

    const info = @typeInfo(rules.Rule).@"enum";
    inline for (info.field_names, info.field_values) |name, value| {
        const rule: rules.Rule = @fromBackingInt(value);
        const meta = rule_docs.parseFrontmatter(rule_docs.get(name));
        try writer.print("{s}{s}{s}  {s}", .{ y, name, r, meta.title });
        if (!rule.defaultEnabled()) {
            try writer.print("{s} (disabled by default){s}", .{ d, r });
        }
        try writer.writeByte('\n');
    }
}

/// Full documentation for one rule, with the effective configuration first.
pub fn printRule(
    writer: *Io.Writer,
    rule: rules.Rule,
    config: *const FileConfig,
    use_color: bool,
) !void {
    const y = if (use_color) yellow else "";
    const d = if (use_color) dim else "";
    const r = if (use_color) reset else "";

    const raw = rule.documentation();
    const meta = rule_docs.parseFrontmatter(raw);

    try writer.print("{s}{s}{s}: {s}\n", .{ y, rule.code(), r, meta.title });
    try writeStatus(writer, rule, config, d, r);
    try writeConfigOverrides(writer, rule, config, d, r);
    try writer.writeByte('\n');
    try rule_docs.writeBody(writer, raw);
}

fn writeStatus(
    writer: *Io.Writer,
    rule: rules.Rule,
    config: *const FileConfig,
    d: []const u8,
    r: []const u8,
) !void {
    const enabled = config.isRuleEnabled(rule);
    const default_enabled = rule.defaultEnabled();

    if (enabled != default_enabled) {
        try writer.print("{s}enabled: {} (default: {}){s}\n", .{ d, enabled, default_enabled, r });
    } else if (!default_enabled) {
        try writer.print("{s}disabled by default{s}\n", .{ d, r });
    }
}

/// Prints settings the project changed from the defaults. A rule with no
/// overrides prints nothing, so the header stays out of the way.
fn writeConfigOverrides(
    writer: *Io.Writer,
    rule: rules.Rule,
    config: *const FileConfig,
    d: []const u8,
    r: []const u8,
) !void {
    const rules_info = @typeInfo(rules.Rule).@"enum";
    inline for (rules_info.field_names, rules_info.field_values) |name, value| {
        if (value == @backingInt(rule)) {
            const rule_config = @field(config.rules, name);
            const defaults = @typeInfo(@TypeOf(rule_config)).@"struct";
            inline for (defaults.field_names, defaults.field_types) |cfg_name, cfg_type| {
                if (cfg_type == bool) continue; // handled by writeStatus
                const effective = @field(rule_config, cfg_name);
                const default = @field(@TypeOf(rule_config){}, cfg_name);
                const changed = if (cfg_type == []const []const u8)
                    !stringSliceEql(effective, default)
                else
                    effective != default;
                if (changed) {
                    try writer.print("{s}{s}: ", .{ d, cfg_name });
                    try writeConfigValue(writer, cfg_type, effective);
                    try writer.writeAll(" (default: ");
                    try writeConfigValue(writer, cfg_type, default);
                    try writer.print("){s}\n", .{r});
                }
            }
        }
    }
}

fn writeConfigValue(writer: *Io.Writer, comptime T: type, value: T) !void {
    if (T == []const []const u8) {
        try writer.writeByte('{');
        for (value, 0..) |item, i| {
            if (i > 0) try writer.writeAll(", ");
            try writer.print("\"{s}\"", .{item});
        }
        try writer.writeByte('}');
    } else {
        try writer.print("{}", .{value});
    }
}

fn stringSliceEql(left: []const []const u8, right: []const []const u8) bool {
    if (left.len != right.len) return false;
    for (left, right) |a, b| {
        if (!mem.eql(u8, a, b)) return false;
    }
    return true;
}

test "printRule shows the title and the project override" {
    var config: FileConfig = .{};
    config.rules.Z024.max_length = 255;

    var buf: [4096]u8 = undefined;
    var writer: Io.Writer = .fixed(&buf);
    try printRule(&writer, .Z024, &config, false);

    const output = writer.buffered();
    try testing.expectStringStartsWith(output, "Z024: Line exceeds maximum length\n");
    try testing.expect(mem.find(u8, output, "max_length: 255 (default: 120)") != null);
    try testing.expect(mem.find(u8, output, "## Examples") != null);
}

test "printRule shows Z044 module overrides" {
    var config: FileConfig = .{};
    config.rules.Z044.modules = &.{"stdx"};

    var buf: [4096]u8 = undefined;
    var writer: Io.Writer = .fixed(&buf);
    try printRule(&writer, .Z044, &config, false);

    try testing.expect(mem.find(
        u8,
        writer.buffered(),
        "modules: {\"stdx\"} (default: {\"std\"})",
    ) != null);
}

test "printRule omits overrides at their default" {
    const config: FileConfig = .{};

    var buf: [4096]u8 = undefined;
    var writer: Io.Writer = .fixed(&buf);
    try printRule(&writer, .Z024, &config, false);

    try testing.expect(mem.find(u8, writer.buffered(), "max_length: ") == null);
}

test "printRule reports a disabled-by-default rule" {
    const config: FileConfig = .{};

    var buf: [4096]u8 = undefined;
    var writer: Io.Writer = .fixed(&buf);
    try printRule(&writer, .Z033, &config, false);

    try testing.expect(mem.find(u8, writer.buffered(), "disabled by default") != null);
}

test "printIndex lists every rule" {
    var buf: [8192]u8 = undefined;
    var writer: Io.Writer = .fixed(&buf);
    try printIndex(&writer, false);

    const output = writer.buffered();
    try testing.expect(mem.find(
        u8,
        output,
        "Z001  Function names should be camelCase",
    ) != null);
    try testing.expect(mem.find(u8, output, "Z033") != null);
    try testing.expect(mem.find(u8, output, "(disabled by default)") != null);
}
