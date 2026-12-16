//! Translated messages are literal strings. Every `Publr.t(…)` a module makes, whatever
//! target lowers it, is checked here as the module is parsed: the texts are what
//! translators are given (the `.pot`), so one read from a variable would render untranslated
//! in every language (Dawid, 2026-12-16).

const std = @import("std");
const ast = @import("ast.zig");
const err = @import("err.zig");
const Node = ast.Node;

/// A message `Publr.t` and its siblings translate, as each takes its texts: the domain first
/// for `dt…`, then the context for `…tx`, then the text (the one and the other for `…tn`).
const message_calls = [_]struct { name: []const u8, texts: u32 }{
    .{ .name = "t", .texts = 1 },
    .{ .name = "tx", .texts = 2 },
    .{ .name = "tn", .texts = 2 },
    .{ .name = "dt", .texts = 2 },
    .{ .name = "dtx", .texts = 3 },
    .{ .name = "dtn", .texts = 3 },
};

/// Every `Publr.t(…)` in the module, in markup, helpers and handlers alike, takes its texts as
/// literal strings: they are what translators are given (the `.pot`), so a text read from a
/// variable would render untranslated in every language. The `{ name: value }` last stays free.
pub fn literalMessages(program: *Node, source: []const u8, filename: []const u8) err.Error!void {
    const Found = struct {
        call: ?*Node = null,
        name: []const u8 = "",
    };
    var found: Found = .{};
    const visit = struct {
        fn visit(into: *Found, node: *Node) anyerror!void {
            if (into.call != null or node.type != .CallExpression) return;
            const callee = node.callee orelse return;
            if (callee.type != .MemberExpression or callee.computed) return;
            const object = callee.object orelse return;
            const property = callee.property orelse return;
            if (object.type != .Identifier or !std.mem.eql(u8, object.name, "Publr")) return;
            const texts = for (message_calls) |call| {
                if (std.mem.eql(u8, call.name, property.name)) break call.texts;
            } else return;
            for (node.arguments[0..@min(texts, node.arguments.len)]) |argument| {
                if (literalText(argument)) continue;
                into.call = node;
                into.name = property.name;
                return;
            }
        }
    }.visit;
    ast.walk(program, &found, visit) catch |failure| switch (failure) {
        error.OutOfMemory => return error.OutOfMemory,
        else => unreachable,
    };
    const call = found.call orelse return;
    const written = source[call.start..@min(call.end, call.start + 120)];
    return err.fail(
        "pjsx: {s}: Publr.{s} takes its texts as literal strings, so translators are given them: {s}. " ++
            "Write each text in the call (`Publr.t(\"Held\")`, one call per text where a value chooses " ++
            "between them); values go in `{{ name: value }}` as placeholders (`Publr.t(\"On {{version}}\", {{ version }})`)",
        .{ filename, found.name, written },
    );
}

/// A string literal, or a template literal with no `${…}`.
fn literalText(node: *const Node) bool {
    return switch (node.type) {
        .Literal => node.value.isString(),
        .TemplateLiteral => node.expressions.len == 0,
        else => false,
    };
}
