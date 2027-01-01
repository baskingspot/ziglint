//! Lint rule definitions with unique identifiers.

const std = @import("std");
const assert = std.debug.assert;
const print = std.debug.print;
const Io = std.Io;
const mem = std.mem;
const Allocator = mem.Allocator;
const testing = std.testing;

const rule_docs = @import("rule_docs.zig");

pub const Rule = enum(u16) {
    Z001 = 1,
    Z002 = 2,
    Z003 = 3,
    Z004 = 4,
    Z005 = 5,
    Z006 = 6,
    Z007 = 7,
    Z009 = 9,
    Z010 = 10,
    Z011 = 11,
    Z012 = 12,
    Z013 = 13,
    Z014 = 14,
    Z015 = 15,
    Z016 = 16,
    Z017 = 17,
    Z018 = 18,
    Z019 = 19,
    Z020 = 20,
    Z021 = 21,
    Z022 = 22,
    Z023 = 23,
    Z024 = 24,
    Z025 = 25,
    Z026 = 26,
    Z027 = 27,
    Z028 = 28,
    Z029 = 29,
    Z030 = 30,
    Z031 = 31,
    Z032 = 32,
    Z033 = 33,
    Z034 = 34,
    Z035 = 35,
    Z036 = 36,
    Z037 = 37,
    Z038 = 38,
    Z039 = 39,
    Z040 = 40,
    Z041 = 41,
    Z042 = 42,
    Z043 = 43,
    Z044 = 44,
    Z045 = 45,

    /// Returns the config struct type for this rule.
    /// All config types have `enabled: bool` (default varies per rule).
    /// Some rules have additional fields (e.g., Z024 has max_length).
    fn ConfigType(comptime self: Rule) type {
        const DefaultConfig = RuleConfig(struct {}, true);
        const DisabledConfig = RuleConfig(struct {}, false);
        return switch (self) {
            .Z024 => RuleConfig(struct { max_length: u32 = 120 }, true),
            .Z033 => DisabledConfig, // Redundant type name words - disabled by default
            .Z042 => DisabledConfig, // Named allocator contract - disabled by default
            .Z044 => RuleConfig(struct {
                modules: []const []const u8 = &.{"std"},
            }, true),
            else => DefaultConfig,
        };
    }

    pub const Config = blk: {
        const info = @typeInfo(Rule).@"enum";
        var config_names: [info.field_names.len][:0]const u8 = undefined;
        var config_types: [info.field_names.len]type = undefined;
        var config_attrs: [info.field_names.len]std.lang.Type.Struct.FieldAttributes = undefined;

        for (info.field_names, info.field_values, 0..) |name, value, i| {
            const rule: Rule = @fromBackingInt(value);
            const ConfigT = rule.ConfigType();
            const default_value: ConfigT = .{};
            config_names[i] = name;
            config_types[i] = ConfigT;
            config_attrs[i] = .{
                .default_value_ptr = @ptrCast(&default_value),
            };
        }
        break :blk @Struct(.auto, null, &config_names, &config_types, &config_attrs);
    };

    pub fn code(self: Rule) []const u8 {
        return @tagName(self);
    }

    /// Long-form documentation embedded from src/docs/rules/<CODE>.md.
    pub fn documentation(self: Rule) []const u8 {
        return switch (self) {
            inline else => |rule| rule_docs.get(@tagName(rule)),
        };
    }

    /// Whether the rule is enabled when the config file says nothing.
    pub fn defaultEnabled(self: Rule) bool {
        const info = @typeInfo(Rule).@"enum";
        inline for (info.field_names, info.field_values) |name, value| {
            if (value == @backingInt(self)) {
                return @field(Rule.Config{}, name).enabled;
            }
        }
        return true;
    }

    // ANSI escape codes
    const blue = "\x1b[34m";
    const yellow = "\x1b[33m";
    const magenta = "\x1b[35m";
    const purple = "\x1b[35m";
    const dim = "\x1b[2m";
    const reset = "\x1b[0m";

    pub fn writeMessage(
        self: Rule,
        writer: *Io.Writer,
        context: []const u8,
        use_color: bool,
    ) !void {
        const b = if (use_color) blue else "";
        const y = if (use_color) yellow else "";
        const m = if (use_color) magenta else "";
        const p = if (use_color) purple else "";
        const d = if (use_color) dim else "";
        const r = if (use_color) reset else "";

        switch (self) {
            .Z001 => try writer.print(
                "function {s}'{s}'{s} should be camelCase",
                .{ y, context, r },
            ),
            .Z002 => try writer.print(
                "initialized variable {s}'{s}'{s} uses a named discard; " ++
                    "rename it if used or write {s}`_ = expression;`{s} to discard the value",
                .{ y, context, r, d, r },
            ),
            .Z003 => {
                try writer.writeAll("parse error");
                if (context.len > 0) try writer.print(": {s}", .{context});
            },
            .Z004 => {
                const sep = mem.findScalar(u8, context, 0) orelse context.len;
                const name = context[0..sep];
                const type_name = if (sep < context.len)
                    context[sep + 1 ..]
                else
                    "the explicit type";
                try writer.print(
                    "prefer type annotation {s}'{s}'{s} with an anonymous initializer " ++
                        "for {s}'{s}'{s}; preserve the declaration kind, modifiers, and fields",
                    .{ m, type_name, r, y, name, r },
                );
            },
            .Z005 => try writer.print(
                "type function {s}'{s}'{s} should be PascalCase",
                .{ y, context, r },
            ),
            .Z006 => try writer.print(
                "variable {s}'{s}'{s} should be snake_case",
                .{ y, context, r },
            ),
            .Z007 => try writer.print("duplicate import {s}'{s}'{s}", .{ y, context, r }),
            .Z009 => try writer.print(
                "file {s}'{s}'{s} has top-level fields and should be PascalCase",
                .{ y, context, r },
            ),
            // syntax highlight: .{...} over Type{...}
            // context is "preferred\x00original" format
            .Z010 => {
                const sep = mem.findScalar(u8, context, 0) orelse context.len;
                const preferred = context[0..sep];
                const original = if (sep < context.len) context[sep + 1 ..] else context;
                try writer.print("prefer {s}`{s}", .{ d, r });
                try writeHighlightedStructInit(writer, preferred, m, d, r);
                try writer.print("{s}`{s} over {s}`{s}", .{ d, r, d, r });
                try writeHighlightedStructInit(writer, original, m, d, r);
                try writer.print("{s}`{s}", .{ d, r });
            },
            .Z011 => try writer.print("{s}", .{context}),
            .Z012 => try writer.print(
                "public function exposes private type {s}'{s}'{s}",
                .{ y, context, r },
            ),
            .Z013 => try writer.print("unused import {s}'{s}'{s}", .{ y, context, r }),
            .Z014 => try writer.print(
                "error set {s}'{s}'{s} should be PascalCase",
                .{ y, context, r },
            ),
            .Z015 => try writer.print(
                "public function exposes private error set {s}'{s}'{s}",
                .{ y, context, r },
            ),
            .Z016 => {
                // assert=blue, and/or=purple, a/b=yellow, punctuation=dim
                // `assert(a and b)` -> `assert(a); assert(b);`
                try writer.print(
                    "split compound assert: " ++
                        "{s}`{s}{s}assert{s}{s}({s}{s}a{s} {s}{s}{s} {s}b{s}{s})`{s}",
                    .{ d, r, b, r, d, r, y, r, p, context, r, y, r, d, r },
                );
                try writer.print(
                    " -> {s}`{s}{s}assert{s}{s}({s}{s}a{s}{s}); " ++
                        "{s}{s}assert{s}{s}({s}{s}b{s}{s});`{s}",
                    .{ d, r, b, r, d, r, y, r, d, r, b, r, d, r, y, r, d, r },
                );
            },
            // return/try/const=purple, expr/value=yellow, punctuation=dim
            .Z017 => {
                try writer.print(
                    "avoid {s}try{s} in {s}return{s}; hoist it to preserve payload coercion: " ++
                        "{s}`{s}{s}const{s} {s}value{s} = {s}try{s} {s}{s}{s}; " ++
                        "{s}return{s} {s}value{s};{s}`{s}",
                    .{ p, r, p, r, d, r, p, r, y, r, p, r, y, context, d, p, r, y, r, d, r },
                );
            },
            // redundant @as when type is already known from context
            // context is type name
            .Z018 => {
                const sep = mem.findScalar(u8, context, 0) orelse context.len;
                const type_name = context[0..sep];
                if (sep < context.len) {
                    const kind = context[sep + 1 ..];
                    if (mem.eql(u8, kind, "intcast_as")) {
                        try writer.print(
                            "redundant {s}@as{s} and {s}@intCast{s}: " ++
                                "type {s}{s}{s} already known from context",
                            .{ b, r, b, r, m, type_name, r },
                        );
                    } else if (mem.eql(u8, kind, "intcast")) {
                        try writer.print(
                            "redundant {s}@intCast{s}: type {s}{s}{s} already known from context",
                            .{ b, r, m, type_name, r },
                        );
                    }
                    return;
                }
                try writer.print(
                    "redundant {s}@as{s}{s}({s}{s}{s}{s}, ...){s}: " ++
                        "type {s}{s}{s} already known from context",
                    .{ b, r, d, r, m, type_name, d, r, m, type_name, r },
                );
            },
            // @This() in named struct - use the type name
            .Z019 => {
                try writer.print(
                    "{s}@This(){s} used in named struct; use {s}'{s}'{s} instead",
                    .{ b, r, y, context, r },
                );
            },
            .Z020 => {
                if (context.len > 0) {
                    try writer.print(
                        "inline {s}@This(){s} in named struct; use {s}'{s}'{s} instead",
                        .{ b, r, y, context, r },
                    );
                } else {
                    try writer.print(
                        "inline {s}@This(){s}; assign it to {s}`const Self = @This();`{s}",
                        .{ b, r, d, r },
                    );
                }
            },
            // file-struct @This() alias should match filename
            // context is "alias\x00expected" format
            .Z021 => {
                const sep = mem.findScalar(u8, context, 0) orelse context.len;
                const alias = context[0..sep];
                const expected = if (sep < context.len) context[sep + 1 ..] else context;
                try writer.print(
                    "{s}@This(){s} alias {s}'{s}'{s} should match filename " ++
                        "{s}'{s}'{s} or be {s}'Self'{s}",
                    .{ b, r, y, alias, r, y, expected, r, y, r },
                );
            },
            // @This() alias in anonymous/local struct should be Self
            .Z022 => {
                try writer.print(
                    "{s}@This(){s} alias {s}'{s}'{s} should be {s}'Self'{s}",
                    .{ b, r, y, context, r, y, r },
                );
            },
            // argument order: type params, Allocator, Io, then other args
            // context is "current_kind\x00expected_before" format
            .Z023 => {
                const sep = mem.findScalar(u8, context, 0) orelse context.len;
                const current = context[0..sep];
                const before = if (sep < context.len) context[sep + 1 ..] else "";
                try writer.print(
                    "{s}'{s}'{s} parameter should come before {s}'{s}'{s}",
                    .{ y, current, r, y, before, r },
                );
            },
            // line length exceeds limit
            // context is "actual_len\x00max_len" format
            .Z024 => {
                const sep = mem.findScalar(u8, context, 0) orelse context.len;
                const actual = context[0..sep];
                const max = if (sep < context.len) context[sep + 1 ..] else "120";
                try writer.print(
                    "line exceeds {s}{s}{s} bytes ({s}{s}{s} bytes)",
                    .{ y, max, r, y, actual, r },
                );
            },
            // redundant catch: `catch |err| return err` -> use `try`
            // context is "payload\x00switch" for switch bodies, otherwise the payload.
            // catch=purple, try=purple, expr=yellow, punctuation=dim
            .Z025 => {
                const sep = mem.findScalar(u8, context, 0) orelse context.len;
                const payload = context[0..sep];
                if (sep < context.len) {
                    try writer.print(
                        "redundant {s}catch{s}: the {s}switch{s} returns each matched " ++
                            "error unchanged -> use {s}try{s}",
                        .{ p, r, p, r, p, r },
                    );
                } else {
                    try writer.print(
                        "redundant {s}catch{s}: " ++
                            "{s}`{s}{s}catch{s} {s}|{s}{s}{s}{s}| " ++
                            "{s}{s}return{s} {s}{s}{s}`{s} -> use {s}try{s}",
                        .{ p, r, d, r, p, r, d, r, y, payload, d, r, p, r, y, payload, d, r, p, r },
                    );
                }
            },
            // suppressed error: empty catch block swallows errors
            // catch=purple, punctuation=dim
            .Z026 => {
                try writer.print(
                    "empty {s}catch{s} block suppresses errors: " ++
                        "{s}`{s}{s}catch{s} {s}{{}}{s}{s}`{s}",
                    .{ p, r, d, r, p, r, d, r, d, r },
                );
            },
            // instance.decl -> Type.decl
            // context is "field_name\x00type_name"
            .Z027 => {
                const sep = mem.findScalar(u8, context, 0) orelse context.len;
                const field = context[0..sep];
                const type_name = if (sep < context.len) context[sep + 1 ..] else "";
                try writer.print(
                    "access {s}'{s}'{s} through type {s}'{s}'{s} instead of instance",
                    .{ y, field, r, m, type_name, r },
                );
            },
            .Z028 => {
                try writer.print(
                    "inline {s}@import{s}; assign to a top-level {s}const{s}",
                    .{ b, r, p, r },
                );
            },
            .Z029 => {
                try writer.print(
                    "redundant {s}@as{s}{s}({s}{s}{s}{s}, ...){s}: " ++
                        "type {s}{s}{s} already known from context",
                    .{ b, r, d, r, m, context, d, r, m, context, r },
                );
            },
            .Z030 => {
                const sep = mem.findScalar(u8, context, 0) orelse context.len;
                const param_name = context[0..sep];
                const reason = if (sep < context.len) context[sep + 1 ..] else "";
                try writer.print(
                    "{s}deinit{s} should set {s}{s}.* = undefined{s}",
                    .{ y, r, b, param_name, r },
                );
                if (reason.len > 0) {
                    try writer.print(" ({s})", .{reason});
                }
            },
            .Z031 => {
                try writer.print(
                    "identifier {s}'{s}'{s} has underscore prefix; avoid {s}_like_this{s} naming",
                    .{ y, context, r, y, r },
                );
            },
            .Z032 => {
                // context is "name\x00suggestion"
                const sep = mem.findScalar(u8, context, 0) orelse context.len;
                const name = context[0..sep];
                const suggestion = if (sep < context.len) context[sep + 1 ..] else "";
                if (suggestion.len > 0) {
                    try writer.print(
                        "acronym in {s}'{s}'{s} should use standard casing: {s}'{s}'{s}",
                        .{ y, name, r, y, suggestion, r },
                    );
                } else {
                    try writer.print(
                        "acronym in {s}'{s}'{s} should use standard casing",
                        .{ y, name, r },
                    );
                }
            },
            .Z033 => {
                // context is "name\x00word"
                const sep = mem.findScalar(u8, context, 0) orelse context.len;
                const name = context[0..sep];
                const word = if (sep < context.len) context[sep + 1 ..] else "";
                try writer.print(
                    "type name {s}'{s}'{s} contains redundant word {s}'{s}'{s}",
                    .{ y, name, r, y, word, r },
                );
            },
            // A literal with no placeholders needs no fmt/args pair.
            .Z034 => {
                try writer.print(
                    "{s}print{s}{s}() has no format placeholders and empty args; " ++
                        "use {s}writeAll{s}{s}() instead",
                    .{ b, r, d, b, r, d },
                );
            },
            // context is "alias\x00qualified_path" format
            .Z035 => {
                const sep = mem.findScalar(u8, context, 0) orelse context.len;
                const alias = context[0..sep];
                const path = if (sep < context.len) context[sep + 1 ..] else "";
                try writer.print(
                    "use alias {s}'{s}'{s} instead of {s}'{s}'{s}",
                    .{ y, alias, r, y, path, r },
                );
            },
            .Z036 => try writeTestingExpectMessage(writer, context, b, y, m, d, r),
            .Z037 => try writer.print(
                "unused container declaration {s}'{s}'{s}",
                .{ y, context, r },
            ),
            // context is "name\x00type" for declarations, or just "type"
            // when the call is an assignment, return, or struct field value.
            .Z038 => {
                if (mem.findScalar(u8, context, 0)) |sep| {
                    const name = context[0..sep];
                    const type_name = context[sep + 1 ..];
                    try writer.print(
                        "prefer type annotation {s}'{s}'{s} with an anonymous method call " ++
                            "for {s}'{s}'{s}",
                        .{ m, type_name, r, y, name, r },
                    );
                } else {
                    try writer.print(
                        "prefer an anonymous method call for type {s}'{s}'{s}",
                        .{ m, context, r },
                    );
                }
            },
            .Z039 => try writer.writeAll("import block is not sorted"),
            .Z040 => try writer.print(
                "file {s}'{s}'{s} has no top-level fields and should be lowercase",
                .{ y, context, r },
            ),
            .Z041 => {
                const replacement = legacyOptimizeModeReplacement(context) orelse unreachable;
                try writer.print(
                    "optimize mode {s}'{s}'{s} is deprecated; use {s}'{s}'{s}",
                    .{ y, context, r, y, replacement, r },
                );
            },
            // context is "parameter\x00name" or "field\x00name"
            .Z042 => {
                const sep = mem.findScalar(u8, context, 0) orelse context.len;
                const kind = context[0..sep];
                const name = if (sep < context.len) context[sep + 1 ..] else "";
                try writer.print(
                    "allocator {s} {s}'{s}'{s} should be named {s}'gpa'{s} or {s}'arena'{s}",
                    .{ kind, y, name, r, y, r, y, r },
                );
            },
            .Z043 => try writer.print(
                "all branches return; prefer {s}`{s}{s}return{s} {s}{s}{s}{s} ...`{s} " ++
                    "over returning in every branch",
                .{ d, r, p, r, y, context, r, d, r },
            ),
            // context is "path\x00alias\x00uses" format.
            .Z044 => {
                const sep1 = mem.findScalar(u8, context, 0) orelse context.len;
                const path = context[0..sep1];
                const rest = if (sep1 < context.len) context[sep1 + 1 ..] else "";
                const sep2 = mem.findScalar(u8, rest, 0) orelse rest.len;
                const alias = rest[0..sep2];
                const uses_text = if (sep2 < rest.len) rest[sep2 + 1 ..] else "0";
                const uses = std.fmt.parseInt(u32, uses_text, 10) catch 0;
                const tokens = uses * 2 -| 7;
                const nodes = uses -| 3;
                try writer.print(
                    "prefer alias {s}'{s}'{s} for {s}'{s}'{s}: " ++
                        "{d} uses save {d} tokens and {d} nodes",
                    .{ y, alias, r, m, path, r, uses, tokens, nodes },
                );
            },
            .Z045 => try writer.print(
                "redundant {s}comptime{s}: expression is already evaluated at comptime",
                .{ p, r },
            ),
        }
    }
};

