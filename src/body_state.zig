//! A component's own values: `const runs = Publr.state(0)` in its body (or `state(0)` with
//! `const { state } = Publr;`), read and written as `runs.value`. Each instance has its own.
//! The browser's DOM target runs the call as written; for the server and the site's
//! islands the values of one component become one store of the instance's own (a local
//! `Publr.reactive` in the body, which the targets already keep per instance): the
//! declarations become `const own = Publr.reactive({ runs: 0 })` and each `runs.value`
//! becomes `own.runs`.

const std = @import("std");
const Allocator = std.mem.Allocator;
const ast = @import("ast.zig");
const Node = ast.Node;
const err = @import("err.zig");
const util = @import("util.zig");

const Error = err.Error;

const Edit = struct {
    start: u32,
    end: u32,
    text: []const u8,
};

const Value = struct {
    name: []const u8,
    initial: []const u8,
};

/// The module's code with every component's `Publr.state` values lowered to a store of
/// the instance's own; null when no component declares one.
pub fn lower(a: Allocator, program: *Node, code: []const u8) Error!?[]const u8 {
    const state_local = destructured(program, "state");
    const reactive_local = destructured(program, "reactive");
    var edits: std.ArrayList(Edit) = .empty;

    for (program.statements) |statement| {
        const declaration = (if (statement.type == .ExportNamedDeclaration) statement.declaration else statement) orelse continue;
        if (declaration.type != .FunctionDeclaration) continue;
        const body = declaration.body orelse continue;

        var values: std.ArrayList(Value) = .empty;
        var declared: std.ArrayList(*Node) = .empty;
        var has_reactive = false;
        for (body.statements) |item| {
            if (item.type != .VariableDeclaration) continue;
            var states: usize = 0;
            for (item.declarations) |d| {
                const init = d.init orelse continue;
                if (isCall(init, "reactive", reactive_local)) has_reactive = true;
                if (!isCall(init, "state", state_local)) continue;
                if (d.id.?.type != .Identifier) return err.failMsg("pjsx: `Publr.state(…)` is kept under one name: `const runs = Publr.state(0)`");
                if (init.arguments.len > 1) return err.failMsg("pjsx: `Publr.state(…)` takes the first value only");
                states += 1;
                try values.append(a, .{
                    .name = d.id.?.name,
                    .initial = if (init.arguments.len == 1) code[init.arguments[0].start..init.arguments[0].end] else "undefined",
                });
            }
            if (states == 0) continue;
            if (states != item.declarations.len) return err.failMsg("pjsx: declare `Publr.state(…)` values on their own, not beside other names");
            try declared.append(a, item);
        }
        if (values.items.len == 0) continue;
        if (has_reactive) return err.failMsg("pjsx: a component keeps its own values with `Publr.state(…)` or with one `Publr.reactive({…})` in its body, not both");

        const own = try freeName(a, code, "own");
        var fields: std.ArrayList(u8) = .empty;
        for (values.items, 0..) |value, index| {
            if (index > 0) try fields.appendSlice(a, ", ");
            try fields.appendSlice(a, try std.fmt.allocPrint(a, "{s}: {s}", .{ value.name, value.initial }));
        }
        for (declared.items, 0..) |item, index| try edits.append(a, .{
            .start = item.start,
            .end = item.end,
            .text = if (index == 0) try std.fmt.allocPrint(a, "const {s} = Publr.reactive({{ {s} }});", .{ own, fields.items }) else "",
        });

        var names = util.StringSet.init(a);
        for (values.items) |value| try names.put(value.name, {});
        const Walk = struct {
            a: Allocator,
            names: *const util.StringSet,
            store: []const u8,
            skip: []const *Node,
            edits: *std.ArrayList(Edit),

            fn node(self: @This(), n: *Node) Error!void {
                for (self.skip) |item| if (item == n) return;
                switch (n.type) {
                    .Identifier => if (self.names.has(n.name)) {
                        return err.fail("pjsx: `{s}` is a component's own value: read and write it as `{s}.value`", .{ n.name, n.name });
                    },
                    .MemberExpression => {
                        const object = n.object.?;
                        if (!n.computed and object.type == .Identifier and self.names.has(object.name) and n.property.?.isIdentifier("value")) {
                            return self.edits.append(self.a, .{
                                .start = n.start,
                                .end = n.end,
                                .text = try std.fmt.allocPrint(self.a, "{s}.{s}", .{ self.store, object.name }),
                            });
                        }
                        try self.node(object);
                        if (n.computed) try self.node(n.property.?);
                        return;
                    },
                    .Property => {
                        if (n.computed) if (n.key) |key| try self.node(key);
                        if (n.value_node) |value| try self.node(value);
                        return;
                    },
                    else => {},
                }
                for (ast.childFields(n.type)) |field| {
                    if (field[1]) {
                        for (ast.getList(n, field[0])) |child| if (child) |next| try self.node(next);
                    } else if (ast.getSingle(n, field[0])) |child| try self.node(child);
                }
            }
        };
        try (Walk{
            .a = a,
            .names = &names,
            .store = own,
            .skip = declared.items,
            .edits = &edits,
        }).node(body);
    }

    if (edits.items.len == 0) return null;
    std.mem.sort(Edit, edits.items, {}, struct {
        fn less(_: void, left: Edit, right: Edit) bool {
            return left.start < right.start;
        }
    }.less);
    var out: std.ArrayList(u8) = .empty;
    var at: u32 = 0;
    for (edits.items) |edit| {
        try out.appendSlice(a, code[at..edit.start]);
        try out.appendSlice(a, edit.text);
        at = edit.end;
    }
    try out.appendSlice(a, code[at..]);
    return try out.toOwnedSlice(a);
}

