//! Target-neutral store-registration lowering: for stateful components (a
//! `Publr.reactive` binding or a compound-family root), the client-side
//! `Publr.createLocalStore(...)` registration companion. Also home to the
//! server-expression typing helpers (`Kind`, `serverExpressionKind`, prop
//! seeds) the lowering shares with SSR targets.

const std = @import("std");
const Allocator = std.mem.Allocator;
const ast = @import("ast.zig");
const Node = ast.Node;
const err = @import("err.zig");
const util = @import("util.zig");
const js = @import("js.zig");
const analyze = @import("analyze.zig");

const Error = err.Error;
const OrderedMap = util.OrderedMap;
const StringList = util.StringList;
const Schema = analyze.Schema;
const PropSchema = analyze.PropSchema;
const ReactiveBinding = analyze.ReactiveBinding;
const FiniteStringMaps = analyze.FiniteStringMaps;
pub const Bindings = OrderedMap([]const u8);
const unwrap = analyze.unwrap;
const eql = util.eql;

pub const StoreRegistrationOutput = struct {
    name: []const u8,
    code: []const u8,
};

pub fn fmt(a: Allocator, comptime format: []const u8, args: anytype) Allocator.Error![]const u8 {
    return std.fmt.allocPrint(a, format, args);
}

pub fn jsonString(a: Allocator, value: []const u8) Allocator.Error![]const u8 {
    return util.jsonString(a, value);
}

/// `String(literal.value)`
pub fn literalString(a: Allocator, node: *const Node) Allocator.Error![]const u8 {
    return js.Value.fromLiteral(node.value).toString(a);
}

pub fn typeOf(node: ?*Node) ?ast.Type {
    const n = node orelse return null;
    return n.type;
}

pub fn isIdent(node: ?*Node, name: []const u8) bool {
    const n = node orelse return false;
    return n.isIdentifier(name);
}

pub fn isStringLiteral(node: *const Node) bool {
    return node.type == .Literal and node.value == .string;
}

pub fn staticKey(a: Allocator, node: *const Node) Allocator.Error!?[]const u8 {
    if (node.computed) return null;
    const key = node.key orelse return null;
    if (key.type == .Identifier) return key.name;
    if (key.type == .Literal) return try literalString(a, key);
    return null;
}

pub const Kind = enum {
    string,
    boolean,
    number,
    optional_number,
    raw,
    optional_string,
    optional_boolean,
    optional_raw,
    array,
    optional_array,
    @"union",
    null,
    unknown,

    fn fromItem(item: analyze.ItemType) Kind {
        return switch (item) {
            .string => .string,
            .number => .number,
            .boolean => .boolean,
        };
    }
};

fn loopBindingKind(binding: []const u8) ?Kind {
    if (!std.mem.startsWith(u8, binding, "$loop:")) return null;
    const rest = binding["$loop:".len..];
    const end = std.mem.indexOfScalar(u8, rest, ':') orelse rest.len;
    const kind = rest[0..end];
    if (eql(kind, "string")) return .string;
    if (eql(kind, "number")) return .number;
    if (eql(kind, "boolean")) return .boolean;
    return null;
}

pub fn optionalInnerKind(kind: Kind) ?Kind {
    return switch (kind) {
        .optional_string => .string,
        .optional_boolean => .boolean,
        .optional_number => .number,
        .optional_raw => .raw,
        .optional_array => .array,
        else => null,
    };
}

pub fn nullishResultKind(left: Kind, right: Kind) Kind {
    const inner = optionalInnerKind(left) orelse return left;
    if (right == inner) return inner;
    if (right == left) return left;
    return .unknown;
}

pub fn boundPropName(a: Allocator, node: *Node, bindings: *const Bindings) Allocator.Error!?[]const u8 {
    const value = unwrap(node);
    if (value.type == .Identifier) {
        const name = bindings.get(value.name) orelse return null;
        return if (eql(name, "$props")) null else name;
    }
    if (value.type == .MemberExpression and typeOf(value.object) == .Identifier) {
        const property_node = value.property.?;
        const property: ?[]const u8 = if (!value.computed and property_node.type == .Identifier)
            property_node.name
        else if (value.computed and isStringLiteral(property_node))
            property_node.value.string
        else
            null;
        if (property) |p| return bindings.get(try fmt(a, "{s}.{s}", .{ value.object.?.name, p }));
    }
    return null;
}