// The match table and its tests necessarily use the old spellings.
// ziglint-ignore-start: Z041
pub fn legacyOptimizeModeReplacement(name: []const u8) ?[]const u8 {
    const replacements: std.StaticStringMap([]const u8) = .initComptime(.{
        .{ "Debug", "debug" },
        .{ "ReleaseSafe", "safe" },
        .{ "ReleaseFast", "fast" },
        .{ "ReleaseSmall", "small" },
    });
    return replacements.get(name);
}
// ziglint-ignore-end: Z041

// ast-grep-ignore: public-struct-field-default -- a comptime table; no caller constructs one
pub const TestingExpectPattern = struct {
    id: []const u8,
    module: []const u8,
    func: []const u8,
    arity: usize,
    type_arg: TypeArg = .none,
    replacement: []const u8,
    params: []const []const u8,
    replacement_type_param: bool = false,

    pub const TypeArg = enum {
        none,
        u8_only,
        non_u8_runtime,
        non_comptime_float,
    };

    pub fn origTypeLabel(self: TestingExpectPattern) ?[]const u8 {
        return switch (self.type_arg) {
            .u8_only => "u8",
            .non_u8_runtime => "T",
            .none, .non_comptime_float => null,
        };
    }
};

pub const testing_expect_patterns = [_]TestingExpectPattern{
    .{
        .id = "startsWith",
        .module = "mem",
        .func = "startsWith",
        .arity = 3,
        .type_arg = .u8_only,
        .replacement = "expectStringStartsWith",
        .params = &.{ "actual", "expected" },
    },
    .{
        .id = "endsWith",
        .module = "mem",
        .func = "endsWith",
        .arity = 3,
        .type_arg = .u8_only,
        .replacement = "expectStringEndsWith",
        .params = &.{ "actual", "expected" },
    },
    .{
        .id = "eql_u8",
        .module = "mem",
        .func = "eql",
        .arity = 3,
        .type_arg = .u8_only,
        .replacement = "expectEqualStrings",
        .params = &.{ "expected", "actual" },
    },
    .{
        .id = "eql_slice",
        .module = "mem",
        .func = "eql",
        .arity = 3,
        .type_arg = .non_u8_runtime,
        .replacement = "expectEqualSlices",
        .params = &.{ "T", "expected", "actual" },
        .replacement_type_param = true,
    },
    .{
        .id = "meta_eql",
        .module = "meta",
        .func = "eql",
        .arity = 2,
        .replacement = "expectEqual",
        .params = &.{ "expected", "actual" },
    },
    .{
        .id = "approxEqAbs",
        .module = "math",
        .func = "approxEqAbs",
        .arity = 4,
        .type_arg = .non_comptime_float,
        .replacement = "expectApproxEqAbs",
        .params = &.{ "expected", "actual", "tolerance" },
    },
    .{
        .id = "approxEqRel",
        .module = "math",
        .func = "approxEqRel",
        .arity = 4,
        .type_arg = .non_comptime_float,
        .replacement = "expectApproxEqRel",
        .params = &.{ "expected", "actual", "tolerance" },
    },
};

