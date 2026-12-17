//! Contexts: a compound component's root keeps its values and hands them to the parts drawn
//! inside it.
//!
//! ```
//! // Dropdown.ptsx
//! const { state, context } = Publr;
//! export const DropdownContext = context<{ open: State<boolean> }>();
//! export function Dropdown({ children }) {
//!   const open = state(false);
//!   return <DropdownContext value={{ open }}>{children}</DropdownContext>;
//! }
//! // DropdownTrigger.ptsx
//! import { DropdownContext } from "./Dropdown.ptsx";
//! export function DropdownTrigger({ children }) {
//!   const { open } = DropdownContext.use();
//!   return <button onClick={() => { open.value = !open.value; }}>{children}</button>;
//! }
//! ```
//!
//! The browser's DOM target runs this as written (`Publr.context` is a provider component
//! with `use()`). For the server and a site's islands the context becomes a store for each
//! root: the root's `Publr.state` values are its fields (`Publr.context({ open: false })` at
//! the module's top level, seeded in the body from what reads the props), what the root
//! keeps beside them (refs, functions, `let`s, effects) moves to the module's top level,
//! one set per root as the store's, and what it provides is exported. A part's `use()`
//! goes: `open.value` reads the context's state (`DropdownContext.open`), a function or a
//! ref is imported from the root's module. The browser finds the nearest root around a
//! part; the server renders a part with its nearest root's values.

const std = @import("std");
const Allocator = std.mem.Allocator;
const ast = @import("ast.zig");
const Node = ast.Node;
const err = @import("err.zig");
const util = @import("util.zig");
const body_state = @import("body_state.zig");

const Error = err.Error;

const Edit = struct {
    start: u32,
    end: u32,
    text: []const u8,
};

const Declared = struct {
    name: []const u8,
    declarator: *Node,
    call: *Node,
};

/// The module's code with its contexts lowered for the server and a site's islands; null
/// when it declares and uses none.
pub fn lower(a: Allocator, program: *Node, code: []const u8) Error!?[]const u8 {
    const context_local = body_state.destructured(program, "context");
    var edits: std.ArrayList(Edit) = .empty;

    // The contexts the module declares: at its top level, with no value of their own.
    var declared: std.ArrayList(Declared) = .empty;
    for (program.statements) |statement| {
        const declaration = (if (statement.type == .ExportNamedDeclaration) statement.declaration else statement) orelse continue;
        if (declaration.type != .VariableDeclaration) continue;
        for (declaration.declarations) |d| {
            const init = d.init orelse continue;
            if (!body_state.isCall(init, "context", context_local)) continue;
            const call = unwrap(init);
            const id = d.id.?;
            if (id.type != .Identifier) return err.failMsg("pjsx: a context is kept under one name: `export const MenuContext = Publr.context<…>()`");
            if (call.arguments.len > 0) return err.fail("pjsx: `Publr.context()` takes no value: the root provides it, `<{s} value={{{{ … }}}}>`, from what it keeps in its body", .{id.name});
            try declared.append(a, .{
                .name = id.name,
                .declarator = d,
                .call = call,
            });
        }
    }
    if (declared.items.len > 1) return err.failMsg("pjsx: a module declares one context, provided by its component");
    // Anywhere else, a context call is refused: it is made once, at the module's top level.
    {
        const Find = struct {
            local: ?[]const u8,
            known: []const Declared,
            fn visit(self: @This(), n: *Node) anyerror!void {
                if (!body_state.isCall(n, "context", self.local)) return;
                for (self.known) |item| if (item.call == unwrap(n)) return;
                return err.failMsg("pjsx: a context is declared at the module's top level, `export const MenuContext = Publr.context<…>()`, and provided by the module's component");
            }
        };
        ast.walk(program, Find{
            .local = context_local,
            .known = declared.items,
        }, Find.visit) catch |e| return @as(Error, @errorCast(e));
    }

    if (declared.items.len == 1) try lowerRoot(a, program, code, declared.items[0], &edits);
    try lowerParts(a, program, &edits);

    if (edits.items.len == 0) return null;
    return try apply(a, code, edits.items);
}

// ── The root ────────────────────────────────────────────────────────────────