/// Expression-emission context shared by the typing and printing passes.
pub const Ctx = struct {
    a: Allocator,
    bindings: *const Bindings,
    schema: *const Schema,
    finite_maps: *const FiniteStringMaps,

    pub fn withBindings(self: Ctx, bindings: *const Bindings) Ctx {
        return .{
            .a = self.a,
            .bindings = bindings,
            .schema = self.schema,
            .finite_maps = self.finite_maps,
        };
    }

    pub fn field(self: Ctx, name: ?[]const u8) ?PropSchema {
        return self.schema.get(name orelse return null);
    }

    pub fn boundProp(self: Ctx, node: *Node) Allocator.Error!?[]const u8 {
        return boundPropName(self.a, node, self.bindings);
    }
};

fn isComparison(op: []const u8) bool {
    const ops = [_][]const u8{ "==", "!=", "===", "!==", "<", "<=", ">", ">=" };
    return util.containsString(&ops, op);
}

pub fn isMathMinMax(node: *const Node) bool {
    if (node.type != .CallExpression) return false;
    const callee = node.callee.?;
    return callee.type == .MemberExpression and !callee.computed and isIdent(callee.object, "Math") and
        callee.property != null and (isIdent(callee.property, "min") or isIdent(callee.property, "max"));
}

pub fn isMemberCall(node: *const Node, method: []const u8) bool {
    if (node.type != .CallExpression) return false;
    const callee = node.callee.?;
    return callee.type == .MemberExpression and !callee.computed and isIdent(callee.property, method);
}

pub fn itemFieldOf(ctx: Ctx, indexed: *Node, name: []const u8) Allocator.Error!?PropSchema {
    const array_prop = try ctx.boundProp(indexed.object.?) orelse return null;
    const collection = ctx.field(array_prop) orelse return null;
    const fields = collection.fields orelse return null;
    return fields.get(name);
}

pub fn serverExpressionKind(ctx: Ctx, node: *Node) Error!Kind {
    const a = ctx.a;
    const value = unwrap(node);
    if (try ctx.boundProp(value)) |bound_prop| {
        if (loopBindingKind(bound_prop)) |loop_kind| return loop_kind;
        if (ctx.field(bound_prop)) |field| {
            switch (field.type) {
                .children, .node => return if (field.optional) .optional_raw else .raw,
                .optional_string => return .optional_string,
                .optional_boolean => return .optional_boolean,
                .optional_number => return .optional_number,
                .element, .style => return .string,
                .array => return if (field.optional) .optional_array else .array,
                .@"union" => return .@"union",
                .string => return .string,
                .boolean => return .boolean,
                .number => return .number,
                else => {},
            }
        }
    }
    if (value.type == .Literal) {
        switch (value.value) {
            .string => return .string,
            .boolean => return .boolean,
            .number => return .number,
            .null, .none => return .null,
            else => {},
        }
    }
    if (value.isIdentifier("undefined")) return .null;
    if (value.type == .ArrayExpression) return .array;
    if (value.type == .TemplateLiteral) return .string;
    if (value.type == .MemberExpression and value.computed) {
        const collection_prop = try ctx.boundProp(value.object.?);
        const collection_field = ctx.field(collection_prop);
        const index = unwrap(value.property.?);
        if (collection_field != null and collection_field.?.type == .array and collection_field.?.items != null) {
            return Kind.fromItem(collection_field.?.items.?);
        }
        if (collection_field != null and collection_field.?.type == .@"union" and index.type == .Literal and index.value == .number and
            (index.value.number == 0 or index.value.number == 1))
        {
            return if (index.value.number == 0) .number else .string;
        }
    }
    if (value.type == .MemberExpression and !value.computed and isIdent(value.property, "length") and
        (try serverExpressionKind(ctx, value.object.?)) == .array)
    {
        return .number;
    }
    if (value.type == .MemberExpression and !value.computed and typeOf(value.property) == .Identifier and
        unwrap(value.object.?).type == .MemberExpression)
    {
        const indexed = unwrap(value.object.?);
        if (try itemFieldOf(ctx, indexed, value.property.?.name)) |item_field| {
            switch (item_field.type) {
                .string => return .string,
                .number => return .number,
                .boolean => return .boolean,
                else => {},
            }
        }
    }
    if (isMemberCall(value, "findIndex") and (try serverExpressionKind(ctx, value.callee.?.object.?)) == .array) {
        return .number;
    }
    if (value.type == .CallExpression and isIdent(value.callee, "initials") and value.arguments.len == 1 and
        (try serverExpressionKind(ctx, value.arguments[0])) == .string)
    {
        return .string;
    }
    if (value.type == .CallExpression and isIdent(value.callee, "gravatarUrl") and value.arguments.len == 2) {
        const first = try serverExpressionKind(ctx, value.arguments[0]);
        if ((first == .string or first == .optional_string) and (try serverExpressionKind(ctx, value.arguments[1])) == .number) {
            return .string;
        }
    }
    if (isMathMinMax(value)) {
        var all_numbers = true;
        for (value.arguments) |argument| {
            if ((try serverExpressionKind(ctx, argument)) != .number) all_numbers = false;
        }
        if (all_numbers) return .number;
    }
    if (value.type == .MemberExpression and value.computed and typeOf(value.object) == .Identifier and
        ctx.finite_maps.has(value.object.?.name))
    {
        return .string;
    }
    if (value.type == .LogicalExpression) {
        const left = try serverExpressionKind(ctx, value.left.?);
        const right = try serverExpressionKind(ctx, value.right.?);
        if (eql(value.operator, "??")) return nullishResultKind(left, right);
        return if (left == right) left else .unknown;
    }
    if (value.type == .ConditionalExpression) {
        const consequent = try serverExpressionKind(ctx, value.consequent.?);
        const alternate = try serverExpressionKind(ctx, value.alternate.?);
        if (consequent == .null) return optionalized(alternate);
        if (alternate == .null) return optionalized(consequent);
        if ((consequent == .@"union" and alternate == .string) or (consequent == .string and alternate == .@"union")) {
            return .string;
        }
        return if (consequent == alternate) consequent else .unknown;
    }
    if (value.type == .UnaryExpression) {
        if (eql(value.operator, "!")) return .boolean;
        if (eql(value.operator, "typeof")) return .string;
        if ((eql(value.operator, "+") or eql(value.operator, "-")) and (try serverExpressionKind(ctx, value.argument.?)) == .number) {
            return .number;
        }
    }
    if (isMemberCall(value, "includes") and (try serverExpressionKind(ctx, value.callee.?.object.?)) == .string and
        value.arguments.len == 1 and (try serverExpressionKind(ctx, value.arguments[0])) == .string)
    {
        return .boolean;
    }
    if (value.type == .BinaryExpression) {
        if (isComparison(value.operator)) return .boolean;
        const left = try serverExpressionKind(ctx, value.left.?);
        const right = try serverExpressionKind(ctx, value.right.?);
        if (eql(value.operator, "+") and left == .string and right == .string) return .string;
        const arithmetic = [_][]const u8{ "+", "-", "*", "/", "%" };
        if (util.containsString(&arithmetic, value.operator) and left == .number and right == .number) return .number;
    }
    _ = a;
    return .unknown;
}