fn findTestingExpectPattern(id: []const u8) TestingExpectPattern {
    for (testing_expect_patterns) |pattern| {
        if (mem.eql(u8, pattern.id, id)) return pattern;
    }
    unreachable;
}

fn writeTestingExpectMessage(
    writer: *Io.Writer,
    context: []const u8,
    b: []const u8,
    y: []const u8,
    m: []const u8,
    d: []const u8,
    r: []const u8,
) !void {
    const pattern = findTestingExpectPattern(context);

    try writer.print("use {s}{s}{s}{s}({s}", .{ b, pattern.replacement, r, d, r });
    for (pattern.params, 0..) |param, idx| {
        if (idx > 0) try writer.print("{s}, {s}", .{ d, r });
        const color = if (idx == 0 and pattern.replacement_type_param) m else y;
        try writer.print("{s}{s}{s}", .{ color, param, r });
    }
    try writer.print(
        "{s}){s} instead of {s}expect{s}{s}({s}{s}std{s}{s}." ++
            "{s}{s}{s}{s}{s}.{s}{s}{s}{s}{s}({s}",
        .{ d, r, b, r, d, r, y, r, d, r, y, pattern.module, r, d, r, b, pattern.func, r, d, r },
    );
    if (pattern.origTypeLabel()) |orig_type| {
        try writer.print("{s}{s}{s}{s}, {s}", .{ m, orig_type, r, d, r });
    }
    try writer.print("{s}...)){s}", .{ d, r });
}

