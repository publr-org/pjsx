//! A view's compiled expressions on the server. The consumer runs them with its
//! JavaScript engine (`Expressions`): a render's values are laid as the engine's own, part
//! by part, an expression's answer is read off the engine where it lies, and no JSON text is
//! written or parsed between the two. The answer is written the way the browser's runtime
//! applies the same value after hydration (`publr-js/src/core/directives.ts`), so the first
//! render and the live page agree.
//!
//! A value crosses as JSON has it, both ways: a Zig value as `std.json` writes it (what the
//! page hands the browser in its seeds), an answer as `JSON.stringify` writes it (a `Date` is
//! its ISO text, `NaN` is null, a function is `undefined`).

const std = @import("std");
const semantics = @import("semantics.zig");

/// One value of the engine's, as the engine itself holds it (a `JSValue`): opaque here,
/// handed back to the engine it came from.
pub const Raw = struct {
    bits: [2]u64,
};

/// What the render asks the engine to make.
pub const Made = union(enum) {
    undefined,
    null,
    boolean: bool,
    number: f64,
    string: []const u8,
    list,
    object,
    /// An object that reads what it does not hold from another: a slot's scope, over the
    /// props of its instance.
    object_over: Raw,
};

pub const Escape = *const fn (w: *std.Io.Writer, text: []const u8) anyerror!void;

/// What runs compiled expressions: the consumer's engine, reached through the request a
/// render hands down. A `Raw` the engine answers is the caller's, who hands it on once: into
/// an object or a list, to `keep`, or to `free`. Every `Raw` inside a `Value` is the engine's
/// and lives as long as the render.
pub const Expressions = struct {
    context: *anyopaque,
    make: *const fn (context: *anyopaque, made: Made) anyerror!Raw,
    /// `object[name] = value`, the value taken even when it fails.
    set_field: *const fn (context: *anyopaque, object: Raw, name: [:0]const u8, value: Raw) anyerror!void,
    /// `list[index] = value`, the value taken even when it fails.
    set_item: *const fn (context: *anyopaque, list: Raw, index: u32, value: Raw) anyerror!void,
    /// A second hold on a value.
    share: *const fn (context: *anyopaque, value: Raw) Raw,
    free: *const fn (context: *anyopaque, value: Raw) void,
    /// Takes the value and frees it when the render ends.
    keep: *const fn (context: *anyopaque, value: Raw) anyerror!void,
    /// `module`'s slots over a render instance's state, kept by the engine.
    table: *const fn (context: *anyopaque, module: []const u8, state: Raw) anyerror!Raw,
    /// Runs `slot` of `module`'s table with the slot's scope.
    run: *const fn (
        context: *anyopaque,
        arena: std.mem.Allocator,
        table: Raw,
        module: []const u8,
        slot: [:0]const u8,
        scope: Raw,
    ) anyerror!Value,
    /// How many items a list has; null for anything but a list.
    length: *const fn (context: *anyopaque, value: Raw) anyerror!?u32,
    item: *const fn (context: *anyopaque, arena: std.mem.Allocator, list: Raw, index: u32) anyerror!Value,
    /// A field an object holds itself; `undefined` for one it does not, or off a list.
    field: *const fn (context: *anyopaque, arena: std.mem.Allocator, object: Raw, name: [:0]const u8) anyerror!Value,
    /// The value as JSON, through `escape`: for the page itself (an attribute, a row's key).
    write_json: *const fn (context: *anyopaque, value: Raw, w: *std.Io.Writer, escape: Escape) anyerror!void,
};

/// An array or object the engine holds, kept until the render ends.
pub const Held = struct {
    engine: *const Expressions,
    raw: Raw,

    fn length(held: Held) Error!?u32 {
        return held.engine.length(held.engine.context, held.raw);
    }

    fn item(held: Held, arena: std.mem.Allocator, index: u32) Error!Value {
        return held.engine.item(held.engine.context, arena, held.raw, index);
    }

    fn field(held: Held, arena: std.mem.Allocator, name: [:0]const u8) Error!Value {
        return held.engine.field(held.engine.context, arena, held.raw, name);
    }

    fn write_json(held: Held, w: *std.Io.Writer, escape: Escape) Error!void {
        return held.engine.write_json(held.engine.context, held.raw, w, escape);
    }
};

/// A JavaScript value as the server read it back.
pub const Value = union(enum) {
    undefined,
    null,
    boolean: bool,
    number: f64,
    string: []const u8,
    /// An array or object, where the engine holds it: a list's rows, a class array.
    held: Held,
};

/// `[]` and `{}` as constants of a module's state, which `.{}` cannot tell apart.
pub const no_items: [0]bool = .{};
pub const no_fields: struct {} = .{};
/// `null` as a constant: `Value.null` alone is the tag's name.
pub const null_value: Value = .null;

