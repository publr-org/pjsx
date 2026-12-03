//! Whose words a module's messages are: every `Publr.t(`, `Publr.tn(`, `Publr.tx(` in it
//! written as `Publr.dt("<domain>", `, `Publr.dtn(…`, `Publr.dtx(…`, so each call carries its
//! domain to every target (the Zig render, the server's script engine, the browser) and the
//! host looks it up in that domain's catalogue. Strings, regular expressions and comments
//! are left as they are, a template literal's `${…}` is code like the rest; a call already
//! naming its domain is kept.
const std = @import("std");
const Allocator = std.mem.Allocator;

const calls = [_][2][]const u8{
    .{ "Publr.tn(", "Publr.dtn(" },
    .{ "Publr.tx(", "Publr.dtx(" },
    .{ "Publr.t(", "Publr.dt(" },
};

/// How deep template literals nest inside each other's `${…}`.
const nesting_max = 16;

const Scanner = struct {
    source: []const u8,
    index: usize = 0,
    /// For each template literal whose `${…}` the scan is in: the braces open inside it.
    braces: [nesting_max]u32 = undefined,
    depth: u32 = 0,

    /// Just past the text of the template literal from `index` (after its backtick or a
    /// `}` closing a `${…}`): at its closing backtick, or inside the next `${`.
    fn template_text(scanner: *Scanner) void {
        const source = scanner.source;

        while (scanner.index < source.len) {
            const char = source[scanner.index];
            if (char == '\\') {
                scanner.index += 2;
                continue;
            }
            if (char == '`') {
                scanner.index += 1;
                return;
            }
            if (char == '$' and scanner.index + 1 < source.len and source[scanner.index + 1] == '{') {
                scanner.index += 2;
                if (scanner.depth == nesting_max) {
                    scanner.index = source.len;
                    return;
                }
                scanner.braces[scanner.depth] = 0;
                scanner.depth += 1;
                return;
            }
            scanner.index += 1;
        }
    }

    /// A brace in code: counted against the `${…}` the scan is in, whose closing `}` goes
    /// back to the template's text.
    fn brace(scanner: *Scanner, char: u8) void {
        scanner.index += 1;
        if (scanner.depth == 0) return;
        const open = &scanner.braces[scanner.depth - 1];
        if (char == '{') {
            open.* += 1;
            return;
        }
        if (open.* > 0) {
            open.* -= 1;
            return;
        }
        scanner.depth -= 1;
        scanner.template_text();
    }
};

/// `source` with every message call stamped with `domain`; the source itself when it has none.
pub fn stamp(allocator: Allocator, source: []const u8, domain: []const u8) Allocator.Error![]const u8 {
    std.debug.assert(domain.len > 0);

    if (std.mem.indexOf(u8, source, "Publr.t") == null) return source;

    var out: std.ArrayList(u8) = .empty;
    var scanner: Scanner = .{ .source = source };
    var last: usize = 0;

    while (scanner.index < source.len) {
        const index = scanner.index;
        const char = source[index];

        if (char == '/' and index + 1 < source.len and source[index + 1] == '/') {
            scanner.index = std.mem.indexOfScalarPos(u8, source, index, '\n') orelse source.len;
            continue;
        }
        if (char == '/' and index + 1 < source.len and source[index + 1] == '*') {
            const close = std.mem.indexOfPos(u8, source, index + 2, "*/");
            scanner.index = if (close) |at| at + 2 else source.len;
            continue;
        }
        if (char == '"' or char == '\'') {
            scanner.index = past_string(source, index);
            continue;
        }
        if (char == '`') {
            scanner.index += 1;
            scanner.template_text();
            continue;
        }
        if (char == '/' and starts_regex(source, index)) {
            scanner.index = past_regex(source, index);
            continue;
        }
        if (char == '{' or char == '}') {
            scanner.brace(char);
            continue;
        }

        const after_word = index == 0 or !word_char(source[index - 1]);
        const call = if (after_word) call_at(source[index..]) else null;

        if (call) |pair| {
            try out.appendSlice(allocator, source[last..index]);
            try out.appendSlice(allocator, pair[1]);
            try out.append(allocator, '"');
            try out.appendSlice(allocator, domain);
            try out.appendSlice(allocator, "\", ");
            scanner.index += pair[0].len;
            last = scanner.index;
            continue;
        }

        scanner.index += 1;
    }

    if (last == 0) return source;

    try out.appendSlice(allocator, source[last..]);
    return out.items;
}

