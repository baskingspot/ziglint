//! Fast token text without re-tokenizing the source.
//!
//! `Ast.tokenSlice` re-runs the tokenizer for identifiers, keywords, builtins,
//! and literals. Rules compare token text constantly, so a plain identifier
//! reads straight from the source slice instead.

const std = @import("std");
const testing = std.testing;
const Ast = std.zig.Ast;

fn isIdentByte(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_' or c >= 0x80;
}

/// The token's bytes. Identifiers, keywords, and `@builtins` scan directly from
/// the source; a quoted identifier or any non-identifier token uses
/// `Ast.tokenSlice`.
pub fn text(tree: *const Ast, token: Ast.TokenIndex) []const u8 {
    const start = tree.tokenStart(token);
    const src = tree.source[start..];
    if (src.len == 0) return src;
    const c = src[0];
    if (!(std.ascii.isAlphabetic(c) or c == '_' or c == '@' or c >= 0x80)) {
        return tree.tokenSlice(token);
    }
    var i: usize = 0;
    if (c == '@') i = 1;
    if (i < src.len and src[i] == '"') return tree.tokenSlice(token);
    while (i < src.len and isIdentByte(src[i])) : (i += 1) {}
    if (i == 0) return tree.tokenSlice(token);
    return src[0..i];
}

/// Whether the token's text is `name`.
pub fn is(tree: *const Ast, token: Ast.TokenIndex, name: []const u8) bool {
    return std.mem.eql(u8, text(tree, token), name);
}

/// Whether two tokens have the same text.
pub fn eql(tree: *const Ast, a: Ast.TokenIndex, b: Ast.TokenIndex) bool {
    if (a == b) return true;
    if (tree.source[tree.tokenStart(a)] != tree.source[tree.tokenStart(b)]) return false;
    return std.mem.eql(u8, text(tree, a), text(tree, b));
}

test "text and is read plain and quoted identifiers" {
    const source = "const foo = bar; const @\"a b\" = @This();";
    var tree: Ast = try .parse(testing.allocator, source, .{});
    defer tree.deinit(testing.allocator);

    try testing.expect(is(&tree, 1, "foo"));
    try testing.expect(!is(&tree, 1, "fo"));
    try testing.expect(!is(&tree, 1, "fooBar"));
    try testing.expect(is(&tree, 6, "@\"a b\""));
    try testing.expect(is(&tree, 8, "@This"));
    try testing.expect(eql(&tree, 1, 1));
}
