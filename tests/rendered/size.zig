//! A rendered page against its data: a list read by many bindings is written once, so the
//! page grows with the list, not with the list times the bindings that read it.
const std = @import("std");
const Changes = @import("Changes");
const Wide = @import("Wide");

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