pub const Error = error{ OutOfMemory, NoExpressions } || anyerror;

fn engine_of(expressions: ?*const anyopaque) Error!*const Expressions {
    return @ptrCast(@alignCast(expressions orelse return error.NoExpressions));
}

/// Runs a compiled expression with the scope `fields` (a struct of the names it
/// reads) over the render instance `held` (a pointer to one, or one of its own);
/// `expressions` is the request's (null in a render that has no engine, which a view with
/// compiled expressions cannot do). A text it answers lives in `arena`.
pub fn evaluate(
    expressions: ?*const anyopaque,
    arena: std.mem.Allocator,
    module: []const u8,
    slot: [:0]const u8,
    held: anytype,
    fields: anytype,
) Error!Value {
    if (@typeInfo(@TypeOf(held)) != .pointer) {
        var own = held;
        return evaluate(expressions, arena, module, slot, &own, fields);
    }
    const engine = try engine_of(expressions);
    return run_slot(engine, arena, try held.laid_for(engine, arena, module), module, slot, fields);
}

/// Its own function, as what lays values below is: a view holds a call for each expression,
/// not a copy of the laying of its scope.
noinline fn run_slot(
    engine: *const Expressions,
    arena: std.mem.Allocator,
    laid: Laid,
    module: []const u8,
    slot: [:0]const u8,
    fields: anytype,
) Error!Value {
    const scope = try engine.make(engine.context, .{
        .object_over = laid.props,
    });
    defer engine.free(engine.context, scope);
    try lay_fields(engine, arena, scope, fields, .absent_left_out);
    return engine.run(engine.context, arena, laid.table, module, slot, scope);
}

/// JavaScript truthiness.
pub fn truthy(value: Value) bool {
    return switch (value) {
        .undefined, .null => false,
        .boolean => |boolean| boolean,
        .number => |number| number != 0 and !std.math.isNan(number),
        .string => |text| text.len != 0,
        .held => true,
    };
}

/// The value as JSX writes a child: nothing for null, undefined and booleans.
pub fn write_text(w: *std.Io.Writer, value: Value, escape: anytype) !void {
    switch (value) {
        .undefined, .null, .boolean => {},
        .number => |number| try semantics.write_number(w, number),
        .string => |text| try escape(w, text),
        .held => |held| try held.write_json(w, escape),
    }
}

/// The value as a bound attribute: absent for null, undefined and false; bare for
/// true; an `aria-*` boolean spelled out. Writes its own leading space.
pub fn write_attribute(w: *std.Io.Writer, name: []const u8, value: Value, escape: anytype) !void {
    switch (value) {
        .undefined, .null => {},
        .boolean => |boolean| if (std.mem.startsWith(u8, name, "aria-")) {
            try w.print(" {s}=\"{s}\"", .{ name, if (boolean) "true" else "false" });
        } else if (boolean) {
            try w.print(" {s}", .{name});
        },
        .number => |number| {
            try w.print(" {s}=\"", .{name});
            try semantics.write_number(w, number);
            try w.writeAll("\"");
        },
        .string => |text| {
            try w.print(" {s}=\"", .{name});
            try escape(w, text);
            try w.writeAll("\"");
        },
        .held => |held| {
            try w.print(" {s}=\"", .{name});
            try held.write_json(w, escape);
            try w.writeAll("\"");
        },
    }
}

/// The value as a class layer: a string, or an array of them, falsy items left out.
pub fn classes(arena: std.mem.Allocator, value: Value) Error![]const u8 {
    switch (value) {
        .undefined, .null, .boolean => return "",
        .number => |number| return semantics.number_to_string(arena, number),
        .string => |text| return text,
        .held => |held| {
            const count = try held.length() orelse return "";
            var out: std.Io.Writer.Allocating = .init(arena);
            for (0..count) |index| {
                const word = try held.item(arena, @intCast(index));
                if (word != .string or word.string.len == 0) continue;
                if (out.written().len > 0) try out.writer.writeAll(" ");
                try out.writer.writeAll(word.string);
            }
            return std.mem.trim(u8, out.written(), " ");
        },
    }
}