fn isHighlightDelimiter(byte: u8) bool {
    return switch (byte) {
        '{', '}', '.', ',', '=', ' ' => true,
        else => false,
    };
}

fn writeHighlightedStructInit(
    writer: *Io.Writer,
    code: []const u8,
    type_color: []const u8,
    dim: []const u8,
    reset: []const u8,
) !void {
    const yellow = "\x1b[33m";
    // Handle truncated case: "Type{" -> "Type{...}"
    const is_truncated = mem.endsWith(u8, code, "{");

    var i: usize = 0;
    var after_dot = false;
    var after_eq = false;
    var in_braces = false;

    while (i < code.len) {
        const c = code[i];
        if (c == '{') {
            try writer.print("{s}{c}{s}", .{ dim, c, reset });
            in_braces = true;
            i += 1;
        } else if (c == '}') {
            try writer.print("{s}{c}{s}", .{ dim, c, reset });
            i += 1;
        } else if (c == '.') {
            try writer.print("{s}{c}{s}", .{ dim, c, reset });
            after_dot = true;
            after_eq = false;
            i += 1;
        } else if (c == '=') {
            try writer.print("{s}{c}{s}", .{ dim, c, reset });
            after_eq = true;
            after_dot = false;
            i += 1;
        } else if (c == ',') {
            try writer.print("{s}{c}{s}", .{ dim, c, reset });
            after_eq = false;
            after_dot = false;
            i += 1;
        } else if (c == ' ') {
            try writer.writeByte(' ');
            i += 1;
        } else {
            // Find end of identifier/value
            const start = i;
            while (i < code.len and !isHighlightDelimiter(code[i])) : (i += 1) {}
            const token = code[start..i];
            if (!in_braces) {
                // Type name before { - magenta
                try writer.print("{s}{s}{s}", .{ type_color, token, reset });
            } else if (after_dot) {
                // Field name after . - yellow
                try writer.print("{s}{s}{s}", .{ yellow, token, reset });
            } else {
                // Value after = - no color
                try writer.writeAll(token);
            }
            after_dot = false;
        }
    }

    if (is_truncated) {
        try writer.print("{s}...}}{s}", .{ dim, reset });
    }
}