fn call_at(rest: []const u8) ?[2][]const u8 {
    for (calls) |pair| {
        if (std.mem.startsWith(u8, rest, pair[0])) return pair;
    }
    return null;
}

fn word_char(char: u8) bool {
    return std.ascii.isAlphanumeric(char) or char == '_' or char == '$' or char == '.';
}

/// Just past the string starting at `start`; an unclosed one ends at its line.
fn past_string(source: []const u8, start: usize) usize {
    const quote = source[start];
    var index = start + 1;

    while (index < source.len) {
        if (source[index] == '\\') {
            index += 2;
            continue;
        }
        if (source[index] == quote or source[index] == '\n') return index + 1;
        index += 1;
    }

    return source.len;
}

/// Whether the `/` at `at` opens a regular expression: after an operator or an opening
/// bracket, never after a value (where it divides) or in markup text (`</div>`).
fn starts_regex(source: []const u8, at: usize) bool {
    if (at > 0 and source[at - 1] == '<') return false;
    if (at + 1 < source.len and source[at + 1] == '>') return false;

    var index = at;
    while (index > 0) {
        index -= 1;
        const char = source[index];
        if (char == ' ' or char == '\t' or char == '\n' or char == '\r') continue;
        return std.mem.indexOfScalar(u8, "(,=:[!&|?;+-*%~^", char) != null;
    }
    return true;
}

/// Just past the regular expression starting at `start`: its `[…]` classes may hold `/`.
fn past_regex(source: []const u8, start: usize) usize {
    var index = start + 1;
    var class = false;

    while (index < source.len) {
        const char = source[index];
        if (char == '\\') {
            index += 2;
            continue;
        }
        if (char == '\n') return index;
        if (char == '[') class = true;
        if (char == ']') class = false;
        if (char == '/' and !class) return index + 1;
        index += 1;
    }

    return source.len;
}

test "every message call names the module's domain; strings, comments and stamped ones stay" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const source =
        \\const a = Publr.t("Save");
        \\const b = Publr.tn("{count} item", "{count} items", n);
        \\const c = Publr.tx("verb", "Post", { name });
        \\// Publr.t("in a comment")
        \\const d = "Publr.t(\"in a string\")";
        \\const e = Publr.dt("publr", "Cancel");
        \\const f = MyPublr.t("other");
    ;
    const stamped = try stamp(arena, source, "orders");

    try std.testing.expectEqualStrings(
        \\const a = Publr.dt("orders", "Save");
        \\const b = Publr.dtn("orders", "{count} item", "{count} items", n);
        \\const c = Publr.dtx("orders", "verb", "Post", { name });
        \\// Publr.t("in a comment")
        \\const d = "Publr.t(\"in a string\")";
        \\const e = Publr.dt("publr", "Cancel");
        \\const f = MyPublr.t("other");
    , stamped);

    const plain = "export function A() { return <div />; }";

    try std.testing.expect((try stamp(arena, plain, "orders")).ptr == plain.ptr);
}

test "regular expressions and nested template literals do not hide the calls after them" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const source =
        \\const code = text.replace(/`([^`]+)`/g, "<code>$1</code>");
        \\const list = `<ul>${lines.map((line) => `<li>${line}</li>`).join("")}</ul>`;
        \\const label = `${Publr.t("Items")}: ${count / 2}`;
        \\const x = <p>{a / b} {Publr.t("Bold")}</p>;
    ;
    const stamped = try stamp(arena, source, "orders");

    try std.testing.expect(std.mem.indexOf(u8, stamped, "`${Publr.dt(\"orders\", \"Items\")}") != null);
    try std.testing.expect(std.mem.indexOf(u8, stamped, "{Publr.dt(\"orders\", \"Bold\")}") != null);
}