/// The value as a typed prop: a string, a number, a boolean, an enum by its tag, an
/// optional of those, or a slice or struct read from what the engine holds.
pub fn into(comptime T: type, arena: std.mem.Allocator, value: Value) Error!T {
    switch (@typeInfo(T)) {
        .optional => |optional| return switch (value) {
            .undefined, .null => null,
            else => try into(optional.child, arena, value),
        },
        .bool => return truthy(value),
        .float => return switch (value) {
            .number => |number| @floatCast(number),
            .boolean => |boolean| if (boolean) 1 else 0,
            else => std.math.nan(T),
        },
        .@"enum" => return switch (value) {
            .string => |text| std.meta.stringToEnum(T, text) orelse error.InvalidEnumTag,
            else => error.InvalidEnumTag,
        },
        else => {},
    }
    if (T == []const u8) return switch (value) {
        .undefined, .null => "",
        .boolean => |boolean| if (boolean) "true" else "false",
        .number => |number| try semantics.number_to_string(arena, number),
        .string => |text| text,
        .held => |held| {
            var out: std.Io.Writer.Allocating = .init(arena);
            try held.write_json(&out.writer, as_it_is);
            return out.written();
        },
    };
    return switch (value) {
        .held => try read(T, arena, value, 0),
        else => error.UnexpectedToken,
    };
}

/// How deep a typed prop is read: a list that holds itself is an error, never a crash.
const depth_max = 256;

/// The value as a `T`, strictly, as `std.json` reads a document: a missing field takes its
/// default, one without is an error, names `T` does not have are left out.
fn read(comptime T: type, arena: std.mem.Allocator, value: Value, depth: u32) Error!T {
    if (depth == depth_max) return error.TooDeep;
    switch (@typeInfo(T)) {
        .bool => return if (value == .boolean) value.boolean else error.UnexpectedToken,
        .float => return switch (value) {
            .number => |number| @floatCast(number),
            .string => |text| try std.fmt.parseFloat(T, text),
            else => error.UnexpectedToken,
        },
        .int => {
            const number = switch (value) {
                .number => |number| number,
                .string => |text| return std.fmt.parseInt(T, text, 10),
                else => return error.UnexpectedToken,
            };
            if (@floor(number) != number) return error.InvalidNumber;
            // One past the largest: a power of two, which a number holds whatever the size.
            const past: f64 = comptime @floatFromInt(std.math.maxInt(T) + 1);
            if (number < std.math.minInt(T) or number >= past) return error.Overflow;
            return @intFromFloat(number);
        },
        .optional => |optional| return if (value == .null) null else try read(optional.child, arena, value, depth),
        .@"enum" => return switch (value) {
            .string => |text| std.meta.stringToEnum(T, text) orelse error.InvalidEnumTag,
            else => error.UnexpectedToken,
        },
        .@"struct" => |info| {
            if (value != .held or try value.held.length() != null) return error.UnexpectedToken;
            var out: T = undefined;
            inline for (info.field_names, info.field_types, info.field_attrs) |name, Field, attrs| {
                const given = try value.held.field(arena, name);
                @field(out, name) = if (given != .undefined)
                    try read(Field, arena, given, depth + 1)
                else if (comptime attrs.defaultValue(Field)) |default|
                    default
                else
                    return error.MissingField;
            }
            return out;
        },
        .pointer => |pointer| {
            if (pointer.size != .slice) @compileError("a compiled expression cannot fill a " ++ @typeName(T));
            if (pointer.child == u8 and value == .string) return value.string;
            if (value != .held) return error.UnexpectedToken;
            const count = try value.held.length() orelse return error.UnexpectedToken;
            const items = try arena.alloc(pointer.child, count);
            for (items, 0..) |*item, index| {
                item.* = try read(pointer.child, arena, try value.held.item(arena, @intCast(index)), depth + 1);
            }
            return items;
        },
        else => @compileError("a compiled expression cannot fill a " ++ @typeName(T)),
    }
}

/// A Zig value as the engine would hand it back: strings, numbers, booleans, enum
/// tags, an absent optional as `undefined`, anything else laid in the engine.
pub fn of(expressions: ?*const anyopaque, arena: std.mem.Allocator, value: anytype) Error!Value {
    const T = @TypeOf(value);
    switch (@typeInfo(T)) {
        .optional => return if (value) |present| of(expressions, arena, present) else .undefined,
        .bool => return .{
            .boolean = value,
        },
        .float, .comptime_float => return .{
            .number = value,
        },
        .int, .comptime_int => return .{
            .number = @floatFromInt(value),
        },
        .@"enum" => return .{
            .string = @tagName(value),
        },
        .null => return .null,
        else => {},
    }
    if (T == Value) return value;
    if (T == []const u8) return .{
        .string = value,
    };
    if (comptime @typeInfo(T) == .pointer and @typeInfo(T).pointer.size == .one and @typeInfo(@typeInfo(T).pointer.child) == .array) {
        if (@typeInfo(@typeInfo(T).pointer.child).array.child == u8) return .{
            .string = value,
        };
    }
    const engine = try engine_of(expressions);
    return kept(engine, try lay(engine, arena, value));
}

/// A list the engine answered, row by row: empty for anything but an array. Each row is the
/// list's own, where the engine holds it.
pub fn rows(arena: std.mem.Allocator, value: Value) Error![]const Value {
    if (value != .held) return &.{};
    const count = try value.held.length() orelse return &.{};
    const out = try arena.alloc(Value, count);
    for (out, 0..) |*row, index| row.* = try value.held.item(arena, @intCast(index));
    return out;
}