/// Generates a config struct with `enabled: bool` plus any extra fields.
fn RuleConfig(comptime Extra: type, comptime enabled_by_default: bool) type {
    const extra = @typeInfo(Extra).@"struct";

    var config_names: [1 + extra.field_names.len][:0]const u8 = undefined;
    var config_types: [1 + extra.field_names.len]type = undefined;
    var config_attrs: [1 + extra.field_names.len]std.lang.Type.Struct.FieldAttributes = undefined;

    const default_enabled: bool = enabled_by_default;
    config_names[0] = "enabled";
    config_types[0] = bool;
    config_attrs[0] = .{
        .default_value_ptr = @ptrCast(&default_enabled),
    };

    for (
        extra.field_names,
        extra.field_types,
        extra.field_attrs,
        0..,
    ) |name, FieldType, attrs, i| {
        config_names[1 + i] = name;
        config_types[1 + i] = FieldType;
        config_attrs[1 + i] = .{
            .@"comptime" = attrs.@"comptime",
            .@"align" = attrs.@"align",
            .default_value_ptr = attrs.default_value_ptr,
        };
    }

    return @Struct(.auto, null, &config_names, &config_types, &config_attrs);
}

test "rule codes" {
    try testing.expectEqualStrings("Z001", Rule.Z001.code());
}