/// `Publr.name(…)`, or `local(…)` where `const { name: local } = Publr;`.
pub fn isCall(node: *Node, name: []const u8, local: ?[]const u8) bool {
    var call = node;
    while (call.type == .TSAsExpression or call.type == .TSNonNullExpression or call.type == .TSSatisfiesExpression or call.type == .ParenthesizedExpression) call = call.expression.?;
    if (call.type != .CallExpression) return false;
    const callee = call.callee.?;
    if (callee.type == .Identifier) return if (local) |bound| util.eql(callee.name, bound) else false;
    return callee.type == .MemberExpression and !callee.computed and
        callee.object.?.isIdentifier("Publr") and callee.property.?.isIdentifier(name);
}

/// The local name `const { <name> } = Publr;` (or `{ <name>: local }`) binds at the
/// module's top level, if any.
pub fn destructured(program: *Node, name: []const u8) ?[]const u8 {
    for (program.statements) |statement| {
        const declaration = (if (statement.type == .ExportNamedDeclaration) statement.declaration else statement) orelse continue;
        if (declaration.type != .VariableDeclaration) continue;
        for (declaration.declarations) |d| {
            const init = d.init orelse continue;
            if (!init.isIdentifier("Publr") or d.id.?.type != .ObjectPattern) continue;
            for (d.id.?.properties) |property| {
                if (property.type != .Property or property.computed) continue;
                const key = property.key orelse continue;
                if (!key.isIdentifier(name)) continue;
                const value = property.value_node orelse continue;
                if (value.type == .Identifier) return value.name;
            }
        }
    }
    return null;
}

/// `base`, or `base` and a number, whichever the code does not spell anywhere.
fn freeName(a: Allocator, code: []const u8, base: []const u8) Error![]const u8 {
    var candidate = base;
    var n: usize = 2;
    while (spells(code, candidate)) : (n += 1) candidate = try std.fmt.allocPrint(a, "{s}{d}", .{ base, n });
    return candidate;
}

fn spells(code: []const u8, name: []const u8) bool {
    var at: usize = 0;
    while (std.mem.indexOfPos(u8, code, at, name)) |found| {
        const before = found == 0 or !isWord(code[found - 1]);
        const after = found + name.len >= code.len or !isWord(code[found + name.len]);
        if (before and after) return true;
        at = found + 1;
    }
    return false;
}

fn isWord(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_' or c == '$';
}

/// An inline handler on an element (`onClick={() => { runs.value += 1; }}`) of a component
/// that keeps state, given a name so the site's store runs it as one of its actions: in
/// the body when the component keeps its own values, at the module's top level (exported,
/// as the module's actions are) when the module's state is its top-level one and the
/// handler reads nothing of the component's. Handlers inside a list's rows, and a call
/// with arguments (`() => remove(id)`), stay as they are. Null when none moves.
pub fn hoistHandlers(a: Allocator, program: *Node, code: []const u8) Error!?[]const u8 {
    const reactive_local = destructured(program, "reactive");
    const context_local = destructured(program, "context");
    var module_store = false;
    for (program.statements) |statement| {
        const declaration = (if (statement.type == .ExportNamedDeclaration) statement.declaration else statement) orelse continue;
        if (declaration.type != .VariableDeclaration) continue;
        for (declaration.declarations) |d| if (d.init) |init| {
            if (isCall(init, "reactive", reactive_local) or isCall(init, "context", context_local)) module_store = true;
        };
    }

    var edits: std.ArrayList(Edit) = .empty;
    var taken: std.ArrayList([]const u8) = .empty;
    for (program.statements) |statement| {
        const declaration = (if (statement.type == .ExportNamedDeclaration) statement.declaration else statement) orelse continue;
        if (declaration.type != .FunctionDeclaration) continue;
        const body = declaration.body orelse continue;
        const name = (declaration.id orelse continue).name;
        if (name.len == 0 or !std.ascii.isUpper(name[0])) continue;

        var own_store = false;
        var locals = util.StringSet.init(a);
        for (declaration.params) |param| try patternNames(param, &locals);
        for (body.statements) |item| {
            if (item.type == .FunctionDeclaration) if (item.id) |id| try locals.put(id.name, {});
            if (item.type != .VariableDeclaration) continue;
            for (item.declarations) |d| {
                try patternNames(d.id.?, &locals);
                if (d.init) |init| if (isCall(init, "reactive", reactive_local)) {
                    own_store = true;
                };
            }
        }
        if (!own_store and !module_store) continue;

        var handlers: std.ArrayList(*Node) = .empty;
        try collectHandlers(a, body, 0, &handlers);
        var hoisted: std.ArrayList(u8) = .empty;
        for (handlers.items) |handler| {
            if (!own_store and try mentions(handler, &locals)) continue;
            const event = handler.name_node.?.name;
            var named = try freeName(a, code, event);
            var again: usize = 2;
            while (util.containsString(taken.items, named)) : (again += 1) named = try freeName(a, code, try std.fmt.allocPrint(a, "{s}{d}", .{ event, again }));
            try taken.append(a, named);
            const function = handler.value_node.?.expression.?;
            try edits.append(a, .{
                .start = function.start,
                .end = function.end,
                .text = named,
            });
            const text = code[function.start..function.end];
            if (own_store) {
                try hoisted.appendSlice(a, try std.fmt.allocPrint(a, "\n  const {s} = {s};", .{ named, text }));
            } else {
                try edits.append(a, .{
                    .start = statement.start,
                    .end = statement.start,
                    .text = try std.fmt.allocPrint(a, "export const {s} = {s};\n", .{ named, text }),
                });
            }
        }
        if (hoisted.items.len > 0) try edits.append(a, .{
            .start = body.start + 1,
            .end = body.start + 1,
            .text = hoisted.items,
        });
    }

    if (edits.items.len == 0) return null;
    std.mem.sort(Edit, edits.items, {}, struct {
        fn less(_: void, left: Edit, right: Edit) bool {
            return left.start < right.start;
        }
    }.less);
    var out: std.ArrayList(u8) = .empty;
    var at: u32 = 0;
    for (edits.items) |edit| {
        try out.appendSlice(a, code[at..edit.start]);
        try out.appendSlice(a, edit.text);
        at = edit.end;
    }
    try out.appendSlice(a, code[at..]);
    return try out.toOwnedSlice(a);
}