/// `value.name`, as JavaScript reads it: `undefined` off anything but an object.
pub fn member(arena: std.mem.Allocator, value: Value, name: [:0]const u8) Error!Value {
    std.debug.assert(name.len > 0);
    return if (value == .held) value.held.field(arena, name) else .undefined;
}

fn as_it_is(w: *std.Io.Writer, text: []const u8) anyerror!void {
    try w.writeAll(text);
}

/// The value as `JSON.stringify` writes it: a list row's key, which the page carries.
pub fn json_text(arena: std.mem.Allocator, value: Value) Error![]const u8 {
    return switch (value) {
        .undefined, .null => "null",
        .boolean => |boolean| if (boolean) "true" else "false",
        .number => |number| try semantics.number_to_string(arena, number),
        .string => |text| try std.json.Stringify.valueAlloc(arena, text, .{}),
        .held => |held| {
            var out: std.Io.Writer.Allocating = .init(arena);
            try held.write_json(&out.writer, as_it_is);
            return out.written();
        },
    };
}

/// Which of `tags` a value names: its index, or `tags.len` when none (or not a string).
pub fn tag(arena: std.mem.Allocator, value: Value, tags: []const []const u8) Error!usize {
    _ = arena;
    if (value != .string) return tags.len;
    for (tags, 0..) |candidate, index| {
        if (std.mem.eql(u8, candidate, value.string)) return index;
    }
    return tags.len;
}

/// A render instance for its compiled expressions: its state and its props as the
/// render holds them, laid in the engine when the first expression runs, once.
pub fn Instance(comptime StateFields: type, comptime PropsFields: type) type {
    return struct {
        state: StateFields,
        props: PropsFields,
        /// The engine the state was laid in.
        engine: ?*const Expressions = null,
        state_raw: Raw = undefined,
        laid: ?Laid = null,

        noinline fn laid_for(held: *@This(), engine: *const Expressions, arena: std.mem.Allocator, module: []const u8) Error!Laid {
            const state = try held.state_for(engine, arena);
            if (held.laid) |laid| return laid;
            const props = try laid_object(engine, arena, held.props);
            held.laid = .{
                .props = props,
                .table = try engine.table(engine.context, module, state),
            };
            return held.laid.?;
        }

        /// The state alone, as a family's parts read it: one object for the root and every
        /// part, as in the browser.
        noinline fn state_for(held: *@This(), engine: *const Expressions, arena: std.mem.Allocator) Error!Raw {
            if (held.engine != engine) {
                held.laid = null;
                held.state_raw = try laid_object(engine, arena, held.state);
                held.engine = engine;
            }
            return held.state_raw;
        }
    };
}

/// What a slot runs over: its module's table and the props behind its scope.
const Laid = struct {
    props: Raw,
    table: Raw,
};

/// A family root's state as its parts read it on the server: the store it is, the render
/// instance that holds it, and the family the root itself renders inside, so a part reaches
/// the nearest root of its own family past any other family between them.
pub const Family = struct {
    store: []const u8,
    held: *anyopaque,
    state_fn: *const fn (*anyopaque, *const Expressions, std.mem.Allocator) Error!Raw,
    parent: ?*const Family,
};

/// The family a root's render hands down, over its render instance (`held`).
pub fn family_of(store: []const u8, held: anytype, parent: ?*const Family) Family {
    const Root = @TypeOf(held.*);
    const Thunk = struct {
        fn state(context: *anyopaque, engine: *const Expressions, arena: std.mem.Allocator) Error!Raw {
            const instance_held: *Root = @ptrCast(@alignCast(context));
            return instance_held.state_for(engine, arena);
        }
    };
    return .{
        .store = store,
        .held = held,
        .state_fn = &Thunk.state,
        .parent = parent,
    };
}

/// The state of the nearest root of `store` above a part; `initial` (the store's initial
/// state, as a part with no root shares it in the browser) when there is none.
pub noinline fn family_state(
    expressions: ?*const anyopaque,
    arena: std.mem.Allocator,
    family: ?*const Family,
    store: []const u8,
    initial: anytype,
) Error!Value {
    const engine = try engine_of(expressions);
    var current = family;
    while (current) |found| : (current = found.parent) {
        if (std.mem.eql(u8, found.store, store)) return .{
            .held = .{
                .engine = engine,
                .raw = try found.state_fn(found.held, engine, arena),
            },
        };
    }
    return kept(engine, try lay(engine, arena, initial));
}

pub fn instance(state: anytype, props: anytype) Instance(@TypeOf(state), @TypeOf(props)) {
    return .{
        .state = state,
        .props = props,
    };
}