test "Z017 recommends a coercion-preserving rewrite" {
    var output: Io.Writer.Allocating = .init(testing.allocator);
    defer output.deinit();

    try Rule.Z017.writeMessage(&output.writer, "allocThing()", false);

    try testing.expectEqualStrings(
        "avoid try in return; hoist it to preserve payload coercion: " ++
            "`const value = try allocThing(); return value;`",
        output.written(),
    );
}

test "Z002 recommends valid fixes for named discards" {
    var output: Io.Writer.Allocating = .init(testing.allocator);
    defer output.deinit();

    try Rule.Z002.writeMessage(&output.writer, "_result", false);

    try testing.expectEqualStrings(
        "initialized variable '_result' uses a named discard; " ++
            "rename it if used or write `_ = expression;` to discard the value",
        output.written(),
    );
}

test "Z003 includes the parser error" {
    var output: Io.Writer.Allocating = .init(testing.allocator);
    defer output.deinit();

    try Rule.Z003.writeMessage(&output.writer, "expected expression", false);

    try testing.expectEqualStrings("parse error: expected expression", output.written());
}

test "Z004 recommends preserving the declaration" {
    var output: Io.Writer.Allocating = .init(testing.allocator);
    defer output.deinit();

    try Rule.Z004.writeMessage(&output.writer, "point\x00Point", false);

    try testing.expectEqualStrings(
        "prefer type annotation 'Point' with an anonymous initializer " ++
            "for 'point'; preserve the declaration kind, modifiers, and fields",
        output.written(),
    );
}