fn lowerRoot(a: Allocator, program: *Node, code: []const u8, context: Declared, edits: *std.ArrayList(Edit)) Error!void {
    const state_local = body_state.destructured(program, "state");
    const name = context.name;

    // The component that provides it, and where.
    var root_statement: ?*Node = null;
    var root: ?*Node = null;
    var provider: ?*Node = null;
    for (program.statements) |statement| {
        const declaration = (if (statement.type == .ExportNamedDeclaration) statement.declaration else statement) orelse continue;
        if (declaration.type != .FunctionDeclaration) continue;
        const body = declaration.body orelse continue;
        var found: std.ArrayList(*Node) = .empty;
        try providers(a, body, name, &found);
        if (found.items.len == 0) continue;
        if (found.items.len > 1 or root != null) return err.fail("pjsx: `<{s}>` is drawn once, by the root that keeps its values", .{name});
        root_statement = statement;
        root = declaration;
        provider = found.items[0];
    }
    const fn_node = root orelse return err.fail("pjsx: the module's component provides `{s}`: `<{s} value={{{{ … }}}}>…</{s}>` in its markup", .{ name, name, name });
    const opening = provider.?.opening_element.?;
    const body = fn_node.body.?;

    // What it provides: `{ open, toggle }`, each a name the root keeps.
    var provided: std.ArrayList([]const u8) = .empty;
    for (opening.attributes) |attribute| {
        if (attribute.type != .JSXAttribute or !jsxNamed(attribute.name_node.?, "value")) {
            return err.fail("pjsx: `<{s}>` takes one attribute, `value`", .{name});
        }
        const container = attribute.value_node orelse return err.fail("pjsx: `<{s} value={{{{ … }}}}>` names what the root keeps", .{name});
        const object = if (container.type == .JSXExpressionContainer) unwrap(container.expression.?) else container;
        if (object.type != .ObjectExpression) return err.fail("pjsx: `<{s} value={{{{ open, toggle }}}}>` lists what the root keeps, by name", .{name});
        for (object.properties) |property| {
            if (property.type != .Property or property.computed) return err.fail("pjsx: `<{s} value={{{{ open, toggle }}}}>` lists what the root keeps, by name", .{name});
            const key = property.key.?;
            const value = property.value_node.?;
            if (key.type != .Identifier or value.type != .Identifier or !util.eql(key.name, value.name)) {
                return err.fail("pjsx: `<{s} value>` gives each value under the name the root keeps it by: `{{ {s} }}`", .{ name, if (value.type == .Identifier) value.name else "open" });
            }
            try provided.append(a, key.name);
        }
    }

    // The props, and the module's own names, which what moves to the top level must not take.
    var props = util.StringSet.init(a);
    for (fn_node.params) |param| try body_state.patternNames(param, &props);
    var module_names = util.StringSet.init(a);
    for (program.statements) |statement| {
        if (statement == root_statement) continue;
        try statementNames(statement, &module_names);
    }

    // The root's values, and what it keeps beside them.
    const State = struct {
        name: []const u8,
        initial: ?*Node,
        statement: *Node,
    };
    var states: std.ArrayList(State) = .empty;
    var candidates: std.ArrayList(*Node) = .empty;
    for (body.statements) |statement| {
        if (statement.type == .VariableDeclaration) {
            var count: usize = 0;
            for (statement.declarations) |d| {
                const init = d.init orelse continue;
                if (!body_state.isCall(init, "state", state_local)) continue;
                const call = unwrap(init);
                if (d.id.?.type != .Identifier) return err.failMsg("pjsx: `Publr.state(…)` is kept under one name: `const open = Publr.state(false)`");
                count += 1;
                try states.append(a, .{
                    .name = d.id.?.name,
                    .initial = if (call.arguments.len > 0) call.arguments[0] else null,
                    .statement = statement,
                });
            }
            if (count > 0) {
                if (count != statement.declarations.len) return err.failMsg("pjsx: declare `Publr.state(…)` values on their own, not beside other names");
                continue;
            }
            try candidates.append(a, statement);
        } else if (statement.type == .FunctionDeclaration) {
            try candidates.append(a, statement);
        } else if (statement.type == .ExpressionStatement and isPublr(statement.expression.?, "effect")) {
            try candidates.append(a, statement);
        }
    }

    // What reads the props stays in the body, with what reads that.
    var staying = util.StringSet.init(a);
    var stays = NodeSet{};
    var changed = true;
    while (changed) {
        changed = false;
        for (candidates.items) |statement| {
            if (stays.contains(statement)) continue;
            if (!try readsAny(a, statement, &props) and !try readsAny(a, statement, &staying)) continue;
            try stays.add(a, statement);
            try statementNames(statement, &staying);
            changed = true;
        }
    }

    var state_names = util.StringSet.init(a);
    for (states.items) |item| try state_names.put(item.name, {});
    var moved = util.StringSet.init(a);
    for (candidates.items) |statement| if (!stays.contains(statement)) try statementNames(statement, &moved);
    for (moved.keys()) |moved_name| if (module_names.has(moved_name) or props.has(moved_name)) {
        return err.fail("pjsx: `{s}`, kept by the root of `{s}`, has the name of one at the module's top level or of a prop: name it apart", .{ moved_name, name });
    };
    for (state_names.keys()) |state_name| if (module_names.has(state_name)) {
        return err.fail("pjsx: `{s}`, kept by the root of `{s}`, has the name of one at the module's top level: name it apart", .{ state_name, name });
    };
    for (provided.items) |item| {
        if (state_names.has(item)) continue;
        if (!moved.has(item)) return err.fail("pjsx: `{s}` provides `{s}`, which reads the root's props (or what does): on a site what a context provides is kept apart from them, as the root's state, refs and functions", .{ name, item });
        const kind = kindOf(body, item) orelse return err.fail("pjsx: `{s}` provides `{s}`: provide the root's state, refs and functions", .{ name, item });
        if (kind == .other) return err.fail("pjsx: `{s}` provides `{s}`: provide the root's state (`Publr.state`), refs (`Publr.ref()`) and functions", .{ name, item });
    }

    // `open.value` reads the context's field.
    var value_edits: std.ArrayList(Edit) = .empty;
    var skip: std.ArrayList(*Node) = .empty;
    try skip.append(a, opening);
    for (states.items) |item| for (item.statement.declarations) |d| try skip.append(a, d.id.?);
    try (ValueWalk{
        .a = a,
        .names = &state_names,
        .context = name,
        .skip = skip.items,
        .edits = &value_edits,
    }).node(body);

    // The context's fields, with each value's first one; one that reads anything is seeded.
    var fields: std.ArrayList(u8) = .empty;
    for (states.items, 0..) |item, index| {
        if (index > 0) try fields.appendSlice(a, ", ");
        const initial = item.initial;
        const literal = if (initial) |value| isLiteral(value) else true;
        try fields.appendSlice(a, try std.fmt.allocPrint(a, "{s}: {s}", .{ item.name, if (initial != null and literal) code[initial.?.start..initial.?.end] else "undefined" }));
    }
    try edits.append(a, .{
        .start = context.call.start,
        .end = context.call.end,
        .text = try std.fmt.allocPrint(a, "Publr.context({{ {s} }})", .{fields.items}),
    });
    var seeded = NodeSet{};
    for (states.items) |item| {
        const first = !seeded.contains(item.statement);
        try seeded.add(a, item.statement);
        var seed: []const u8 = "";
        if (item.initial) |initial| if (!isLiteral(initial)) {
            seed = try std.fmt.allocPrint(a, "{s}.{s} = {s};", .{ name, item.name, try within(a, code, value_edits.items, initial.start, initial.end) });
        };
        if (first) {
            try edits.append(a, .{
                .start = item.statement.start,
                .end = item.statement.end,
                .text = seed,
            });
        } else if (seed.len > 0) {
            try edits.append(a, .{
                .start = item.statement.end,
                .end = item.statement.end,
                .text = seed,
            });
        }
    }

    // What the root keeps beside its values moves to the module's top level, before it;
    // what it provides is exported.
    var hoisted: std.ArrayList(u8) = .empty;
    for (candidates.items) |statement| {
        if (stays.contains(statement)) continue;
        var names = util.StringSet.init(a);
        try statementNames(statement, &names);
        var exported = false;
        for (names.keys()) |item| if (util.containsString(provided.items, item)) {
            exported = true;
        };
        if (exported and statement.type == .VariableDeclaration and statement.kind == .let) return err.fail("pjsx: `{s}` provides a `let`: provide the root's state, refs and functions", .{name});
        if (exported) try hoisted.appendSlice(a, "export ");
        try hoisted.appendSlice(a, try within(a, code, value_edits.items, statement.start, statement.end));
        try hoisted.appendSlice(a, "\n");
        try edits.append(a, .{
            .start = statement.start,
            .end = statement.end,
            .text = "",
        });
    }
    if (hoisted.items.len > 0) try edits.append(a, .{
        .start = root_statement.?.start,
        .end = root_statement.?.start,
        .text = hoisted.items,
    });

    // The rest of the body keeps its reads.
    for (value_edits.items) |edit| {
        var inside = false;
        for (candidates.items) |statement| if (!stays.contains(statement) and edit.start >= statement.start and edit.end <= statement.end) {
            inside = true;
        };
        for (states.items) |item| if (edit.start >= item.statement.start and edit.end <= item.statement.end) {
            inside = true;
        };
        if (!inside) try edits.append(a, edit);
    }

    // The provider's element: its only element, else a box that takes no room.
    var only: ?*Node = null;
    var count: usize = 0;
    for (provider.?.children) |child| {
        if (child.type == .JSXText and std.mem.trim(u8, code[child.start..child.end], " \t\r\n").len == 0) continue;
        count += 1;
        if (child.type == .JSXElement) only = child;
    }
    const closing = provider.?.closing_element;
    if (count == 1 and only != null) {
        try edits.append(a, .{
            .start = provider.?.start,
            .end = only.?.start,
            .text = "",
        });
        try edits.append(a, .{
            .start = only.?.end,
            .end = provider.?.end,
            .text = "",
        });
    } else {
        try edits.append(a, .{
            .start = opening.start,
            .end = opening.end,
            .text = if (opening.self_closing) "<div style=\"display:contents\" />" else "<div style=\"display:contents\">",
        });
        if (closing) |element| try edits.append(a, .{
            .start = element.start,
            .end = element.end,
            .text = "</div>",
        });
    }
}