/// A value just laid, as one the engine holds until the render ends.
fn kept(engine: *const Expressions, raw: Raw) Error!Value {
    try engine.keep(engine.context, raw);
    return .{
        .held = .{
            .engine = engine,
            .raw = raw,
        },
    };
}

/// A state or props as an object of the engine's, kept until the render ends: an absent
/// optional is left out, so the expression reads it as `undefined`.
fn laid_object(engine: *const Expressions, arena: std.mem.Allocator, fields: anytype) Error!Raw {
    const object = try engine.make(engine.context, .object);
    {
        errdefer engine.free(engine.context, object);
        try lay_fields(engine, arena, object, fields, .absent_left_out);
    }
    try engine.keep(engine.context, object);
    return object;
}

const Absent = enum { absent_left_out, absent_null };

noinline fn lay_fields(
    engine: *const Expressions,
    arena: std.mem.Allocator,
    object: Raw,
    fields: anytype,
    comptime absent: Absent,
) Error!void {
    const info = @typeInfo(@TypeOf(fields)).@"struct";
    inline for (info.field_names, info.field_types) |name, Field| {
        if (Field == void) continue;
        const value = @field(fields, name);
        const left_out = comptime absent == .absent_left_out and @typeInfo(Field) == .optional;
        if (!left_out or value != null) {
            try engine.set_field(engine.context, object, name, try lay(engine, arena, value));
        }
    }
}

/// A Zig value as the engine's own, as `std.json` would write it: an absent optional is null,
/// an enum its tag, text that is not UTF-8 its bytes, `NaN` the text `nan` (the page hands the
/// browser the same). Markup is `true` when there is some, else null.
noinline fn lay(engine: *const Expressions, arena: std.mem.Allocator, value: anytype) Error!Raw {
    const T = @TypeOf(value);
    const context = engine.context;
    if (T == Value) return switch (value) {
        .undefined, .null => engine.make(context, .null),
        .boolean => |boolean| engine.make(context, .{
            .boolean = boolean,
        }),
        .number => |number| lay(engine, arena, number),
        .string => |text| lay(engine, arena, text),
        .held => |held| {
            std.debug.assert(held.engine == engine);
            return engine.share(context, held.raw);
        },
    };
    switch (@typeInfo(T)) {
        .null => return engine.make(context, .null),
        .optional => return if (value) |present| lay(engine, arena, present) else engine.make(context, .null),
        .bool => return engine.make(context, .{
            .boolean = value,
        }),
        .int, .comptime_int => return engine.make(context, .{
            .number = @floatFromInt(value),
        }),
        .float, .comptime_float => {
            const number: f64 = @floatCast(value);
            return engine.make(context, if (std.math.isNan(number)) .{
                .string = "nan",
            } else .{
                .number = number,
            });
        },
        .@"enum", .enum_literal => return engine.make(context, .{
            .string = @tagName(value),
        }),
        .@"struct" => |info| {
            if (@hasDecl(T, "is_empty")) {
                return engine.make(context, if (value.is_empty(arena, .{})) .null else .{
                    .boolean = true,
                });
            }
            if (info.is_tuple) {
                const list = try engine.make(context, .list);
                errdefer engine.free(context, list);
                inline for (info.field_names, 0..) |name, index| {
                    try engine.set_item(context, list, index, try lay(engine, arena, @field(value, name)));
                }
                return list;
            }
            const object = try engine.make(context, .object);
            errdefer engine.free(context, object);
            try lay_fields(engine, arena, object, value, .absent_null);
            return object;
        },
        .array => |array| return lay_list(engine, arena, @as([]const array.child, &value)),
        .pointer => |pointer| switch (pointer.size) {
            .slice => return lay_list(engine, arena, value),
            .one => switch (@typeInfo(pointer.child)) {
                .array => |array| return lay_list(engine, arena, @as([]const array.child, value)),
                else => return lay(engine, arena, value.*),
            },
            else => @compileError("an expression cannot read a " ++ @typeName(T)),
        },
        else => @compileError("an expression cannot read a " ++ @typeName(T)),
    }
}

noinline fn lay_list(engine: *const Expressions, arena: std.mem.Allocator, items: anytype) Error!Raw {
    const context = engine.context;
    if (@TypeOf(items) == []const u8 or @TypeOf(items) == []u8) {
        if (std.unicode.utf8ValidateSlice(items)) return engine.make(context, .{
            .string = items,
        });
    }
    const list = try engine.make(context, .list);
    errdefer engine.free(context, list);
    for (items, 0..) |item, index| {
        try engine.set_item(context, list, @intCast(index), try lay(engine, arena, item));
    }
    return list;
}