fn optionalized(kind: Kind) Kind {
    return switch (kind) {
        .string => .optional_string,
        .boolean => .optional_boolean,
        .number => .optional_number,
        .raw => .optional_raw,
        .array => .optional_array,
        else => kind,
    };
}

pub const ReactivePropSeed = struct {
    state_field: []const u8,
    prop_name: ?[]const u8,
    value: *Node,
};

/// A prop the store's browser code reads beyond the state's seeded fields (a helper that
/// compares it, an effect that shows it): the server writes it into the root's `data-p` as
/// `"$<prop>"` and the store's factory reads it from `props`, so it is never `undefined` there.
pub const BrowserPropRead = struct {
    prop_name: []const u8,
    binding: []const u8,
    /// A read of it, for the server to lower into the seed.
    node: *Node,
};

/// The prop `props.<name>` reads, `props` the component's props taken whole; null for
/// anything else.
fn wholePropsRead(node: *Node, bindings: *const Bindings) ?[]const u8 {
    if (node.computed) return null;
    const object = node.object orelse return null;
    const property = node.property orelse return null;
    if (object.type != .Identifier or property.type != .Identifier) return null;
    const prop_name = bindings.get(object.name) orelse return null;
    return if (eql(prop_name, "$props")) property.name else null;
}

/// The props `reactive`'s module statements read, and the lists and objects its `markup`'s live
/// expressions read, each once, in the order first read; `ctx` and actions travel their own ways.
pub fn browserPropReads(
    a: Allocator,
    reactive: *const ReactiveBinding,
    bindings: *const Bindings,
    markup: ?Markup,
) Allocator.Error![]const BrowserPropRead {
    var found: std.ArrayList(BrowserPropRead) = .empty;
    for (reactive.local_statements) |statement| try collectPropReads(a, statement, reactive, bindings, &found);
    if (markup) |given| try collectMarkupReads(a, given.root, &.{
        .reactive = reactive,
        .bindings = bindings,
        .schema = given.schema,
    }, &found);
    return found.toOwnedSlice(a);
}