fn providers(a: Allocator, n: *Node, name: []const u8, into: *std.ArrayList(*Node)) Error!void {
    if (n.type == .JSXElement) {
        if (jsxNamed(n.opening_element.?.name_node.?, name)) try into.append(a, n);
    }
    for (ast.childFields(n.type)) |field| {
        if (field[1]) {
            for (ast.getList(n, field[0])) |child| if (child) |next| try providers(a, next, name, into);
        } else if (ast.getSingle(n, field[0])) |child| try providers(a, child, name, into);
    }
}

const Kind = enum { function, ref, other };

/// What `name` is in the root's body: a function, a ref, or something else.
fn kindOf(body: *Node, name: []const u8) ?Kind {
    for (body.statements) |statement| {
        if (statement.type == .FunctionDeclaration) {
            if (statement.id) |id| if (util.eql(id.name, name)) return .function;
        }
        if (statement.type != .VariableDeclaration) continue;
        for (statement.declarations) |d| {
            if (d.id.?.type != .Identifier or !util.eql(d.id.?.name, name)) continue;
            const init = unwrap(d.init orelse return .other);
            if (init.isFunction()) return .function;
            if (isPublr(init, "ref")) return .ref;
            return .other;
        }
    }
    return null;
}

const ValueWalk = struct {
    a: Allocator,
    names: *const util.StringSet,
    context: []const u8,
    skip: []const *Node,
    edits: *std.ArrayList(Edit),

    fn node(self: @This(), n: *Node) Error!void {
        for (self.skip) |item| if (item == n) return;
        // A function that declares one of the names again reads its own.
        if (n.isFunction()) {
            const declared = try declaredBy(self.a, n);
            var kept = util.StringSet.init(self.a);
            for (self.names.keys()) |item| if (!declared.has(item)) try kept.put(item, {});
            if (kept.count() != self.names.count()) {
                var inner = self;
                inner.names = &kept;
                return inner.children(n);
            }
        }
        switch (n.type) {
            .Identifier => if (self.names.has(n.name)) {
                return err.fail("pjsx: `{s}` is a value the root of `{s}` keeps: read and write it as `{s}.value`", .{ n.name, self.context, n.name });
            },
            .MemberExpression => {
                const object = n.object.?;
                if (!n.computed and object.type == .Identifier and self.names.has(object.name) and n.property.?.isIdentifier("value")) {
                    return self.edits.append(self.a, .{
                        .start = n.start,
                        .end = n.end,
                        .text = try std.fmt.allocPrint(self.a, "{s}.{s}", .{ self.context, object.name }),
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
        return self.children(n);
    }

    fn children(self: @This(), n: *Node) Error!void {
        for (ast.childFields(n.type)) |field| {
            if (field[1]) {
                for (ast.getList(n, field[0])) |child| if (child) |next| try self.node(next);
            } else if (ast.getSingle(n, field[0])) |child| try self.node(child);
        }
    }
};

// ── The parts ───────────────────────────────────────────────────────────────

fn lowerParts(a: Allocator, program: *Node, edits: *std.ArrayList(Edit)) Error!void {
    // The contexts the module imports.
    const Imported = struct {
        local: []const u8,
        specifier: *Node,
        added: std.ArrayList([]const u8) = .empty,
    };
    var imported: std.ArrayList(Imported) = .empty;
    for (program.statements) |statement| {
        if (statement.type != .ImportDeclaration or statement.import_kind == .type) continue;
        for (statement.specifiers) |specifier| {
            if (specifier.type != .ImportSpecifier or specifier.import_kind == .type) continue;
            const local = specifier.local.?.name;
            if (!usesContext(program, local)) continue;
            try imported.append(a, .{
                .local = local,
                .specifier = specifier,
            });
        }
    }
    if (imported.items.len == 0) return;

    var calls: std.ArrayList(*Node) = .empty;
    for (imported.items) |*context| {
        for (program.statements) |statement| {
            const declaration = (if (statement.type == .ExportNamedDeclaration) statement.declaration else statement) orelse continue;
            if (declaration.type != .FunctionDeclaration) continue;
            const body = declaration.body orelse continue;

            // `const { open, toggle } = MenuContext.use();` or `const menu = MenuContext.use();`
            var fields = util.OrderedMap([]const u8).init(a);
            var whole: ?[]const u8 = null;
            var uses: std.ArrayList(*Node) = .empty;
            for (body.statements) |item| {
                if (item.type != .VariableDeclaration) continue;
                for (item.declarations) |d| {
                    const init = unwrap(d.init orelse continue);
                    if (!isUse(init, context.local)) continue;
                    if (item.declarations.len != 1) return err.fail("pjsx: `{s}.use()` is declared on its own: `const {{ open }} = {s}.use();`", .{ context.local, context.local });
                    try calls.append(a, init);
                    try uses.append(a, item);
                    const pattern = d.id.?;
                    if (pattern.type == .Identifier) {
                        whole = pattern.name;
                    } else if (pattern.type == .ObjectPattern) {
                        for (pattern.properties) |property| {
                            if (property.type != .Property or property.computed or property.key.?.type != .Identifier or property.value_node.?.type != .Identifier) {
                                return err.fail("pjsx: take what `{s}.use()` gives by name: `const {{ open, toggle }} = {s}.use();`", .{ context.local, context.local });
                            }
                            try fields.put(property.value_node.?.name, property.key.?.name);
                        }
                    } else return err.fail("pjsx: take what `{s}.use()` gives by name: `const {{ open, toggle }} = {s}.use();`", .{ context.local, context.local });
                }
            }
            if (uses.items.len == 0) continue;
            // A handler written in place on the part's elements runs as an action of a store
            // of the part's own, which reads the nearest root's.
            var handlers: std.ArrayList(*Node) = .empty;
            try body_state.collectHandlers(a, body, 0, &handlers);
            const keeps = keepsValues(program, body);
            for (uses.items, 0..) |item, index| try edits.append(a, .{
                .start = item.start,
                .end = item.end,
                .text = if (index == 0 and handlers.items.len > 0 and !keeps) "const own = Publr.reactive({});" else "",
            });

            var walk: PartWalk = .{
                .a = a,
                .fields = &fields,
                .whole = whole,
                .context = context.local,
                .skip = uses.items,
                .edits = edits,
                .imports = &context.added,
            };
            try walk.node(body);
        }
    }

    // A `use()` anywhere else is refused.
    {
        const Find = struct {
            imported: []const Imported,
            calls: []const *Node,
            fn visit(self: @This(), n: *Node) anyerror!void {
                for (self.imported) |context| {
                    if (!isUse(n, context.local)) continue;
                    for (self.calls) |call| if (call == n) return;
                    return err.fail("pjsx: call `{s}.use()` at the top of a component's body: `const {{ open }} = {s}.use();`", .{ context.local, context.local });
                }
            }
        };
        ast.walk(program, Find{
            .imported = imported.items,
            .calls = calls.items,
        }, Find.visit) catch |e| return @as(Error, @errorCast(e));
    }

    // The functions and refs a part takes are imported from the root's module.
    for (imported.items) |context| {
        if (context.added.items.len == 0) continue;
        var text: std.ArrayList(u8) = .empty;
        for (context.added.items) |item| {
            try text.appendSlice(a, ", ");
            try text.appendSlice(a, item);
        }
        try edits.append(a, .{
            .start = context.specifier.end,
            .end = context.specifier.end,
            .text = text.items,
        });
    }
}

const PartWalk = struct {
    a: Allocator,
    /// The local name each value is taken under, and the name the root provides it by.
    fields: *util.OrderedMap([]const u8),
    whole: ?[]const u8,
    context: []const u8,
    skip: []const *Node,
    edits: *std.ArrayList(Edit),
    imports: *std.ArrayList([]const u8),

    fn importAs(self: *PartWalk, provided: []const u8, local: []const u8) Error!void {
        const text = if (util.eql(provided, local)) provided else try std.fmt.allocPrint(self.a, "{s} as {s}", .{ provided, local });
        if (!util.containsString(self.imports.items, text)) try self.imports.append(self.a, text);
    }

    fn node(self: *PartWalk, n: *Node) Error!void {
        for (self.skip) |item| if (item == n) return;
        // A function that declares one of the names again reads its own.
        if (n.isFunction()) {
            const declared = try declaredBy(self.a, n);
            var kept = util.OrderedMap([]const u8).init(self.a);
            for (self.fields.keys(), self.fields.values()) |local, provided| if (!declared.has(local)) try kept.put(local, provided);
            const whole_hidden = if (self.whole) |whole| declared.has(whole) else false;
            if (kept.count() != self.fields.count() or whole_hidden) {
                var inner = self.*;
                inner.fields = &kept;
                if (whole_hidden) inner.whole = null;
                return inner.children(n);
            }
        }
        switch (n.type) {
            .Identifier => {
                if (self.fields.get(n.name)) |provided| {
                    // A function or a ref the root provides.
                    try self.importAs(provided, n.name);
                    return;
                }
                if (self.whole) |whole| if (util.eql(whole, n.name)) {
                    return err.fail("pjsx: read what `{s}.use()` gives by name: `{s}.open.value`, `{s}.toggle`", .{ self.context, whole, whole });
                };
                return;
            },
            .MemberExpression => {
                const object = n.object.?;
                if (!n.computed and n.property.?.isIdentifier("value")) {
                    // `open.value`
                    if (object.type == .Identifier) if (self.fields.get(object.name)) |provided| {
                        return self.edits.append(self.a, .{
                            .start = n.start,
                            .end = n.end,
                            .text = try std.fmt.allocPrint(self.a, "{s}.{s}", .{ self.context, provided }),
                        });
                    };
                    // `menu.open.value`
                    if (self.whole) |whole| if (object.type == .MemberExpression and !object.computed and object.object.?.isIdentifier(whole)) {
                        return self.edits.append(self.a, .{
                            .start = n.start,
                            .end = n.end,
                            .text = try std.fmt.allocPrint(self.a, "{s}.{s}", .{ self.context, object.property.?.name }),
                        });
                    };
                }
                // `menu.toggle`
                if (self.whole) |whole| if (!n.computed and object.isIdentifier(whole)) {
                    const provided = n.property.?.name;
                    try self.importAs(provided, provided);
                    return self.edits.append(self.a, .{
                        .start = n.start,
                        .end = n.end,
                        .text = provided,
                    });
                };
                try self.node(object);
                if (n.computed) try self.node(n.property.?);
                return;
            },
            .Property => {
                if (n.computed) if (n.key) |key| try self.node(key);
                if (n.value_node) |value| {
                    // `{ toggle }` keeps its key when the value is read under it.
                    if (n.shorthand and value.type == .Identifier and self.fields.get(value.name) != null) {
                        try self.importAs(self.fields.get(value.name).?, value.name);
                        return;
                    }
                    try self.node(value);
                }
                return;
            },
            else => {},
        }
        return self.children(n);
    }

    fn children(self: *PartWalk, n: *Node) Error!void {
        for (ast.childFields(n.type)) |field| {
            if (field[1]) {
                for (ast.getList(n, field[0])) |child| if (child) |next| try self.node(next);
            } else if (ast.getSingle(n, field[0])) |child| try self.node(child);
        }
    }
};

fn isUse(n: *Node, local: []const u8) bool {
    const call = unwrap(n);
    if (call.type != .CallExpression) return false;
    const callee = call.callee.?;
    return callee.type == .MemberExpression and !callee.computed and
        callee.object.?.isIdentifier(local) and callee.property.?.isIdentifier("use");
}

fn usesContext(program: *Node, local: []const u8) bool {
    const Ctx = struct {
        local: []const u8,
        fn found(self: @This(), n: *Node) bool {
            return isUse(n, self.local);
        }
    };
    return ast.contains(program, Ctx{
        .local = local,
    }, Ctx.found);
}

// ── Helpers ─────────────────────────────────────────────────────────────────

fn unwrap(node: *Node) *Node {
    var current = node;
    while (current.type == .TSAsExpression or current.type == .TSNonNullExpression or current.type == .TSSatisfiesExpression or current.type == .ParenthesizedExpression) current = current.expression.?;
    return current;
}

/// `Publr.name(…)`, or `name(…)`.
fn isPublr(node: *Node, name: []const u8) bool {
    const call = unwrap(node);
    if (call.type != .CallExpression) return false;
    const callee = call.callee.?;
    if (callee.isIdentifier(name)) return true;
    return callee.type == .MemberExpression and !callee.computed and
        callee.object.?.isIdentifier("Publr") and callee.property.?.isIdentifier(name);
}

/// A value with nothing to read: a literal, a list or an object of them.
fn isLiteral(node: *Node) bool {
    const value = unwrap(node);
    return switch (value.type) {
        .Literal => true,
        .Identifier => util.eql(value.name, "undefined"),
        .TemplateLiteral => value.expressions.len == 0,
        .UnaryExpression => isLiteral(value.argument.?),
        .ArrayExpression => {
            for (value.elements) |element| if (element) |item| if (!isLiteral(item)) return false;
            return true;
        },
        .ObjectExpression => {
            for (value.properties) |property| {
                if (property.type != .Property or property.computed) return false;
                if (!isLiteral(property.value_node.?)) return false;
            }
            return true;
        },
        else => false,
    };
}

/// The names a statement declares.
fn statementNames(statement: *Node, into: *util.StringSet) Error!void {
    const declaration = (if (statement.type == .ExportNamedDeclaration) statement.declaration else statement) orelse return;
    switch (declaration.type) {
        .VariableDeclaration => for (declaration.declarations) |d| try body_state.patternNames(d.id.?, into),
        .FunctionDeclaration, .ClassDeclaration => if (declaration.id) |id| try into.put(id.name, {}),
        else => {},
    }
}

/// Whether `n` reads any of `names` where they are not declared again (a function's own
/// parameters and locals hide them).
fn readsAny(a: Allocator, n: *Node, names: *const util.StringSet) Error!bool {
    if (names.count() == 0) return false;
    var hidden = util.StringSet.init(a);
    return reads(a, n, names, &hidden);
}

fn reads(a: Allocator, n: *Node, names: *const util.StringSet, hidden: *const util.StringSet) Error!bool {
    switch (n.type) {
        .Identifier => return names.has(n.name) and !hidden.has(n.name),
        .MemberExpression => {
            if (try reads(a, n.object.?, names, hidden)) return true;
            return n.computed and try reads(a, n.property.?, names, hidden);
        },
        .Property => {
            if (n.computed) if (n.key) |key| if (try reads(a, key, names, hidden)) return true;
            return if (n.value_node) |value| try reads(a, value, names, hidden) else false;
        },
        .FunctionDeclaration, .FunctionExpression, .ArrowFunctionExpression => {
            var inner = util.StringSet.init(a);
            for (hidden.keys()) |item| try inner.put(item, {});
            for (n.params) |param| try body_state.patternNames(param, &inner);
            if (n.body) |body| try declaredWithin(body, &inner);
            for (n.params) |param| if (try reads(a, param, names, &inner)) return true;
            return if (n.body) |body| try reads(a, body, names, &inner) else false;
        },
        else => {},
    }
    for (ast.childFields(n.type)) |field| {
        if (field[1]) {
            for (ast.getList(n, field[0])) |child| if (child) |next| if (try reads(a, next, names, hidden)) return true;
        } else if (ast.getSingle(n, field[0])) |child| if (try reads(a, child, names, hidden)) return true;
    }
    return false;
}

/// The names declared in a function's body, outside its nested functions.
fn declaredWithin(n: *Node, into: *util.StringSet) Error!void {
    switch (n.type) {
        .VariableDeclaration => for (n.declarations) |d| try body_state.patternNames(d.id.?, into),
        .FunctionDeclaration => if (n.id) |id| try into.put(id.name, {}),
        else => {},
    }
    if (n.isFunction()) return;
    for (ast.childFields(n.type)) |field| {
        if (field[1]) {
            for (ast.getList(n, field[0])) |child| if (child) |next| try declaredWithin(next, into);
        } else if (ast.getSingle(n, field[0])) |child| try declaredWithin(child, into);
    }
}

/// The code between `start` and `end` with the edits inside it made.
fn within(a: Allocator, code: []const u8, all: []const Edit, start: u32, end: u32) Error![]const u8 {
    var inside: std.ArrayList(Edit) = .empty;
    for (all) |edit| if (edit.start >= start and edit.end <= end) try inside.append(a, .{
        .start = edit.start - start,
        .end = edit.end - start,
        .text = edit.text,
    });
    return apply(a, code[start..end], inside.items);
}

fn apply(a: Allocator, code: []const u8, given: []const Edit) Error![]const u8 {
    const edits = try a.dupe(Edit, given);
    std.mem.sort(Edit, edits, {}, struct {
        fn less(_: void, left: Edit, right: Edit) bool {
            return left.start < right.start or (left.start == right.start and left.end < right.end);
        }
    }.less);
    var out: std.ArrayList(u8) = .empty;
    var at: u32 = 0;
    for (edits) |edit| {
        if (edit.start < at) return err.failMsg("pjsx: a context's lowering overlapped itself");
        try out.appendSlice(a, code[at..edit.start]);
        try out.appendSlice(a, edit.text);
        at = edit.end;
    }
    try out.appendSlice(a, code[at..]);
    return try out.toOwnedSlice(a);
}

fn jsxNamed(n: *const Node, name: []const u8) bool {
    return n.type == .JSXIdentifier and util.eql(n.name, name);
}

const NodeSet = struct {
    items: std.ArrayList(*Node) = .empty,

    fn add(self: *NodeSet, a: Allocator, n: *Node) Error!void {
        if (!self.contains(n)) try self.items.append(a, n);
    }

    fn contains(self: *const NodeSet, n: *Node) bool {
        return std.mem.indexOfScalar(*Node, self.items.items, n) != null;
    }
};

/// Whether a component's body keeps values of its own (`Publr.state`, `Publr.reactive`).
fn keepsValues(program: *Node, body: *Node) bool {
    const Ctx = struct {
        state: ?[]const u8,
        reactive: ?[]const u8,
        fn found(self: @This(), n: *Node) bool {
            return body_state.isCall(n, "state", self.state) or body_state.isCall(n, "reactive", self.reactive);
        }
    };
    for (body.statements) |statement| {
        if (statement.type != .VariableDeclaration) continue;
        if (ast.contains(statement, Ctx{
            .state = body_state.destructured(program, "state"),
            .reactive = body_state.destructured(program, "reactive"),
        }, Ctx.found)) return true;
    }
    return false;
}

/// The names a function declares: its parameters and the locals in its body.
fn declaredBy(a: Allocator, n: *Node) Error!util.StringSet {
    var names = util.StringSet.init(a);
    for (n.params) |param| try body_state.patternNames(param, &names);
    if (n.body) |body| try declaredWithin(body, &names);
    return names;
}