/// An engine for the tests: its values are nodes that count their holds, so one freed twice
/// or never is seen. Its one slot answers the scope's `answer`, or the scope itself.
const TestEngine = struct {
    arena: std.mem.Allocator,
    live: u32 = 0,
    tables: u32 = 0,
    kept: std.ArrayList(Raw) = .empty,
    engine: Expressions = undefined,

    const Node = struct {
        holds: u32 = 1,
        is: union(enum) {
            scalar: Value,
            list: std.ArrayList(Raw),
            object: std.array_hash_map.String(Raw),
        },
        over: ?Raw = null,
    };

    fn start(tested: *TestEngine) *const Expressions {
        tested.engine = .{
            .context = tested,
            .make = make,
            .set_field = set_field,
            .set_item = set_item,
            .share = share,
            .free = free,
            .keep = keep,
            .table = table,
            .run = run,
            .length = length,
            .item = item,
            .field = field,
            .write_json = write_json,
        };
        return &tested.engine;
    }

    fn of_context(context: *anyopaque) *TestEngine {
        return @ptrCast(@alignCast(context));
    }

    fn node(raw: Raw) *Node {
        return @ptrFromInt(@as(usize, @intCast(raw.bits[0])));
    }

    /// Every value freed once the kept ones are: what a render's end does.
    fn finish(tested: *TestEngine) !void {
        for (tested.kept.items) |raw| free(tested, raw);
        try std.testing.expectEqual(@as(u32, 0), tested.live);
    }

    fn make(context: *anyopaque, made: Made) anyerror!Raw {
        const tested = of_context(context);
        const new = try tested.arena.create(Node);
        new.* = .{
            .is = switch (made) {
                .undefined => .{
                    .scalar = .undefined,
                },
                .null => .{
                    .scalar = .null,
                },
                .boolean => |boolean| .{
                    .scalar = .{
                        .boolean = boolean,
                    },
                },
                .number => |number| .{
                    .scalar = .{
                        .number = number,
                    },
                },
                .string => |text| .{
                    .scalar = .{
                        .string = try tested.arena.dupe(u8, text),
                    },
                },
                .list => .{
                    .list = .empty,
                },
                .object, .object_over => .{
                    .object = .empty,
                },
            },
            .over = if (made == .object_over) share(context, made.object_over) else null,
        };
        tested.live += 1;
        return .{
            .bits = .{ @intFromPtr(new), 0 },
        };
    }

    fn set_field(context: *anyopaque, object: Raw, name: [:0]const u8, value: Raw) anyerror!void {
        try node(object).is.object.put(of_context(context).arena, name, value);
    }

    fn set_item(context: *anyopaque, list: Raw, index: u32, value: Raw) anyerror!void {
        std.debug.assert(node(list).is.list.items.len == index);
        try node(list).is.list.append(of_context(context).arena, value);
    }

    fn share(_: *anyopaque, value: Raw) Raw {
        node(value).holds += 1;
        return value;
    }

    fn free(context: *anyopaque, value: Raw) void {
        const freed = node(value);
        std.debug.assert(freed.holds > 0);
        freed.holds -= 1;
        if (freed.holds > 0) return;
        of_context(context).live -= 1;
        if (freed.over) |over| free(context, over);
        switch (freed.is) {
            .scalar => {},
            .list => |list| for (list.items) |inner| free(context, inner),
            .object => |object| for (object.values()) |inner| free(context, inner),
        }
    }

    fn keep(context: *anyopaque, value: Raw) anyerror!void {
        const tested = of_context(context);
        try tested.kept.append(tested.arena, value);
    }

    fn table(context: *anyopaque, _: []const u8, state: Raw) anyerror!Raw {
        of_context(context).tables += 1;
        try keep(context, share(context, state));
        return state;
    }

    fn run(context: *anyopaque, _: std.mem.Allocator, state: Raw, _: []const u8, slot: [:0]const u8, scope: Raw) anyerror!Value {
        var from: ?Raw = if (std.mem.eql(u8, slot, "state")) state else scope;
        if (std.mem.eql(u8, slot, "scope") or std.mem.eql(u8, slot, "state")) return read_raw(context, from.?);
        while (from) |object| : (from = node(object).over) {
            if (node(object).is.object.get(slot)) |found| return read_raw(context, found);
        }
        return .undefined;
    }

    fn read_raw(context: *anyopaque, raw: Raw) anyerror!Value {
        if (node(raw).is == .scalar) return node(raw).is.scalar;
        const tested = of_context(context);
        try keep(context, share(context, raw));
        return .{
            .held = .{
                .engine = &tested.engine,
                .raw = raw,
            },
        };
    }

    fn length(_: *anyopaque, value: Raw) anyerror!?u32 {
        return if (node(value).is == .list) @intCast(node(value).is.list.items.len) else null;
    }

    fn item(context: *anyopaque, _: std.mem.Allocator, list: Raw, index: u32) anyerror!Value {
        return read_raw(context, node(list).is.list.items[index]);
    }

    fn field(context: *anyopaque, _: std.mem.Allocator, object: Raw, name: [:0]const u8) anyerror!Value {
        if (node(object).is != .object) return .undefined;
        return read_raw(context, node(object).is.object.get(name) orelse return .undefined);
    }

    fn write_json(context: *anyopaque, value: Raw, w: *std.Io.Writer, escape: Escape) anyerror!void {
        switch (node(value).is) {
            .scalar => |scalar| try escape(w, try json_text(of_context(context).arena, scalar)),
            .list => |list| {
                try w.writeByte('[');
                for (list.items, 0..) |inner, index| {
                    if (index > 0) try w.writeByte(',');
                    try write_json(context, inner, w, escape);
                }
                try w.writeByte(']');
            },
            .object => |object| {
                try w.writeByte('{');
                for (object.keys(), object.values(), 0..) |name, inner, index| {
                    if (index > 0) try w.writeByte(',');
                    try w.print("\"{s}\":", .{name});
                    try write_json(context, inner, w, escape);
                }
                try w.writeByte('}');
            },
        }
    }
};