/// The lists and objects `markup`'s live expressions read, each once: what a module-level
/// store's root carries in its seed beside the family's own.
pub fn markupPropReads(a: Allocator, reactive: *const ReactiveBinding, bindings: *const Bindings, markup: Markup) Allocator.Error![]const BrowserPropRead {
    var found: std.ArrayList(BrowserPropRead) = .empty;
    try collectMarkupReads(a, markup.root, &.{
        .reactive = reactive,
        .bindings = bindings,
        .schema = markup.schema,
    }, &found);
    return found.toOwnedSlice(a);
}

/// The component's markup, for the lists and objects its live expressions read: each rides in
/// the seed once, and the store's expressions read it there, so no binding carries its own copy.
pub const Markup = struct {
    root: *Node,
    schema: *const Schema,
};

const MarkupScope = struct {
    reactive: *const ReactiveBinding,
    bindings: *const Bindings,
    schema: *const Schema,

    /// Whether `name` is the state, a ref or one of the body's own bindings: what makes
    /// an expression one the browser keeps live.
    fn live(scope: *const MarkupScope, name: []const u8) bool {
        if (eql(name, scope.reactive.state_name) or scope.reactive.hasRef(name)) return true;
        if (scope.reactive.hasAction(name) or scope.bindings.get(name) != null) return false;
        for (scope.reactive.local_statements) |statement| {
            if (statement.type == .FunctionDeclaration) {
                if (statement.id) |id| if (eql(id.name, name)) return true;
                continue;
            }
            if (statement.type != .VariableDeclaration) continue;
            for (statement.declarations) |declaration| {
                const id = declaration.id orelse continue;
                if (id.type == .Identifier and eql(id.name, name)) return true;
            }
        }
        return false;
    }

    /// The prop a read names when it is a list or an object, the props whole (`props.x`)
    /// included; null for anything else.
    fn carriedProp(scope: *const MarkupScope, node: *Node) ?[]const u8 {
        const prop_name = if (node.type == .Identifier)
            scope.bindings.get(node.name) orelse return null
        else if (node.type == .MemberExpression)
            wholePropsRead(node, scope.bindings) orelse return null
        else
            return null;
        if (eql(prop_name, "$props") or eql(prop_name, "ctx")) return null;
        const field = scope.schema.get(prop_name) orelse return null;
        return if (field.type == .array or field.type == .object) prop_name else null;
    }
};

/// Every expression in the markup at `node`: one that reads something live adds the lists and
/// objects it reads to `found`.
fn collectMarkupReads(a: Allocator, node: *Node, scope: *const MarkupScope, found: *std.ArrayList(BrowserPropRead)) Allocator.Error!void {
    if (node.type == .JSXExpressionContainer) {
        const expression = node.expression orelse return;
        // A handler runs as one of the store's actions, not as an expression.
        if (expression.isFunction()) return;
        var reads: std.ArrayList(*Node) = .empty;
        var live = false;
        try collectExpressionReads(a, expression, scope, &reads, &live, found);
        if (!live) return;
        for (reads.items) |read| {
            const prop_name = scope.carriedProp(read).?;
            const binding = if (read.type == .Identifier) read.name else read.object.?.name;
            const known = for (found.items) |item| {
                if (eql(item.prop_name, prop_name)) break true;
            } else false;
            if (known) continue;
            try found.append(a, .{
                .prop_name = prop_name,
                .binding = binding,
                .node = read,
            });
        }
        return;
    }
    for (ast.childFields(node.type)) |child_field| {
        if (child_field[1]) {
            for (ast.getList(node, child_field[0])) |child| {
                if (child) |next| try collectMarkupReads(a, next, scope, found);
            }
        } else if (ast.getSingle(node, child_field[0])) |child| {
            try collectMarkupReads(a, child, scope, found);
        }
    }
}

