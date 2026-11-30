//! Rendered pages against their data. A list read by many bindings is written once, so the
//! page grows with the list, not with the list times the bindings that read it; an item read
//! past either end of its list is absent, as JavaScript reads it, and an item read by a plain
//! index past either end fails the render with an error naming the read, where JavaScript throws.
const std = @import("std");
const Changes = @import("Changes");
const Wide = @import("Wide");
const Bounds = @import("Bounds");
const Index = @import("Index");

fn Entry(comptime View: type) type {
    return std.meta.Elem(@FieldType(View.Props, "entries"));
}

fn entries(arena: std.mem.Allocator, comptime View: type, count: u32) ![]const Entry(View) {
    const list = try arena.alloc(Entry(View), count);
    for (list, 0..) |*entry, at| entry.* = .{
        .id = try std.fmt.allocPrint(arena, "change-{d}", .{at}),
        .title = try std.fmt.allocPrint(arena, "Page {d} changed its title", .{at}),
        .tab = if (at % 2 == 0) "pages" else "records",
        .href = try std.fmt.allocPrint(arena, "/admin/merge/changes/{d}", .{at}),
    };
    return list;
}

/// How much the page grows from 10 entries to 200.
fn growth(arena: std.mem.Allocator, comptime View: type) !usize {
    var sizes: [2]usize = undefined;
    for (&sizes, [_]u32{ 10, 200 }) |*size, count| {
        var out: std.Io.Writer.Allocating = .init(arena);
        try View.render(&out.writer, arena, .{
            .entries = try entries(arena, View, count),
        });
        size.* = out.written().len;
    }
    return sizes[1] - sizes[0];
}

test "a list read by many bindings is written once" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // The 190 entries more, as JSON.
    const data = (try std.json.Stringify.valueAlloc(arena, try entries(arena, Changes, 200), .{})).len -
        (try std.json.Stringify.valueAlloc(arena, try entries(arena, Changes, 10), .{})).len;
    const changes = try growth(arena, Changes);
    const wide = try growth(arena, Wide);

    // Each entry is drawn as its row and carried once beside the state, its row's binding
    // reading it besides: a few times its JSON, attribute-escaped.
    try std.testing.expect(changes < data * 5);
    // Twelve more bindings reading the list add nothing that grows with it.
    try std.testing.expect(wide < changes + data / 10);
}

fn rendered(arena: std.mem.Allocator, comptime View: type, count: u32) ![]const u8 {
    var out: std.Io.Writer.Allocating = .init(arena);
    try View.render(&out.writer, arena, .{
        .entries = try entries(arena, View, count),
    });
    return out.written();
}

fn expectContains(page: []const u8, expected: []const u8) !void {
    if (std.mem.indexOf(u8, page, expected) == null) {
        std.debug.print("\nexpected to find:\n{s}\nin:\n{s}\n", .{ expected, page });
        return error.TestExpectedContains;
    }
}

test "an item read before the start, past the end or at no whole index is absent" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const none = try rendered(arena, Bounds, 0);
    try expectContains(none, "<p class=\"first\">none</p><p class=\"before\">none</p><p class=\"second\">none</p><p class=\"half\">none</p>");
    try expectContains(none, "<ul></ul>");
    const one = try rendered(arena, Bounds, 1);
    try expectContains(one, "<p class=\"first\">change-0</p><p class=\"before\">none</p><p class=\"second\">none</p>");
    try expectContains(one, "change-0 after none");
    const two = try rendered(arena, Bounds, 2);
    try expectContains(two, "<p class=\"second\">change-1</p><p class=\"half\">none</p>");
    try expectContains(two, "change-1 after change-0");
}

test "an item read by a plain index past either end fails the render, naming the read" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const two = try rendered(arena, Index, 2);
    try expectContains(two, "<p class=\"second\">change-1</p>");
    try expectContains(two, "change-1 is Page 1 changed its title");
    for ([_]u32{ 0, 1 }) |count| {
        try std.testing.expectError(error.@"entries[1] has no item at that index", rendered(arena, Index, count));
    }
}