/// `fields` as the scope of a call, read back as JSON.
fn test_scope(tested: *TestEngine, engine: *const Expressions, fields: anytype) ![]const u8 {
    const scope = try evaluate(engine, tested.arena, "View", "scope", instance(.{}, .{}), fields);
    return json_text(tested.arena, scope);
}

test "a scope is laid as std.json would write it, an absent optional left out" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var tested: TestEngine = .{
        .arena = arena.allocator(),
    };
    const engine = tested.start();
    const Size = enum { sm, lg };
    const Row = struct {
        id: []const u8,
        note: ?[]const u8 = null,
        size: Size = .lg,
    };
    try std.testing.expectEqualStrings("{\"size\":\"sm\",\"open\":true}", try test_scope(&tested, engine, .{
        .tone = @as(?[]const u8, null),
        .size = "sm",
        .open = true,
    }));
    try std.testing.expectEqualStrings(
        "{\"rows\":[{\"id\":\"a\",\"note\":null,\"size\":\"lg\"}],\"count\":3,\"share\":2.5,\"big\":9007199254740992}",
        try test_scope(&tested, engine, .{
            .rows = @as([]const Row, &.{.{
                .id = "a",
            }}),
            .count = @as(u32, 3),
            .share = @as(f64, 2.5),
            .big = @as(i64, 9007199254740993),
        }),
    );
    // Text that is not UTF-8 is its bytes, and a number that is none the text `nan`.
    try std.testing.expectEqualStrings("{\"name\":[65,255],\"gone\":\"nan\"}", try test_scope(&tested, engine, .{
        .name = @as([]const u8, "A\xff"),
        .gone = std.math.nan(f64),
    }));
    // A module's constants, its empty list and object told apart.
    try std.testing.expectEqualStrings("{\"items\":[],\"map\":{},\"sizes\":[\"a\",1],\"none\":null}", try test_scope(&tested, engine, .{
        .items = no_items,
        .map = no_fields,
        .sizes = .{ "a", @as(f64, 1) },
        .none = null_value,
    }));
    try tested.finish();
}

test "an answer goes back into a scope as it is, undefined as null" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tested: TestEngine = .{
        .arena = a,
    };
    const engine = tested.start();
    const answered = try evaluate(engine, a, "View", "rows", instance(.{}, .{
        .rows = @as([]const u32, &.{1}),
    }), .{});
    try std.testing.expectEqualStrings("{\"id\":\"a\\\"b\",\"rows\":[1],\"gone\":null}", try test_scope(&tested, engine, .{
        .id = Value{
            .string = "a\"b",
        },
        .rows = answered,
        .gone = @as(Value, .undefined),
    }));
    try std.testing.expectError(error.NoExpressions, evaluate(null, a, "View", "rows", instance(.{}, .{}), .{}));
    try tested.finish();
}

test "an instance is laid once, its props behind every scope and its state its parts' own" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tested: TestEngine = .{
        .arena = a,
    };
    const engine = tested.start();
    var held = instance(.{
        .open = true,
    }, .{
        .label = "Save",
    });
    const root = family_of("menu", &held, null);
    const other = family_of("other", &held, &root);
    const part = try family_state(engine, a, &other, "menu", no_fields);
    try std.testing.expectEqualStrings("Save", (try evaluate(engine, a, "View", "label", &held, .{})).string);
    try std.testing.expectEqualStrings("Own", (try evaluate(engine, a, "View", "label", &held, .{
        .label = "Own",
    })).string);
    const state = try evaluate(engine, a, "View", "state", &held, .{});
    try std.testing.expectEqual(state.held.raw, part.held.raw);
    try std.testing.expectEqual(@as(u32, 1), tested.tables);
    // No root of the family above the part: the store's initial state.
    const alone = try family_state(engine, a, null, "menu", .{
        .open = false,
    });
    try std.testing.expectEqualStrings("{\"open\":false}", try json_text(a, alone));
    try tested.finish();
}