test "Z020 recommends the enclosing named struct" {
    var output: Io.Writer.Allocating = .init(testing.allocator);
    defer output.deinit();

    try Rule.Z020.writeMessage(&output.writer, "Widget", false);

    try testing.expectEqualStrings(
        "inline @This() in named struct; use 'Widget' instead",
        output.written(),
    );
}

test "Z020 recommends Self for an anonymous struct" {
    var output: Io.Writer.Allocating = .init(testing.allocator);
    defer output.deinit();

    try Rule.Z020.writeMessage(&output.writer, "", false);

    try testing.expectEqualStrings(
        "inline @This(); assign it to `const Self = @This();`",
        output.written(),
    );
}

test "Z021 includes both accepted aliases" {
    var output: Io.Writer.Allocating = .init(testing.allocator);
    defer output.deinit();

    try Rule.Z021.writeMessage(&output.writer, "Wrong\x00Config", false);

    try testing.expectEqualStrings(
        "@This() alias 'Wrong' should match filename 'Config' or be 'Self'",
        output.written(),
    );
}

test "Z030 uses the receiver name" {
    var output: Io.Writer.Allocating = .init(testing.allocator);
    defer output.deinit();

    try Rule.Z030.writeMessage(
        &output.writer,
        "value\x00has early return before invalidation",
        false,
    );

    try testing.expectEqualStrings(
        "deinit should set value.* = undefined (has early return before invalidation)",
        output.written(),
    );
}

test "Z035 names the alias and the qualified path" {
    var output: Io.Writer.Allocating = .init(testing.allocator);
    defer output.deinit();

    try Rule.Z035.writeMessage(&output.writer, "testing\x00std.testing", false);

    try testing.expectEqualStrings(
        "use alias 'testing' instead of 'std.testing'",
        output.written(),
    );
}

test "every rule documents itself" {
    const info = @typeInfo(Rule).@"enum";
    inline for (info.field_names, info.field_values) |name, value| {
        const rule: Rule = @fromBackingInt(value);
        const meta = rule_docs.parseFrontmatter(rule.documentation());

        try testing.expectEqualStrings(name, meta.rule orelse "");
        try testing.expect(meta.title.len > 0);

        const enabled = meta.enabled orelse return error.MissingEnabledInFrontmatter;
        try testing.expectEqual(rule.defaultEnabled(), enabled);
    }
}

test "Z034 recommends writeAll for literal prints" {
    var output: Io.Writer.Allocating = .init(testing.allocator);
    defer output.deinit();

    try Rule.Z034.writeMessage(&output.writer, "", false);

    try testing.expectEqualStrings(
        "print() has no format placeholders and empty args; use writeAll() instead",
        output.written(),
    );
}