/// One markup expression's reads: the lists and objects into `reads`, and whether it reads
/// anything live. Markup inside it is an expression set of its own; so is a list it maps over,
/// which the server draws row by row.
fn collectExpressionReads(
    a: Allocator,
    node: *Node,
    scope: *const MarkupScope,
    reads: *std.ArrayList(*Node),
    live: *bool,
    found: *std.ArrayList(BrowserPropRead),
) Allocator.Error!void {
    if (node.isJsx()) return collectMarkupReads(a, node, scope, found);
    if (scope.carriedProp(node) != null) return reads.append(a, node);
    switch (node.type) {
        .Identifier => {
            if (scope.live(node.name)) live.* = true;
            return;
        },
        .Property => {
            if (node.computed) if (node.key) |key| try collectExpressionReads(a, key, scope, reads, live, found);
            if (node.value_node) |value| try collectExpressionReads(a, value, scope, reads, live, found);
            return;
        },
        .MemberExpression => {
            if (node.object) |object| try collectExpressionReads(a, object, scope, reads, live, found);
            if (node.computed) if (node.property) |property| try collectExpressionReads(a, property, scope, reads, live, found);
            return;
        },
        .CallExpression => if (node.callee) |callee| {
            const maps = callee.type == .MemberExpression and !callee.computed and
                callee.property != null and callee.property.?.type == .Identifier and eql(callee.property.?.name, "map");
            if (maps and callee.object != null and scope.carriedProp(callee.object.?) != null) {
                for (node.arguments) |argument| try collectExpressionReads(a, argument, scope, reads, live, found);
                return;
            }
        },
        else => {},
    }
    for (ast.childFields(node.type)) |child_field| {
        if (child_field[1]) {
            for (ast.getList(node, child_field[0])) |child| {
                if (child) |next| try collectExpressionReads(a, next, scope, reads, live, found);
            }
        } else if (ast.getSingle(node, child_field[0])) |child| {
            try collectExpressionReads(a, child, scope, reads, live, found);
        }
    }
}

fn collectPropReads(
    a: Allocator,
    node: *Node,
    reactive: *const ReactiveBinding,
    bindings: *const Bindings,
    found: *std.ArrayList(BrowserPropRead),
) Allocator.Error!void {
    if (node.type == .Identifier) {
        const prop_name = bindings.get(node.name) orelse return;
        if (eql(prop_name, "$props") or eql(prop_name, "ctx") or reactive.hasAction(node.name)) return;
        if (std.mem.indexOfScalar(u8, node.name, '.') != null) return;
        for (found.items) |read| if (eql(read.binding, node.name)) return;
        try found.append(a, .{
            .prop_name = prop_name,
            .binding = node.name,
            .node = node,
        });
        return;
    }
    switch (node.type) {
        // A key or a member's name spells a name, not a read.
        .Property => {
            if (node.computed) if (node.key) |key| try collectPropReads(a, key, reactive, bindings, found);
            if (node.value_node) |value| try collectPropReads(a, value, reactive, bindings, found);
            return;
        },
        .MemberExpression => {
            // `props.id`, a component taking its props whole: the prop `id` rides in the seed.
            if (wholePropsRead(node, bindings)) |prop_name| {
                for (found.items) |read| if (eql(read.prop_name, prop_name)) return;
                try found.append(a, .{
                    .prop_name = prop_name,
                    .binding = node.object.?.name,
                    .node = node,
                });
                return;
            }
            if (node.object) |object| try collectPropReads(a, object, reactive, bindings, found);
            if (node.computed) if (node.property) |property| try collectPropReads(a, property, reactive, bindings, found);
            return;
        },
        else => {},
    }
    for (ast.childFields(node.type)) |child_field| {
        if (child_field[1]) {
            for (ast.getList(node, child_field[0])) |child| {
                if (child) |next| try collectPropReads(a, next, reactive, bindings, found);
            }
        } else if (ast.getSingle(node, child_field[0])) |child| {
            try collectPropReads(a, child, reactive, bindings, found);
        }
    }
}

fn initialBoundProp(a: Allocator, node: *Node, bindings: *const Bindings) Allocator.Error!?[]const u8 {
    const value = unwrap(node);
    if (try boundPropName(a, value, bindings)) |direct| return direct;
    if (value.type == .LogicalExpression and eql(value.operator, "??")) {
        return boundPropName(a, value.left.?, bindings);
    }
    return null;
}