test "a value writes as an attribute, a text, a class list and a typed prop" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tested: TestEngine = .{
        .arena = a,
    };
    const engine = tested.start();
    var out: std.Io.Writer.Allocating = .init(a);
    try write_attribute(&out.writer, "disabled", .{
        .boolean = true,
    }, as_it_is);
    try write_attribute(&out.writer, "aria-busy", .{
        .boolean = false,
    }, as_it_is);
    try write_attribute(&out.writer, "hidden", .{
        .boolean = false,
    }, as_it_is);
    try write_attribute(&out.writer, "href", .undefined, as_it_is);
    try write_attribute(&out.writer, "title", .{
        .string = "x",
    }, as_it_is);
    try write_attribute(&out.writer, "data-sizes", try of(engine, a, @as([]const u32, &.{ 1, 2 })), as_it_is);
    try std.testing.expectEqualStrings(" disabled aria-busy=\"false\" title=\"x\" data-sizes=\"[1,2]\"", out.written());
    out.clearRetainingCapacity();
    try write_text(&out.writer, .{
        .number = 3,
    }, as_it_is);
    try write_text(&out.writer, .{
        .boolean = true,
    }, as_it_is);
    try std.testing.expectEqualStrings("3", out.written());
    const layers = try of(engine, a, .{ "a", "", false, "b", .{"c"} });
    try std.testing.expectEqualStrings("a b", try classes(a, layers));
    try std.testing.expect(truthy(layers));
    const Size = enum { sm, lg };
    try std.testing.expectEqual(Size.lg, try into(Size, a, .{
        .string = "lg",
    }));
    try std.testing.expectEqual(@as(?Size, null), try into(?Size, a, .undefined));
    try tested.finish();
}

test "a typed prop is read off the engine as strictly as a document" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tested: TestEngine = .{
        .arena = a,
    };
    const engine = tested.start();
    const Row = struct {
        id: []const u8,
        size: ?f64 = 4,
        tags: []const []const u8 = &.{},
        rows: []const @This() = &.{},
    };
    const read_rows = try into([]const Row, a, try of(engine, a, .{
        .{
            .id = "a",
            .extra = 1,
            .tags = .{ "x", "y" },
            .rows = .{.{
                .id = "b",
            }},
        },
        .{
            .id = @as([]const u8, "A\xff"),
            .size = null_value,
        },
    }));
    try std.testing.expectEqualStrings("a", read_rows[0].id);
    try std.testing.expectEqual(@as(?f64, 4), read_rows[0].size);
    try std.testing.expectEqualStrings("y", read_rows[0].tags[1]);
    try std.testing.expectEqualStrings("b", read_rows[0].rows[0].id);
    // Text that went in as its bytes comes back the text it was.
    try std.testing.expectEqualStrings("A\xff", read_rows[1].id);
    try std.testing.expectEqual(@as(?f64, null), read_rows[1].size);
    try std.testing.expectError(error.MissingField, into([]const Row, a, try of(engine, a, .{.{
        .size = 1,
    }})));
    try std.testing.expectError(error.UnexpectedToken, into([]const Row, a, try of(engine, a, .{
        .id = "a",
    })));
    try std.testing.expectError(error.UnexpectedToken, into([]const Row, a, .undefined));
    try std.testing.expectError(error.Overflow, read([]const u8, a, try of(engine, a, .{300}), 0));
    try tested.finish();
}

test "a list's rows and their fields read as JavaScript reads them" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tested: TestEngine = .{
        .arena = a,
    };
    const engine = tested.start();
    const list = try rows(a, try of(engine, a, .{
        .{
            .src = "/a",
            .n = 2,
        },
        "x",
    }));
    try std.testing.expectEqual(@as(usize, 2), list.len);
    try std.testing.expectEqualStrings("/a", (try member(a, list[0], "src")).string);
    try std.testing.expectEqual(@as(f64, 2), (try member(a, list[0], "n")).number);
    try std.testing.expect((try member(a, list[0], "gone")) == .undefined);
    try std.testing.expect((try member(a, list[1], "src")) == .undefined);
    try std.testing.expectEqualStrings("\"x\"", try json_text(a, list[1]));
    try std.testing.expectEqual(@as(usize, 0), (try rows(a, .undefined)).len);
    try std.testing.expectEqual(@as(usize, 0), (try rows(a, list[0])).len);
    try tested.finish();
}