// ziglint-ignore-start: Z041 -- diagnostic fixture
test "Z041 recommends the lowercase optimize mode" {
    var output: Io.Writer.Allocating = .init(testing.allocator);
    defer output.deinit();

    try Rule.Z041.writeMessage(&output.writer, "ReleaseFast", false);

    try testing.expectEqualStrings(
        "optimize mode 'ReleaseFast' is deprecated; use 'fast'",
        output.written(),
    );
}
// ziglint-ignore-end: Z041

test "Z042 names gpa or arena" {
    var output: Io.Writer.Allocating = .init(testing.allocator);
    defer output.deinit();

    try Rule.Z042.writeMessage(&output.writer, "parameter\x00allocator", false);
    try testing.expectEqualStrings(
        "allocator parameter 'allocator' should be named 'gpa' or 'arena'",
        output.written(),
    );
}

test "Z038 recommends an anonymous call when no annotation is added" {
    var output: Io.Writer.Allocating = .init(testing.allocator);
    defer output.deinit();

    try Rule.Z038.writeMessage(&output.writer, "Foo", false);

    try testing.expectEqualStrings(
        "prefer an anonymous method call for type 'Foo'",
        output.written(),
    );
}

test "Z038 recommends the explicit type" {
    var output: Io.Writer.Allocating = .init(testing.allocator);
    defer output.deinit();

    try Rule.Z038.writeMessage(&output.writer, "foo\x00Foo", false);

    try testing.expectEqualStrings(
        "prefer type annotation 'Foo' with an anonymous method call for 'foo'",
        output.written(),
    );
}

test "Z036 formats each specific testing assertion" {
    const cases = [_]struct { context: []const u8, expected: []const u8 }{
        .{
            .context = "startsWith",
            .expected = "use expectStringStartsWith(actual, expected) " ++
                "instead of expect(std.mem.startsWith(u8, ...))",
        },
        .{
            .context = "endsWith",
            .expected = "use expectStringEndsWith(actual, expected) " ++
                "instead of expect(std.mem.endsWith(u8, ...))",
        },
        .{
            .context = "eql_u8",
            .expected = "use expectEqualStrings(expected, actual) " ++
                "instead of expect(std.mem.eql(u8, ...))",
        },
        .{
            .context = "eql_slice",
            .expected = "use expectEqualSlices(T, expected, actual) " ++
                "instead of expect(std.mem.eql(T, ...))",
        },
        .{
            .context = "meta_eql",
            .expected = "use expectEqual(expected, actual) instead of expect(std.meta.eql(...))",
        },
        .{
            .context = "approxEqAbs",
            .expected = "use expectApproxEqAbs(expected, actual, tolerance) " ++
                "instead of expect(std.math.approxEqAbs(...))",
        },
        .{
            .context = "approxEqRel",
            .expected = "use expectApproxEqRel(expected, actual, tolerance) " ++
                "instead of expect(std.math.approxEqRel(...))",
        },
    };

    for (cases) |tc| {
        var output: Io.Writer.Allocating = .init(testing.allocator);
        defer output.deinit();
        try Rule.Z036.writeMessage(&output.writer, tc.context, false);
        try testing.expectEqualStrings(tc.expected, output.written());
    }
}

test "Z044 names the alias, path, use count, and savings" {
    var output: Io.Writer.Allocating = .init(testing.allocator);
    defer output.deinit();

    try Rule.Z044.writeMessage(&output.writer, "std.mem\x00mem\x005", false);
    try testing.expectEqualStrings(
        "prefer alias 'mem' for 'std.mem': 5 uses save 3 tokens and 2 nodes",
        output.written(),
    );
}

test "Z018 message names enum intCast casts" {
    var output: Io.Writer.Allocating = .init(testing.allocator);
    defer output.deinit();

    try Rule.Z018.writeMessage(&output.writer, "u32\x00intcast_as", false);
    try testing.expectEqualStrings(
        "redundant @as and @intCast: type u32 already known from context",
        output.written(),
    );

    output.clearRetainingCapacity();
    try Rule.Z018.writeMessage(&output.writer, "u32\x00intcast", false);
    try testing.expectEqualStrings(
        "redundant @intCast: type u32 already known from context",
        output.written(),
    );
}

test "Z045 message names the redundant keyword" {
    var output: Io.Writer.Allocating = .init(testing.allocator);
    defer output.deinit();

    try Rule.Z045.writeMessage(&output.writer, "", false);
    try testing.expectEqualStrings(
        "redundant comptime: expression is already evaluated at comptime",
        output.written(),
    );
}