/// Whether an expression reads a bound prop anywhere. An object key (`{ search: "" }`) or a
/// member name (`event.search`) is a name, not a read, even when it spells a prop.
fn expressionReadsBoundProp(a: Allocator, node: *Node, bindings: *const Bindings) bool {
    const bound = boundPropName(a, node, bindings) catch return false;
    if (bound != null) return true;
    switch (node.type) {
        .Property => {
            if (node.computed) if (node.key) |key| if (expressionReadsBoundProp(a, key, bindings)) return true;
            return if (node.value_node) |value| expressionReadsBoundProp(a, value, bindings) else false;
        },
        .MemberExpression => {
            if (node.object) |object| if (expressionReadsBoundProp(a, object, bindings)) return true;
            if (!node.computed) return false;
            return if (node.property) |property| expressionReadsBoundProp(a, property, bindings) else false;
        },
        else => {},
    }
    for (ast.childFields(node.type)) |child_field| {
        if (child_field[1]) {
            for (ast.getList(node, child_field[0])) |child| {
                if (child) |found| if (expressionReadsBoundProp(a, found, bindings)) return true;
            }
        } else if (ast.getSingle(node, child_field[0])) |child| {
            if (expressionReadsBoundProp(a, child, bindings)) return true;
        }
    }
    return false;
}

pub fn reactivePropSeeds(a: Allocator, reactive: *const ReactiveBinding, bindings: *const Bindings) Error![]const ReactivePropSeed {
    var seeds: std.ArrayList(ReactivePropSeed) = .empty;
    for (reactive.initial_state.properties) |field| {
        if (field.type != .Property) continue;
        // Getters are derived state — never a prop-driven seed.
        if (field.kind == .get) continue;
        const state_field = try staticKey(a, field);
        const prop_name = try initialBoundProp(a, field.value_node.?, bindings);
        const reads_prop = prop_name != null or expressionReadsBoundProp(a, field.value_node.?, bindings);
        if (state_field != null and reads_prop) {
            try seeds.append(a, .{
                .state_field = state_field.?,
                .prop_name = prop_name,
                .value = field.value_node.?,
            });
        }
    }
    return seeds.toOwnedSlice(a);
}

pub fn familyAsWireBinding(a: Allocator, parsed: *const analyze.ParsedModule) Error!?ReactiveBinding {
    const family = parsed.family orelse return null;
    var locals = OrderedMap([]const u8).init(a);
    for (family.actions) |name| try locals.put(name, name);
    return .{
        .state_name = family.state_name,
        .wire_name = family.wire_name,
        .initial_state = family.initial_state,
        .state_statement = family.state_statement,
        .local_statements = family.module_statements,
        .actions = family.actions,
        .argument_actions = &.{},
        .refs = family.refs,
        .constants = OrderedMap(*Node).init(a),
        .family_seeds = family.seed_assignments,
        .family_action_locals = locals,
    };
}

fn schemaFallback(field: ?PropSchema, kind: ?Kind) js.Value {
    _ = kind;
    if (field) |f| if (f.default) |default| return default.toJs();
    return .undefined;
}

fn seedStartDescending(_: void, left: ReactivePropSeed, right: ReactivePropSeed) bool {
    return left.value.start > right.value.start;
}

/// Node offsets refer to the canonical (TSX) source. The canonicalizer only
/// rewrites attribute spellings inside JSX, so the statements sliced here
/// (module-level and component-body declarations) are byte-identical to the
/// authored source.
pub fn lowerPjsxStoreRegistration(allocator: Allocator, source: []const u8, filename: []const u8) Error!?StoreRegistrationOutput {
    const parsed = try analyze.parsePjsx(allocator, source, filename, .{});
    return lowerParsedStoreRegistration(allocator, &parsed);
}

