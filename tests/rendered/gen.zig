//! Lowers one fixture beside it to the Zig the size test renders: `gen <Name> <out>`.
const std = @import("std");
const pjsx = @import("pjsx");

const fixtures = .{
    .{ "Changes", @embedFile("Changes.ptsx") },
    .{ "Wide", @embedFile("Wide.ptsx") },
    .{ "Bounds", @embedFile("Bounds.ptsx") },
    .{ "Index", @embedFile("Index.ptsx") },
};

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    if (args.len != 3) return error.Usage;
    const name = args[1];
    const source = inline for (fixtures) |fixture| {
        if (std.mem.eql(u8, fixture[0], name)) break fixture[1];
    } else return error.UnknownFixture;
    const file = try std.fmt.allocPrint(arena, "{s}.ptsx", .{name});
    const ir = try pjsx.compiler.createPjsxModule(arena, source, file, .{});
    var program = try pjsx.targets.zig.Program.init(arena, &.{ir});
    const code = program.lower(arena, name) catch |failure| {
        std.debug.print("pjsx: {s}\n", .{pjsx.lastError()});
        return failure;
    };
    try std.Io.Dir.cwd().writeFile(init.io, .{
        .sub_path = args[2],
        .data = code,
    });
}