/// Event attributes on elements whose value is a function written in place, outside any
/// function nested in the component (a list's row).
pub fn collectHandlers(a: Allocator, n: *Node, depth: usize, into: *std.ArrayList(*Node)) Error!void {
    if (n.type == .JSXAttribute) {
        const name = n.name_node orelse return;
        const value = n.value_node orelse return;
        if (depth == 0 and name.type == .JSXIdentifier and util.isEventProp(name.name) and value.type == .JSXExpressionContainer) {
            const expression = value.expression.?;
            if ((expression.type == .ArrowFunctionExpression or expression.type == .FunctionExpression) and @import("analyze.zig").arrowCall(expression) == null) {
                try into.append(a, n);
                return;
            }
        }
    }
    if (n.type == .JSXOpeningElement) {
        // A component's handler prop is its own to call: only elements' handlers move.
        const element = n.name_node orelse return;
        if (element.type != .JSXIdentifier or element.name.len == 0 or !std.ascii.isLower(element.name[0])) {
            for (n.attributes) |attribute| try collectNested(a, attribute, depth, into);
            return;
        }
    }
    const nested = depth + @intFromBool(n.isFunction());
    for (ast.childFields(n.type)) |field| {
        if (field[1]) {
            for (ast.getList(n, field[0])) |child| if (child) |next| try collectHandlers(a, next, nested, into);
        } else if (ast.getSingle(n, field[0])) |child| try collectHandlers(a, child, nested, into);
    }
}

/// A component's attribute: only the elements inside its value are looked at.
fn collectNested(a: Allocator, attribute: *Node, depth: usize, into: *std.ArrayList(*Node)) Error!void {
    const value = attribute.value_node orelse return;
    if (value.type == .JSXExpressionContainer and value.expression != null and value.expression.?.isFunction()) return;
    try collectHandlers(a, value, depth, into);
}

/// Whether `n` reads any of `names` (a member's or a key's name is not a read).
fn mentions(n: *Node, names: *const util.StringSet) Error!bool {
    switch (n.type) {
        .Identifier => return names.has(n.name),
        .MemberExpression => {
            if (try mentions(n.object.?, names)) return true;
            return n.computed and try mentions(n.property.?, names);
        },
        .Property => {
            if (n.computed) if (n.key) |key| if (try mentions(key, names)) return true;
            return if (n.value_node) |value| try mentions(value, names) else false;
        },
        else => {},
    }
    for (ast.childFields(n.type)) |field| {
        if (field[1]) {
            for (ast.getList(n, field[0])) |child| if (child) |next| if (try mentions(next, names)) return true;
        } else if (ast.getSingle(n, field[0])) |child| if (try mentions(child, names)) return true;
    }
    return false;
}

pub fn patternNames(pattern: *Node, into: *util.StringSet) Error!void {
    switch (pattern.type) {
        .Identifier => try into.put(pattern.name, {}),
        .ObjectPattern => for (pattern.properties) |p| try patternNames(if (p.type == .RestElement) p.argument.? else p.value_node.?, into),
        .ArrayPattern => for (pattern.elements) |e| if (e) |item| try patternNames(item, into),
        .AssignmentPattern => try patternNames(pattern.left.?, into),
        .RestElement => try patternNames(pattern.argument.?, into),
        else => {},
    }
}