pub fn lowerParsedStoreRegistration(allocator: Allocator, parsed_ptr: *const analyze.ParsedModule) Error!?StoreRegistrationOutput {
    const a = allocator;
    const parsed = parsed_ptr.*;
    const reactive: ReactiveBinding = parsed.component.reactive orelse (try familyAsWireBinding(a, &parsed)) orelse return null;
    const finite_maps = try analyze.collectFiniteStringMaps(a, parsed.program);
    const src = parsed.canonical;
    const ctx = Ctx{
        .a = a,
        .bindings = &parsed.component.prop_bindings,
        .schema = parsed.schema,
        .finite_maps = &finite_maps,
    };

    // Props the browser code reads past the seeded state come in `data-p` as `"$<prop>"`.
    // The markup's reads ride beside a component's own state or a module-level store's, as
    // `createPjsxModule` seeds them.
    const carries = if (parsed.component.reactive) |own| !own.foreign else parsed.family != null;
    const markup: ?Markup = if (carries) .{
        .root = parsed.component.root,
        .schema = parsed.schema,
    } else null;
    const browser_props = try browserPropReads(a, &reactive, &parsed.component.prop_bindings, markup);
    var prop_fallbacks: StringList = .empty;
    for (
        parsed.component.prop_bindings.keys(),
        parsed.component.prop_bindings.values(),
    ) |binding, prop_name| {
        if (!util.isIdentifierName(binding) or reactive.hasAction(binding)) continue;
        // A view's `ctx` comes with its props; in the browser it is the page's own.
        if (eql(prop_name, "ctx")) {
            try prop_fallbacks.append(a, try fmt(a, "const {s} = Publr.ctx;", .{binding}));
            continue;
        }
        // Props taken whole: the factory's own `props`, the seed's `$<prop>`s in it.
        if (eql(prop_name, "$props")) {
            var read_whole = false;
            for (browser_props) |read| read_whole = read_whole or eql(read.binding, binding);
            if (!read_whole) {
                try prop_fallbacks.append(a, try fmt(a, "const {s} = {{}};", .{binding}));
            } else if (!eql(binding, "props")) {
                try prop_fallbacks.append(a, try fmt(a, "const {s} = props ?? {{}};", .{binding}));
            }
            continue;
        }
        const field = parsed.schema.get(prop_name);
        const fallback = schemaFallback(field, null);
        const code = if (fallback == .undefined) "undefined" else try fallback.toJson(a);
        var carried = false;
        for (browser_props) |read| carried = carried or eql(read.binding, binding);
        if (carried) {
            try prop_fallbacks.append(a, try fmt(a, "const {s} = props?.[{s}] ?? {s};", .{ binding, try jsonString(a, prop_name), code }));
            continue;
        }
        try prop_fallbacks.append(a, try fmt(a, "const {s} = {s};", .{ binding, code }));
    }

    const state_start = reactive.state_statement.start;
    var state: []const u8 = src[state_start..reactive.state_statement.end];
    const prop_seeds = try a.dupe(ReactivePropSeed, try reactivePropSeeds(a, &reactive, &parsed.component.prop_bindings));
    std.mem.sort(ReactivePropSeed, prop_seeds, {}, seedStartDescending);
    for (prop_seeds) |seed| {
        const field: ?PropSchema = if (seed.prop_name) |name| parsed.schema.get(name) else null;
        const kind = try serverExpressionKind(ctx, seed.value);
        const fallback = schemaFallback(field, kind);
        const start = seed.value.start - state_start;
        const end = seed.value.end - state_start;
        state = try util.concat(a, &.{ state[0..start], if (fallback == .undefined) "undefined" else try fallback.toJson(a), state[end..] });
    }
    // `reactive(…)` taken from Publr (`const { reactive } = Publr;`) is `Publr.reactive` here,
    // as is a context's `Publr.context(…)`.
    for (reactive.state_statement.declarations) |declaration| {
        const init = unwrap(declaration.init orelse continue);
        if (init.type != .CallExpression) continue;
        if (init.arguments.len == 0 or unwrap(init.arguments[0]) != reactive.initial_state) continue;
        const callee = init.callee.?;
        // A context's state (`Publr.context(…)`) is a reactive object of its root's store.
        const named_context = callee.type == .MemberExpression and !callee.computed and callee.property.?.isIdentifier("context");
        if (callee.type != .Identifier and !named_context) continue;
        state = try util.concat(a, &.{ state[0 .. callee.start - state_start], "Publr.reactive", state[callee.end - state_start ..] });
    }
    // The module's locals keep their place around the state: a constant the state's
    // initial value reads is declared before it, as in the source.
    var local_parts: StringList = .empty;
    var before_parts: StringList = .empty;
    for (reactive.local_statements) |statement| {
        const into = if (statement.end <= state_start) &before_parts else &local_parts;
        try into.append(a, src[statement.start..statement.end]);
    }
    const before = try util.join(a, before_parts.items, "\n");
    const after = try util.join(a, local_parts.items, "\n");
    const locals = try util.join(a, &.{ before, after }, "\n");
    var action_parts: StringList = .empty;
    for (reactive.actions) |name| {
        try action_parts.append(a, if (util.containsString(reactive.argument_actions, name))
            try fmt(a, "{s}: (_dataset, context) => context?.event && {s}(...JSON.parse(context.el.getAttribute(`data-p-args-${{context.event.type}}`) || \"[]\"))", .{ try jsonString(a, name), name })
        else
            try fmt(a, "{s}: (_dataset, context) => context?.event && {s}(context.event)", .{ try jsonString(a, name), name }));
    }
    const actions = try util.join(a, action_parts.items, ",\n      ");
    var ref_parts: StringList = .empty;
    for (reactive.refs) |ref| try ref_parts.append(a, try fmt(a, "{s}: {s}", .{ try jsonString(a, ref.name), ref.access }));
    const refs = try util.join(a, ref_parts.items, ",\n      ");

    // State a module imports from another module is that module's one store on the page; a
    // context's is the one of the nearest root around this island.
    var family_reads: StringList = .empty;
    var reads_above = false;
    var reads_module = false;
    for (parsed.program.statements) |statement| {
        if (statement.type != .ImportDeclaration or statement.import_kind == .type) continue;
        const source = statement.source.?.stringValue() orelse continue;
        if (!util.hasPjsxExtension(source)) continue;
        for (statement.specifiers) |specifier| {
            if (specifier.type != .ImportSpecifier or specifier.import_kind == .type) continue;
            const imported = specifier.imported orelse continue;
            const module_state = try analyze.moduleState(a, parsed_ptr, source);
            if (!util.eql(imported.name, module_state.name)) continue;
            const local = specifier.local.?.name;
            if (std.mem.indexOf(u8, state, local) == null and std.mem.indexOf(u8, locals, local) == null) continue;
            const base = std.fs.path.basename(source);
            const stem = base[0 .. std.mem.indexOfScalar(u8, base, '.') orelse base.len];
            const read_store = module_state.store orelse try util.kebabCase(a, stem);
            if (module_state.context) reads_above = true else reads_module = true;
            try family_reads.append(a, try fmt(a, "const {s} = {s}({s});", .{ local, if (module_state.context) "above" else "moduleState", try jsonString(a, read_store) }));
        }
    }

    // State at a module's top level is one object on the page, shared by every instance and
    // every module that imports it, as in JavaScript; state in a component's body is the
    // instance's own.
    // A context's (`Publr.context`, `context.zig`) is one for each root that provides it.
    const is_context = parsed.component.reactive == null and parsed.family != null and parsed.family.?.context;
    const register = if (is_context) "Publr.createContextStore" else if (parsed.component.reactive == null) "Publr.createModuleStore" else "Publr.createLocalStore";
    const store_name = try jsonString(a, reactive.wire_name);
    var code: std.ArrayList(u8) = .empty;
    if (family_reads.items.len > 0) {
        const readers = if (reads_above and reads_module) "above, moduleState" else if (reads_above) "above" else "moduleState";
        try code.appendSlice(a, try fmt(a, "{s}({s}, ({{ {s}{s} }}) => {{\n", .{ register, store_name, readers, if (browser_props.len > 0) ", props" else "" }));
        try code.appendSlice(a, try fmt(a, "  {s}\n", .{try util.join(a, family_reads.items, "\n  ")}));
    } else {
        if (browser_props.len > 0) {
            try code.appendSlice(a, try fmt(a, "{s}({s}, ({{ props }}) => {{\n", .{ register, store_name }));
        } else {
            try code.appendSlice(a, try fmt(a, "{s}({s}, () => {{\n", .{ register, store_name }));
        }
    }
    if (prop_fallbacks.items.len > 0) try code.appendSlice(a, try fmt(a, "  {s}\n", .{try util.join(a, prop_fallbacks.items, "\n  ")}));
    if (before.len > 0) try code.appendSlice(a, try fmt(a, "  {s}\n", .{try util.replaceAll(a, before, "\n", "\n  ")}));
    try code.appendSlice(a, try fmt(a, "  {s}\n", .{state}));
    if (after.len > 0) try code.appendSlice(a, try fmt(a, "  {s}\n", .{try util.replaceAll(a, after, "\n", "\n  ")}));
    try code.appendSlice(a, "  return {\n");
    try code.appendSlice(a, if (eql(reactive.state_name, "state")) "    state,\n" else try fmt(a, "    state: {s},\n", .{reactive.state_name}));
    try code.appendSlice(a, try fmt(a, "    actions: {{\n      {s}\n    }},\n", .{actions}));
    if (refs.len > 0) try code.appendSlice(a, try fmt(a, "    refs: {{\n      {s}\n    }},\n", .{refs}));
    try code.appendSlice(a, "  };\n");
    // A context names itself, for a part drawn outside every root of it.
    try code.appendSlice(a, if (is_context) try fmt(a, "}}, {s});\n", .{try jsonString(a, reactive.state_name)}) else "});\n");

    return .{
        .name = reactive.wire_name,
        .code = try code.toOwnedSlice(a),
    };
}
