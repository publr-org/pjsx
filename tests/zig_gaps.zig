//! Every construct the `zig` SSR target cannot currently lower, pinned with a
//! minimal reproduction. Each case was found by lowering a real
//! design-system-v2 component; the comment names the component that hit it.
//!
//! These tests assert the CURRENT behavior so a fix is a deliberate, visible
//! change: when a gap is closed, its test moves from `rejects` to `lowers` and
//! the design system's committed target matrix must be updated in the same
//! change. A gap that starts lowering silently is a test failure here first.
//!
//! Port of the retired ZSX chain's `zsx-gaps` suite onto the `zig` target;
//! gaps whose construct left the authoring contract with that chain (the
//! `render={<el />}` escape) died with it.

const std = @import("std");
const pjsx = @import("pjsx");
const regex = @import("regex.zig");
const expectMatch = regex.expectMatch;

fn compile(a: std.mem.Allocator, sources: []const [2][]const u8, which: []const u8) ![]const u8 {
    var irs: std.ArrayList(*const pjsx.compiler.ModuleIR) = .empty;
    for (sources) |pair| {
        try irs.append(a, try pjsx.compiler.createPjsxModule(a, pair[1], pair[0], .{}));
    }
    var program = try pjsx.targets.zig.Program.init(a, irs.items);
    // As the admin builds them: the server's engine gives live expressions their
    // first values.
    program.request = pjsx.targets.zig.requestFields(struct {
        path: []const u8,
    });
    program.expressions_field = "publr_expressions";
    return program.listing(a, which);
}

fn rejectsSet(a: std.mem.Allocator, comptime name: []const u8, sources: []const [2][]const u8, comptime message: []const u8) !void {
    const result = compile(a, sources, name);
    if (result) |_| {
        std.debug.print("\n{s} was expected to remain unsupported by the zig target\n", .{name});
        return error.TestExpectedRejection;
    } else |e| {
        try std.testing.expectEqual(error.Pjsx, e);
        try expectMatch(pjsx.lastError(), message, "");
    }
}

fn rejects(a: std.mem.Allocator, comptime name: []const u8, source: []const u8, comptime message: []const u8) !void {
    try rejectsSet(a, name, &.{.{ name ++ ".ptsx", source }}, message);
}

fn expectContains(code: []const u8, expected: []const u8) !void {
    if (std.mem.indexOf(u8, code, expected) == null) {
        std.debug.print("\nexpected to find:\n{s}\nin:\n{s}\n", .{ expected, code });
        return error.TestExpectedContains;
    }
}

fn lowers(a: std.mem.Allocator, comptime name: []const u8, source: []const u8) ![]const u8 {
    return compile(a, &.{.{ name ++ ".ptsx", source }}, name) catch |e| {
        std.debug.print("\npjsx diagnostic: {s}\n", .{pjsx.lastError()});
        return e;
    };
}

test "compiler gap: a defaulted props parameter is rejected" {
    // design-system-v2 Separator: export function Separator(props = {})
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    try rejects(arena.allocator(), "Separator",
        \\
        \\export const separatorProps = { id: { type: "optional-string", optional: true } };
        \\export function Separator(props = {}) {
        \\  return <div id={props.id} />;
        \\}
    , "component must take zero or one props object");
}

test "compiler gap: an inline arrow event handler cannot lower" {
    // design-system-v2 Select: onFocusout={(event) => { ... }}
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    try rejects(arena.allocator(), "Select",
        \\
        \\export const selectProps = {};
        \\export function Select() {
        \\  return <div onFocusout={(event) => { event.stopPropagation(); }} />;
        \\}
    , "expression kind \"function\" is not lowered here");
}

test "closed gap: a JSX-valued component prop lowers as a block node" {
    // design-system-v2 BoxControl.next: actions={<span class="contents">…</span>}
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const code = try compile(arena.allocator(), &.{
        .{
            "StyleControl.ptsx",
            \\export const styleControlProps = {
            \\  title: { type: "string" },
            \\  actions: { type: "node", optional: true },
            \\};
            \\export function StyleControl({ title, actions }) {
            \\  return <div title={title}>{actions}</div>;
            \\}
        },
        .{
            "BoxControl.ptsx",
            \\import { StyleControl } from "./StyleControl.ptsx";
            \\export const boxControlProps = {};
            \\export function BoxControl() {
            \\  return <StyleControl title="Padding" actions={<span class="contents">x</span>} />;
            \\}
        },
    }, "BoxControl");
    try expectMatch(code, "\\.actions = rt\\.block\\(&markup_[0-9]+, Markup_[0-9]+\\),", "");
}

test "closed gap: an array map may take a primitive-member body" {
    // The ZSX chain required a JSX body; the zig target lowers a member body
    // as escaped text inside the loop.
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const code = try lowers(arena.allocator(), "List",
        \\
        \\export const listProps = { items: { type: "array", fields: { v: { type: "string" } } } };
        \\export function List({ items }) {
        \\  return <div>{items.map((item) => item.v)}</div>;
        \\}
    );
    try std.testing.expect(std.mem.indexOf(u8, code, "for (props.items) |item| {") != null);
    try std.testing.expect(std.mem.indexOf(u8, code, "try rt.escape(w, item.v);") != null);
}

// The next two are authoring requirements rather than compiler limitations:
// they are constraints components must satisfy, and are pinned so the contract
// stays explicit rather than folklore.

test "closed gap: optional chaining and `new` lower, natively or on the engine" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const code = try lowers(a, "Chained",
        \\import { Publr } from "publr-jsx";
        \\export const state = Publr.reactive({ app: "" });
        \\export function Chained({ apps, at }: { apps: Array<{ value: string; selected: boolean }>; at: number }) {
        \\  state.app = apps.find((app) => app.selected)?.value ?? "";
        \\  return (
        \\    <ul data-at={new Date(at).toISOString()}>
        \\      {apps.map((app) => (
        \\        <li hidden={state.app === app?.value}>{app?.value}</li>
        \\      ))}
        \\    </ul>
        \\  );
        \\}
    );
    try expectContains(code, "pub fn render");
}

test "authoring contract: one JSX component per module" {
    // Field originally exported Field, FieldLabel, FieldDescription, FieldError
    // from one module; the parts had to move to sibling files.
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    try rejects(arena.allocator(), "Field",
        \\
        \\export const fieldProps = {};
        \\export function Field() { return <div />; }
        \\export function FieldLabel() { return <label />; }
    , "must export exactly one JSX component \\(found 2\\)");
}

test "authoring contract: schema-free components lower" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const code = try lowers(arena.allocator(), "Widget",
        \\
        \\export function Widget() { return <div />; }
    );
    try expectMatch(code, "pub const Props = struct", "");
}

test "closed gap: the publr-dom initials helper lowers to rt.initials" {
    // design-system-v2 Avatar: the initials fallback derives from the `name`
    // prop through the shared publr-dom `initials` helper, whose server
    // runtime counterpart is `rt.initials`. Both implementations must stay
    // identical.
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const code = try lowers(arena.allocator(), "Avatar",
        \\
        \\import { initials } from "publr/dom";
        \\export const avatarProps = { name: { type: "string" } };
        \\export function Avatar({ name }) {
        \\  return <span>{initials(name)}</span>;
        \\}
    );
    try std.testing.expect(std.mem.indexOf(u8, code, "rt.initials(arena, props.name)") != null);
}

test "closed gap: a call the render cannot lower runs in the server's engine" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const code = try lowers(arena.allocator(), "Avatar",
        \\
        \\const abbreviate = (name: string) => name.slice(0, 2);
        \\export const avatarProps = { name: { type: "string" } };
        \\export function Avatar({ name }) {
        \\  return <span>{abbreviate(name)}</span>;
        \\}
    );
    try expectContains(code, "rt.write_value_text(w, (try rt.evaluate(");
    try expectContains(code, "// slot e_Avatar_1: ({ name }) => abbreviate(name)");
}

test "closed gap: the publr-dom gravatarUrl helper lowers to rt.gravatar_url" {
    // design-system-v2 Avatar: the gravatar layer derives its src from the
    // optional `email` prop; the runtime counterpart handles the optional.
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const code = try lowers(arena.allocator(), "Avatar",
        \\
        \\import { gravatarUrl } from "publr/dom";
        \\export const avatarProps = { email: { type: "optional-string", optional: true } };
        \\export function Avatar({ email }) {
        \\  return <span>{email != null && <img src={gravatarUrl(email, 80)} />}</span>;
        \\}
    );
    try std.testing.expect(std.mem.indexOf(u8, code, "rt.gravatar_url(arena, props.email, @as(f64, 80))") != null);
}

test "closed gap: an empty state array takes its item type from an `as` assertion" {
    // publr's admin switcher: `rows: [] as Row[]` with `type Row` declared
    // in the module; the rows' fields lower on the loop item.
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const code = try lowers(arena.allocator(), "Rows",
        \\
        \\import { Publr } from "publr-jsx";
        \\type Row = { name: string; current: boolean; tone: "success" | "accent" };
        \\export const state = Publr.reactive({ rows: [] as Row[], inline: [] as { label: string }[] });
        \\export function Rows() {
        \\  return <ul>
        \\    {state.rows.map((row) => <li key={row.name} data-current={row.current ? "yes" : "no"}>{row.name}</li>)}
        \\    {state.inline.map((entry) => <li key={entry.label}>{entry.label}</li>)}
        \\  </ul>;
        \\}
    );
    try expectMatch(code, "pub const Asserted_\\d+Tone = enum \\{ @\"success\", @\"accent\", \\};", "");
    try expectMatch(code, "pub const Asserted_\\d+Item = struct \\{\n    name: \\[\\]const u8,\n    current: bool,\n    tone: Asserted_\\d+Tone,\n\\};", "");
    try expectMatch(code, "for \\(@as\\(\\[\\]const Asserted_\\d+Item, &\\.\\{\\}\\), 0\\.\\.\\) \\|row, row_index_\\d+\\|", "");
    try expectMatch(code, "try rt.escape\\(\\(&row_writer_\\d+\\.writer\\), row\\.name\\);", "");
    try expectMatch(code, "for \\(@as\\(\\[\\]const Asserted_\\d+Item, &\\.\\{\\}\\), 0\\.\\.\\) \\|entry, row_index_\\d+\\|", "");
}

const switch_card_stub =
    \\export type SwitchCardProps = {
    \\  title: string;
    \\  tone?: "neutral" | "success" | "accent" | "warning";
    \\  current?: boolean;
    \\  size?: "default" | "small";
    \\  disabled?: boolean;
    \\  onClick?: (event: MouseEvent) => void;
    \\};
    \\export function SwitchCard({ title, tone = "neutral", current = false, size = "default", disabled = false, onClick }: SwitchCardProps) {
    \\  return <button data-tone={tone} data-size={size} aria-current={current} disabled={disabled} onClick={onClick}>{title}</button>;
    \\}
;

const button_stub =
    \\export type ButtonProps = {
    \\  intent?: "default" | "destructive";
    \\  title?: string;
    \\  onClick?: (event: MouseEvent) => void;
    \\  children: JSX.Element;
    \\};
    \\export function Button({ intent = "default", title, onClick, children }: ButtonProps) {
    \\  return <button data-intent={intent} title={title} onClick={onClick}>{children}</button>;
    \\}
;

test "closed gap: loop locals reach component props, children and guards inside a map" {
    // publr's admin switcher: each row is a SwitchCard and guarded Buttons
    // whose props, children and guards read the row.
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const code = compile(arena.allocator(), &.{
        .{ "SwitchCard.ptsx", switch_card_stub },
        .{ "Button.ptsx", button_stub },
        .{
            "Switcher.ptsx",
            \\import { Publr } from "publr-jsx";
            \\import { Button } from "./Button.ptsx";
            \\import { SwitchCard } from "./SwitchCard.ptsx";
            \\type Row = { name: string; kind: string; title: string; tone: "success" | "accent" | "warning"; current: boolean; nested: boolean; running: boolean; confirm: boolean };
            \\export const state = Publr.reactive({ busy: false, rows: [] as Row[] });
            \\export const go = (event: Event) => {};
            \\export const stop = (event: Event) => {};
            \\export function Switcher() {
            \\  return <div>
            \\    {state.rows.map((row) => (
            \\      <div key={row.name} data-name={row.name}>
            \\        <SwitchCard title={row.title} tone={row.tone} current={row.current} size={row.nested ? "small" : "default"} disabled={state.busy} onClick={go} />
            \\        {!row.current && row.running && (<Button title="Stop" onClick={stop}>Stop</Button>)}
            \\        {!row.current && row.kind === "draft" && (
            \\          <Button intent={row.confirm ? "destructive" : "default"} onClick={stop}>{row.confirm ? "Delete" : "Delete…"}</Button>
            \\        )}
            \\      </div>
            \\    ))}
            \\  </div>;
            \\}
        },
    }, "Switcher") catch |e| {
        std.debug.print("\npjsx diagnostic: {s}\n", .{pjsx.lastError()});
        return e;
    };
    // The prototype: row fields are wires, a computed prop or a compound guard
    // is a compiled expression over the row.
    try expectContains(code, ".publr_bind_tone = \"$row.tone\"");
    try expectContains(code, ".publr_bind_size = \"$e_Switcher_1\"");
    try expectContains(code, "// slot e_Switcher_1: ({ row }) => (row.nested ? \"small\" : \"default\")");
    try expectContains(code, "data-p-if=\\\"$e_Switcher_2\\\">");
    try expectContains(code, "// slot e_Switcher_2: ({ row }) => (!row.current && row.running)");
    // The server-rendered rows: the loop local reaches props, guards and the
    // children blocks, and enum props take their values from the row.
    try expectMatch(code, "\\.title = row\\.title,", "");
    try expectMatch(code, "\\.tone = \\(switch \\(row\\.tone\\) \\{ \\.@\"success\" => \\.@\"success\", \\.@\"accent\" => \\.@\"accent\", \\.@\"warning\" => \\.@\"warning\", \\}\\)", "");
    // A row's computed props and guards are the engine's, with the row as their scope.
    try expectContains(code, "arena, \"Switcher\", \"e_Switcher_1\", publr_state, .{ .row = row, })");
    try expectContains(code, "if (rt.value_truthy((try rt.evaluate(");
    try expectContains(code, "arena, \"Switcher\", \"e_Switcher_2\", publr_state, .{ .row = row, })");
    try expectContains(code, "arena, \"Switcher\", \"e_Switcher_4\", publr_state, .{ .row = row, })");
    try expectMatch(code, "const children_\\d+ = \\.\\{ \\.props = &props, \\.publr_family = publr_family, \\.publr_state = publr_state, \\.row = &row, \\};", "");
    try expectMatch(code, "const row = cap\\.row\\.\\*;\n\\s*_ = &row;\n\\s*try w\\.writeAll\\(\"<template data-p-template=\\\\\"Switcher-3\\\\\" data-p-if></template>\"\\);\n\\s*if \\(row\\.confirm\\)", "");
}

test "closed gap: a string-keyed finite map lookup is an optional string" {
    // publr's admin switcher: `TONES[site_kind] ?? "accent"` with
    // a string key compares it with each entry.
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const code = try lowers(arena.allocator(), "Badge",
        \\
        \\export type BadgeProps = { kind: string };
        \\const TONES = { live: "success", draft: "warning" } as const;
        \\export function Badge({ kind }: BadgeProps) {
        \\  return <span data-tone={TONES[kind] ?? "accent"}>{kind}</span>;
        \\}
    );
    try std.testing.expect(std.mem.indexOf(u8, code,
        \\((publr_lookup_1: { const publr_key_2 = props.kind; if (std.mem.eql(u8, publr_key_2, "live")) break :publr_lookup_1 @as(?[]const u8, "success"); if (std.mem.eql(u8, publr_key_2, "draft")) break :publr_lookup_1 @as(?[]const u8, "warning"); break :publr_lookup_1 @as(?[]const u8, null); }) orelse "accent")
    ) != null);
}

const status_button_stub =
    \\export type StatusButtonProps = { tone?: "neutral" | "success" | "accent" | "warning" };
    \\export function StatusButton({ tone = "neutral" }: StatusButtonProps) {
    \\  return <button data-tone={tone}>x</button>;
    \\}
;

const dot_stub =
    \\export type DotProps = { tone?: "success" | "accent" | "warning" };
    \\export function Dot({ tone }: DotProps) {
    \\  return <span data-tone={tone}>x</span>;
    \\}
;

const status_stub =
    \\export type StatusProps = { tone: "neutral" | "success" | "accent" };
    \\export function Status({ tone }: StatusProps) {
    \\  return <span data-tone={tone}>x</span>;
    \\}
;

test "closed gap: string values fill an enum prop through a component-body binding" {
    // publr's admin switcher: `const tone = TONES[kind] ?? "accent"` then
    // `<StatusButton tone={tone}>`: the binding's initializer is re-lowered
    // against the enum, each map value checked at compile time.
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const code = compile(arena.allocator(), &.{
        .{ "StatusButton.ptsx", status_button_stub },
        .{ "Dot.ptsx", dot_stub },
        .{
            "Switch.ptsx",
            \\import { Dot } from "./Dot.ptsx";
            \\import { StatusButton } from "./StatusButton.ptsx";
            \\export type SwitchProps = { kind: string; on: boolean };
            \\const TONES = { live: "success", draft: "warning" } as const;
            \\export function Switch({ kind, on }: SwitchProps) {
            \\  const tone = TONES[kind as keyof typeof TONES] ?? "accent";
            \\  return <div>
            \\    <StatusButton tone={tone} />
            \\    <StatusButton tone="success" />
            \\    <Dot tone={on ? "success" : TONES[kind]} />
            \\  </div>;
            \\}
        },
    }, "Switch") catch |e| {
        std.debug.print("\npjsx diagnostic: {s}\n", .{pjsx.lastError()});
        return e;
    };
    try expectMatch(code, "\\.tone = \\(publr_lookup_\\d+: \\{ const publr_key_\\d+ = props\\.kind; if \\(std\\.mem\\.eql\\(u8, publr_key_\\d+, \"live\"\\)\\) break :publr_lookup_\\d+ \\.@\"success\"; if \\(std\\.mem\\.eql\\(u8, publr_key_\\d+, \"draft\"\\)\\) break :publr_lookup_\\d+ \\.@\"warning\"; break :publr_lookup_\\d+ \\.@\"accent\"; \\}\\)", "");
    try expectMatch(code, "\\.tone = \\.@\"success\"", "");
    // An optional enum prop takes a bare lookup: null when no entry matches.
    try expectMatch(code, "\\.tone = \\(if \\(props\\.on\\) \\.@\"success\" else \\(publr_lookup_\\d+: \\{ .* break :publr_lookup_\\d+ null; \\}\\)\\)", "");
}

test "authoring contract: an enum prop takes only its values, and a string-keyed lookup needs a fallback" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    // A map value outside the enum, through a binding.
    try rejectsSet(arena.allocator(), "Switch", &.{
        .{ "StatusButton.ptsx", status_button_stub },
        .{
            "Switch.ptsx",
            \\import { StatusButton } from "./StatusButton.ptsx";
            \\export type SwitchProps = { kind: string };
            \\const TONES = { live: "success", draft: "danger" } as const;
            \\export function Switch({ kind }: SwitchProps) {
            \\  const tone = TONES[kind] ?? "accent";
            \\  return <StatusButton tone={tone} />;
            \\}
        },
    }, "\"danger\" is not a value of the Tone enum");
    // A fallback outside the enum.
    try rejectsSet(arena.allocator(), "Switch", &.{
        .{ "StatusButton.ptsx", status_button_stub },
        .{
            "Switch.ptsx",
            \\import { StatusButton } from "./StatusButton.ptsx";
            \\export type SwitchProps = { kind: string };
            \\const TONES = { live: "success" } as const;
            \\export function Switch({ kind }: SwitchProps) {
            \\  return <StatusButton tone={TONES[kind] ?? "loud"} />;
            \\}
        },
    }, "\"loud\" is not a value of the Tone enum");
    // A string-keyed lookup filling a required enum needs a fallback.
    try rejectsSet(arena.allocator(), "Switch", &.{
        .{ "Status.ptsx", status_stub },
        .{
            "Switch.ptsx",
            \\import { Status } from "./Status.ptsx";
            \\export type SwitchProps = { kind: string };
            \\const TONES = { live: "success" } as const;
            \\export function Switch({ kind }: SwitchProps) {
            \\  return <Status tone={TONES[kind]} />;
            \\}
        },
    }, "a string-keyed lookup cannot fill the required Tone enum without a `\\?\\?` fallback");
}

test "closed gap: a component re-emits the wires of its wired props" {
    // publr's admin switcher: SwitchCard inside the rows' template gets
    // `publr_bind_*` wires with placeholder values; its text, attributes,
    // class layers, guarded markup and nested components compose them.
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const sources = [_][2][]const u8{
        .{
            "Glyph.ptsx",
            \\export type GlyphProps = { name: "a" | "b"; label: string; size?: "xs" | "sm" };
            \\const SIZES = { xs: "size-3", sm: "size-4" } as const;
            \\export function Glyph({ name, label, size = "sm" }: GlyphProps) {
            \\  return <svg class={["shrink-0", SIZES[size]]} aria-label={`Icon ${label}`}><use href={`#icon-${name}`} /></svg>;
            \\}
        },
        .{
            "Card.ptsx",
            \\import { Glyph } from "./Glyph.ptsx";
            \\export type CardProps = { title: string; description?: string; icon: "a" | "b"; tone?: "success" | "accent"; current?: boolean; size?: "default" | "small" };
            \\const TONES = { success: "bg-success", accent: "bg-primary" } as const;
            \\export function Card({ title, description = "", icon, tone = "accent", current = false, size = "default" }: CardProps) {
            \\  const small = size === "small";
            \\  return <div class={["flex", small ? "gap-2" : "gap-3", current ? TONES[tone] : "bg-card"]} aria-current={current ? "true" : undefined}>
            \\    <Glyph name={icon} label={title} size={small ? "xs" : "sm"} />
            \\    <b>{title}</b>
            \\    {description !== "" && <i>{description}</i>}
            \\  </div>;
            \\}
        },
    };
    const card = compile(arena.allocator(), &sources, "Card") catch |e| {
        std.debug.print("\npjsx diagnostic: {s}\n", .{pjsx.lastError()});
        return e;
    };
    // Text: the element carries the wire of its sole child, as the caller handed it.
    try expectContains(card, "try rt.write_attr_cond(w, \"data-p-text\", props.publr_bind_title);");
    // Class layers: a compiled expression per layer, its props as arguments,
    // bound only when a caller wired one of them.
    try expectContains(card, "\"data-p-class\", rt.join_optionals(arena, &.{ (if (props.publr_bind_size != null) @as(?[]const u8, rt.concat(arena, &.{ \"$e_Card_2(\", \"size: \", rt.slot_argument(arena, props.publr_bind_size, props.size), \")\" }))");
    try expectContains(card, "// slot e_Card_2: ({ size }) => { const small = (size === \"small\"); return (small ? \"gap-2\" : \"gap-3\"); }");
    try expectContains(card, "// slot e_Card_3: ({ current, tone }) => (current ? TONES[tone] : \"bg-card\")");
    // Attributes: the same, joined into the element's bindings.
    try expectContains(card, "rt.concat(arena, &.{ \"aria-current:\", publr_wire })");
    try expectContains(card, "// slot e_Card_1: ({ current }) => (current ? \"true\" : undefined)");
    // Nested components: a prop passes on as it is, a derived value as a slot.
    try expectContains(card, ".publr_bind_name = props.publr_bind_icon,");
    try expectContains(card, ".publr_bind_size = (if (props.publr_bind_size != null) @as(?[]const u8, rt.concat(arena, &.{ \"$e_Card_7(\"");
    // Guarded markup: a `data-p-if` template over the slot, with its
    // server-rendered arm, and the plain branch when unwired.
    try expectContains(card, "rt.concat(arena, &.{ \"$e_Card_9(\", \"description: \", rt.slot_argument(arena, props.publr_bind_description, props.description), \")\" })");
    try expectContains(card, "// slot e_Card_9: ({ description }) => (description !== \"\")");
    try expectMatch(card, "<template data-p-template=\\\\\"Card-0\\\\\" data-p-if=\\\\\"", "");
    try expectContains(card, "rt.RootAttributeWriter.init(w, \"data-p-if-row\", null)");

    const glyph = try compile(arena.allocator(), &sources, "Glyph");
    // A template literal over props is a compiled expression like any other.
    try expectContains(glyph, "// slot e_Glyph_");
    try expectContains(glyph, "=> `#icon-${name}`");
    try expectContains(glyph, "=> `Icon ${label}`");
}

test "closed gap: a template's prototype leaves out classes drawn from props the row fills" {
    // publr's AI workspace: each paragraph's Text variant is chosen per row. The
    // prototype rendered it from a placeholder (the first variant, a large bold
    // heading), and the browser added the row's classes beside it.
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const sources = [_][2][]const u8{
        .{
            "Badge.ptsx",
            \\export type BadgeProps = { tone: "loud" | "quiet"; children: JSX.Element };
            \\const TONES = { loud: "font-bold", quiet: "font-normal" } as const;
            \\export function Badge({ tone, children }: BadgeProps) {
            \\  return <span class={["inline", TONES[tone]]}>{children}</span>;
            \\}
        },
        .{
            "List.ptsx",
            \\import { Publr } from "publr-jsx";
            \\import { Badge } from "./Badge.ptsx";
            \\type Row = { name: string; loud: boolean };
            \\export const state = Publr.reactive({ rows: [] as Row[] });
            \\export function List() {
            \\  return <ul>{state.rows.map((row) => (
            \\    <li key={row.name}><Badge tone={row.loud ? "loud" : "quiet"}>{row.name}</Badge></li>
            \\  ))}</ul>;
            \\}
        },
    };
    const list = compile(arena.allocator(), &sources, "List") catch |e| {
        std.debug.print("\npjsx diagnostic: {s}\n", .{pjsx.lastError()});
        return e;
    };
    // The prototype says so; the rows the server renders pass on what they were told.
    try expectContains(list, ".publr_prototype = true,");
    try expectContains(list, ".publr_prototype = props.publr_prototype,");

    const badge = try compile(arena.allocator(), &sources, "Badge");
    // The row-filled layer is empty in a prototype; the browser draws it.
    try expectContains(badge, "(if (props.publr_prototype and ((if (props.publr_bind_tone != null)");
    try expectContains(badge, "@as([]const u8, \"\") else (switch (props.tone)");
}

const menu_stub =
    \\import { Publr } from "publr-jsx";
    \\export const state = Publr.reactive({ open: false });
    \\export const toggle = () => { state.open = !state.open; };
    \\export type MenuProps = { children: JSX.Element };
    \\export function Menu({ children }: MenuProps) {
    \\  return <div class="relative">{children}</div>;
    \\}
;

const menu_content_stub =
    \\import { state } from "./Menu.ptsx";
    \\export type MenuContentProps = { children: JSX.Element };
    \\export function MenuContent({ children }: MenuContentProps) {
    \\  return <div role="menu" hidden={!state.open}>{children}</div>;
    \\}
;

const labelled_button_stub =
    \\export type LabelledButtonProps = { label?: string; disabled?: boolean; children: JSX.Element };
    \\export function LabelledButton({ label, disabled = false, children }: LabelledButtonProps) {
    \\  return <button aria-label={label} disabled={disabled}>{children}</button>;
    \\}
;

test "closed gap: loop items and own state reach family components nested in family components" {
    // publr's admin switcher (drawer design): a DropdownMenu per row with a
    // templated label and row guards, and a Dialog whose form reads the
    // module's own state, both inside the Drawer's content.
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const code = compile(arena.allocator(), &.{
        .{ "Menu.ptsx", menu_stub },
        .{ "MenuContent.ptsx", menu_content_stub },
        .{ "LabelledButton.ptsx", labelled_button_stub },
        .{
            "Switcher.ptsx",
            \\import { Publr } from "publr-jsx";
            \\import { LabelledButton } from "./LabelledButton.ptsx";
            \\import { Menu } from "./Menu.ptsx";
            \\import { MenuContent } from "./MenuContent.ptsx";
            \\type Row = { name: string; title: string; can_start: boolean };
            \\type Base = { name: string; label: string };
            \\export const state = Publr.reactive({ busy: false, kind: "draft", rows: [] as Row[], bases: [] as Base[] });
            \\export const start = (event: Event) => {};
            \\export function Switcher() {
            \\  return <div>
            \\    <Menu>
            \\      <MenuContent>
            \\        <select>{state.bases.map((base) => <option key={base.name} value={base.name}>{base.label}</option>)}</select>
            \\        {state.kind === "page" && <p>Role</p>}
            \\        <LabelledButton disabled={state.busy}>Create</LabelledButton>
            \\      </MenuContent>
            \\    </Menu>
            \\    {state.rows.map((row) => (
            \\      <div key={row.name}>
            \\        <Menu>
            \\          <LabelledButton label={`More for ${row.title}`}>More</LabelledButton>
            \\          <MenuContent>
            \\            {row.can_start && <button onClick={start}>Start</button>}
            \\          </MenuContent>
            \\        </Menu>
            \\      </div>
            \\    ))}
            \\  </div>;
            \\}
        },
    }, "Switcher") catch |e| {
        std.debug.print("\npjsx diagnostic: {s}\n", .{pjsx.lastError()});
        return e;
    };
    // The prototype: a template literal over the row is a compiled expression.
    try expectContains(code, ".publr_bind_label = \"$e_Switcher_2\"");
    try expectContains(code, "// slot e_Switcher_2: ({ row }) => `More for ${row.title}`");
    // The server-rendered rows: the label is the engine's, over the row.
    try expectContains(code, ".label = (try rt.value_into(?[]const u8, arena, (try rt.evaluate(");
    try expectContains(code, "\"e_Switcher_2\", publr_state, .{ .row = row, })");
    try expectMatch(code, "data-p-if=\\\\\"\\$row\\.can_start\\\\\"", "");
    // Own state inside the family's children: a list, a guard and a prop wire.
    try expectMatch(code, "data-p-for=\\\\\"base of \\$bases\\\\\"", "");
    try expectContains(code, "data-p-if=\\\"$e_Switcher_1\\\"");
    try expectContains(code, "// slot e_Switcher_1: () => (state.kind === \"page\")");
    try expectMatch(code, "\\.publr_bind_disabled = \"\\$busy\"", "");
}

test "closed gap: a module-level string constant is inlined where it is read" {
    // design-system StatusButton: const HATCH = "…"; <span style={HATCH} />
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const out = try lowers(arena.allocator(), "Striped",
        \\const HATCH = "background-image: none";
        \\const LABEL = `Striped`;
        \\export const stripedProps = { live: { type: "boolean", optional: true } };
        \\export function Striped({ live = false }) {
        \\  return <b>{live ? <span class="solid">{LABEL}</span> : <span style={HATCH}>{LABEL}</span>}</b>;
        \\}
    );
    try std.testing.expect(std.mem.indexOf(u8, out, "background-image: none") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "Striped") != null);
}

test "closed gap: a wired optional prop is present, and a wired class list crosses into a nested component" {
    // publr's admin switcher (folder-nav design): FolderNavItemLink picks
    // its tag from `href === undefined` and hands `busy ? … : "hidden"` to
    // its spinner Icon's `classes`.
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const sources = [_][2][]const u8{
        .{
            "Spinner.ptsx",
            \\export type SpinnerProps = { classes?: string };
            \\export function Spinner({ classes = "" }: SpinnerProps) {
            \\  return <svg class={["shrink-0", classes]} />;
            \\}
        },
        .{
            "NavLink.ptsx",
            \\import { Dynamic } from "publr-jsx";
            \\import { Spinner } from "./Spinner.ptsx";
            \\export type NavLinkProps = { href?: string; busy?: boolean; children?: JSX.Element };
            \\export function NavLink({ href, busy = false, children }: NavLinkProps) {
            \\  return <Dynamic as={href === undefined ? "span" : "a"} href={href}>
            \\    {children}
            \\    <Spinner classes={busy ? "ml-auto animate-spin" : "hidden"} />
            \\  </Dynamic>;
            \\}
        },
        .{
            "Nav.ptsx",
            \\import { Publr } from "publr-jsx";
            \\import { NavLink } from "./NavLink.ptsx";
            \\type Row = { name: string; busy: boolean };
            \\export const state = Publr.reactive({ rows: [] as Row[] });
            \\export function Nav() {
            \\  return <nav>{state.rows.map((row) => <NavLink key={row.name} href={`#${row.name}`} busy={row.busy}>x</NavLink>)}</nav>;
            \\}
        },
    };
    const nav = compile(arena.allocator(), &sources, "Nav") catch |e| {
        std.debug.print("\npjsx diagnostic: {s}\n", .{pjsx.lastError()});
        return e;
    };
    // The prototype's wired optional takes a present placeholder.
    try expectContains(nav, "NavLink.render(w, arena, .{ .href = \"\", .publr_bind_href = \"$e_Nav_1\", .publr_bind_busy = \"$row.busy\"");
    try expectContains(nav, "// slot e_Nav_1: ({ row }) => `#${row.name}`");

    const link = try compile(arena.allocator(), &sources, "NavLink");
    try expectContains(link, ".publr_bind_classes = (if (props.publr_bind_busy != null)");
    try expectContains(link, "=> (busy ? \"ml-auto animate-spin\" : \"hidden\")");

    // The nested component's class list: the caller's wire as a group.
    const spinner = try compile(arena.allocator(), &sources, "Spinner");
    try expectContains(spinner, "\"data-p-class\", rt.join_optionals(arena, &.{ (if (props.publr_bind_classes) |publr_classes| @as(?[]const u8, rt.concat(arena, &.{ \"(\", publr_classes, \")\" }))");
}

test "closed gap: a row of a reactive list reads the module's other state" {
    // publr's currency table: the default radio of each row compares the row's
    // position with `state.chosen`, a sibling field of the list it renders.
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const code = try lowers(arena.allocator(), "Picks",
        \\
        \\import { Publr } from "publr-jsx";
        \\export const state = Publr.reactive({ rows: [] as { index: number; code: string }[], chosen: 0 });
        \\export function Picks() {
        \\  return <ul>
        \\    {state.rows.map((row) => <li data-chosen={state.chosen === 1 ? "yes" : "no"}>{row.code}</li>)}
        \\  </ul>;
        \\}
    );
    try expectContains(code, "data-p-bind=\\\"data-chosen:$e_Picks_1\\\"");
    try expectContains(code, "// slot e_Picks_1: () => ((state.chosen === 1) ? \"yes\" : \"no\")");
}

test "closed gap: a row whose body is a guard lands in a wrapper that holds the row" {
    // publr's record actions: `state.actions.map((item) => item.primary && <form>…</form>)`.
    // The row's store belongs on one element; on the guard's bare anchor the form it
    // mounts is a sibling and reads no `$item`.
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const code = try lowers(arena.allocator(), "Actions",
        \\import { Publr } from "publr-jsx";
        \\export const state = Publr.reactive({ actions: [] as { label: string; primary: boolean }[] });
        \\export function Actions() {
        \\  return <div>
        \\    {state.actions.map((item) => item.primary && <button>{item.label}</button>)}
        \\  </div>;
        \\}
    );
    // The wrapper's class goes through the merge like every other.
    try expectMatch(code, "data-p-for=\\\\\"item of \\$actions\\\\\"><span class=\\\\\"", "");
    try expectMatch(code, "&.\\{ \"contents\", \\}", "");
    try expectMatch(code, "\\\\\"><template data-p-template=\\\\\"[A-Za-z]+-1\\\\\" data-p-if=\\\\\"\\$item\\.primary\\\\\">", "");
}

test "closed gap: a wire compares one state value with another" {
    // publr's currency table: the default radio of each row is
    // `state.chosen === row.index`, which the runtime follows on both sides.
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const code = try lowers(arena.allocator(), "PicksBoth",
        \\
        \\import { Publr } from "publr-jsx";
        \\export const state = Publr.reactive({ rows: [] as { index: number; code: string }[], chosen: 0 });
        \\export function PicksBoth() {
        \\  return <ul>
        \\    {state.rows.map((row) => <li data-chosen={state.chosen === row.index ? "yes" : "no"}>{row.code}</li>)}
        \\  </ul>;
        \\}
    );
    try expectContains(code, "data-p-bind=\\\"data-chosen:$e_PicksBoth_1\\\"");
    try expectContains(code, "// slot e_PicksBoth_1: ({ row }) => ((state.chosen === row.index) ? \"yes\" : \"no\")");
}

test "closed gap: null against an optional prop" {
    // FolderNavItemLink drops a disabled entry's link: `disabled ? undefined : href`, where
    // `href` may already be absent.
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const code = try lowers(arena.allocator(), "Link",
        \\export type LinkProps = { href?: string; disabled?: boolean };
        \\export function Link({ href, disabled = false }: LinkProps) {
        \\  return <a href={disabled ? undefined : href}>x</a>;
        \\}
    );
    try expectMatch(code, "@as\\(\\?\\[\\]const u8, null\\) else @as\\(\\?\\[\\]const u8, props\\.href\\)", "");
}

const TestRequest = struct {
    session: struct {
        name: []const u8,
        email: []const u8,
    },
    signed_in: bool,
};

fn lowersWithRequest(a: std.mem.Allocator, sources: []const [2][]const u8, which: []const u8) ![]const u8 {
    var irs: std.ArrayList(*const pjsx.compiler.ModuleIR) = .empty;
    for (sources) |pair| {
        try irs.append(a, try pjsx.compiler.createPjsxModule(a, pair[1], pair[0], .{}));
    }
    var program = try pjsx.targets.zig.Program.init(a, irs.items);
    program.request = pjsx.targets.zig.requestFields(TestRequest);
    return program.lower(a, which) catch |e| {
        std.debug.print("\npjsx diagnostic: {s}\n", .{pjsx.lastError()});
        return e;
    };
}

test "closed gap: a server render reads the request it was handed" {
    // publr's admin chrome reads who is signed in from the request, not from props
    // every page forwards.
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const code = try lowersWithRequest(arena.allocator(), &.{.{
        "Rail.ptsx",
        \\import { Publr } from "publr-jsx";
        \\export function Rail() {
        \\  return <nav>{Publr.request.signed_in && <span>{Publr.request.session.email}</span>}</nav>;
        \\}
    }}, "Rail");
    try expectMatch(code, "const Request = @import\\(\"request\"\\)\\.Request;", "");
    try expectMatch(code, "publr_request: \\?\\*const anyopaque = null,", "");
    try expectMatch(code, "props\\.publr_request orelse", "");
    try expectMatch(code, "\\)\\.\\*\\.session\\.email", "");
}

test "closed gap: every component call hands the request down" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const code = try lowersWithRequest(arena.allocator(), &.{
        .{
            "Inner.ptsx",
            \\export function Inner() { return <span>hi</span>; }
        },
        .{
            "Outer.ptsx",
            \\import { Inner } from "./Inner.ptsx";
            \\export function Outer() { return <div><Inner /></div>; }
        },
    }, "Outer");
    try expectMatch(code, "Inner\\.render\\(w, arena, \\.\\{ \\.publr_request = props\\.publr_request,", "");
}

test "compiler gap: Publr.request without a declared request is rejected" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const module = try pjsx.compiler.createPjsxModule(a,
        \\import { Publr } from "publr-jsx";
        \\export function Rail() { return <nav>{Publr.request.session.email}</nav>; }
    , "Rail.ptsx", .{});
    const program = try pjsx.targets.zig.Program.init(a, &.{module});
    try std.testing.expectError(error.Pjsx, program.lower(a, "Rail"));
    try expectMatch(pjsx.lastError(), "declares no request", "");
}

test "closed gap: a flag guards a node prop" {
    // publr's FormBody: `{!bare && header}`, where `header` is an optional node.
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const code = try lowers(arena.allocator(), "Body",
        \\export type BodyProps = { bare?: boolean; header?: JSX.Element };
        \\export function Body({ bare = false, header }: BodyProps) {
        \\  return <div>{!bare && header}</div>;
        \\}
    );
    try expectMatch(code, "@as\\(\\?rt\\.Node, ", "");
}

test "closed gap: a literal list of objects fills an array prop" {
    // publr's pages name their parents in the crumbs: `parents={[{ label, href }]}`.
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const code = try lowersWithRequest(arena.allocator(), &.{
        .{
            "Trail.ptsx",
            \\export type TrailProps = { parents: Array<{ label: string; href: string }> };
            \\export function Trail({ parents }: TrailProps) {
            \\  return <ol>{parents.map((parent) => <li><a href={parent.href}>{parent.label}</a></li>)}</ol>;
            \\}
        },
        .{
            "Page.ptsx",
            \\import { Trail } from "./Trail.ptsx";
            \\export function Page() { return <Trail parents={[{ label: "Structure", href: "/admin/structure" }]} />; }
        },
    }, "Page");
    try expectMatch(code, "\\.parents = &\\[_\\]@typeInfo\\(@FieldType\\(Trail\\.Props, \"parents\"\\)\\)\\.pointer\\.child\\{ \\.\\{ \\.label = \"Structure\", \\.href = \"/admin/structure\", \\},", "");
}

test "closed gap: markup fills a node prop, absent when guarded off" {
    // publr's layouts take slots: `actions={<Button/>}`, `empty={none && <Empty/>}`.
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const code = try lowersWithRequest(arena.allocator(), &.{
        .{
            "Frame.ptsx",
            \\export type FrameProps = { actions?: JSX.Element; empty?: JSX.Element };
            \\export function Frame({ actions, empty }: FrameProps) {
            \\  return <div>{actions}{empty && <p>{empty}</p>}</div>;
            \\}
        },
        .{
            "Page.ptsx",
            \\import { Frame } from "./Frame.ptsx";
            \\export type PageProps = { none: boolean; label: string };
            \\export function Page({ none, label }: PageProps) {
            \\  return <Frame actions={<b>{label}</b>} empty={none && <i>nothing</i>} />;
            \\}
        },
    }, "Page");
    try expectMatch(code, "\\.actions = rt\\.block\\(&markup_[0-9]+, Markup_[0-9]+\\),", "");
    try expectMatch(code, "\\.empty = \\(if \\(props\\.none\\) @as\\(\\?rt\\.Node, rt\\.block\\(&markup_[0-9]+, Markup_[0-9]+\\)\\) else null\\),", "");
}

test "closed gap: a module names the component its root is drawn by" {
    // publr holds its admin pages to its layouts: `render.page` checks `root_component`.
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const code = try compile(arena.allocator(), &.{
        .{
            "Frame.ptsx",
            \\export function Frame() { return <main />; }
        },
        .{
            "Page.ptsx",
            \\import { Frame } from "./Frame.ptsx";
            \\export function Page() { return <Frame />; }
        },
    }, "Page");
    try expectMatch(code, "pub const root_component: \\[\\]const u8 = \"Frame\";", "");
}

test "closed gap: two lists with a list of the same name each get their own item type" {
    // The merge resolver: `theirs` and `ours`, each value with its `segments`.
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const code = try lowers(arena.allocator(), "Sides",
        \\type Value = { text: string; segments: Array<{ text: string; mark: string }> };
        \\export function Sides({ theirs, ours }: { theirs: Array<Value>; ours: Array<Value> }) {
        \\  return <div>{theirs.length}{ours.length}</div>;
        \\}
    );
    try expectMatch(code, "pub const SegmentsItem = struct", "");
    try expectMatch(code, "pub const OursSegmentsItem = struct", "");
}

test "closed gap: a prop's enum type never takes an imported component's name" {
    // The merge's field card: an `icon` prop beside the imported `Icon`.
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const code = try compile(arena.allocator(), &.{
        .{
            "Icon.ptsx",
            \\export function Icon({ name }: { name: "plus" | "link" }) { return <svg data-name={name} />; }
        },
        .{
            "Card.ptsx",
            \\import { Icon } from "./Icon.ptsx";
            \\export function Card({ icon }: { icon: "plus" | "link" }) { return <Icon name={icon} />; }
        },
    }, "Card");
    try expectMatch(code, "pub const IconValue = enum", "");
    try expectMatch(code, "const Icon = @import\\(\"Icon.zig\"\\);", "");
}

test "closed gap: a family seeds its state from a closed string set prop" {
    // publr's media library: the tile size arrives as `"sm" | "md" | "lg"` and seeds the
    // state the grid's `size` reads.
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const out = try lowers(arena.allocator(), "Tiles",
        \\import { Publr } from "publr-jsx";
        \\export const state = Publr.reactive({ size: "md" as "sm" | "md" | "lg" });
        \\export type TilesProps = { size?: "sm" | "md" | "lg" };
        \\export function Tiles({ size = "md" }: TilesProps) {
        \\  state.size = size;
        \\  return <div data-size={state.size} />;
        \\}
    );
    try expectMatch(out, "write_seed_string\\(w, @tagName\\(", "");
}

/// As an installed plugin's views are lowered: no engine, every expression native.
fn lowersNative(a: std.mem.Allocator, sources: []const [2][]const u8, which: []const u8) ![]const u8 {
    var irs: std.ArrayList(*const pjsx.compiler.ModuleIR) = .empty;
    for (sources) |pair| {
        try irs.append(a, try pjsx.compiler.createPjsxModule(a, pair[1], pair[0], .{}));
    }
    var program = try pjsx.targets.zig.Program.init(a, irs.items);
    return program.listing(a, which) catch |e| {
        std.debug.print("\npjsx diagnostic: {s}\n", .{pjsx.lastError()});
        return e;
    };
}

test "closed gap: a map as a node prop's value lowers natively, as a block holding the loop" {
    // The sampler's SDK reference: a ListDetailPage's `list={groups.map(...)}`.
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const code = try lowersNative(arena.allocator(), &.{
        .{
            "Wrap.ptsx",
            \\export function Wrap({ list }: { list?: JSX.Element }) {
            \\  return <ul>{list}</ul>;
            \\}
        },
        .{
            "Page.ptsx",
            \\import { Wrap } from "./Wrap.ptsx";
            \\export function Page({ rows }: { rows: Array<{ name: string }> }) {
            \\  return <Wrap list={rows.map((row) => <li>{row.name}</li>)} />;
            \\}
        },
    }, "Page");
    try std.testing.expect(std.mem.indexOf(u8, code, "rt.block(") != null);
    try std.testing.expect(std.mem.indexOf(u8, code, "for (props.rows) |row| {") != null);
}

test "closed gap: a map may take the item's position, a number" {
    // The sampler's SDK reference: numbered steps, `see.map((step, index) => ...)`.
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const code = try lowersNative(arena.allocator(), &.{.{
        "Steps.ptsx",
        \\export function Steps({ steps }: { steps: string[] }) {
        \\  return <ol>{steps.map((step, index) => <li>{`${index + 1}. ${step}`}</li>)}</ol>;
        \\}
    }}, "Steps");
    try std.testing.expect(std.mem.indexOf(u8, code, "for (props.steps, 0..) |step, ") != null);
    try std.testing.expect(std.mem.indexOf(u8, code, ": f64 = @floatFromInt(") != null);
}

test "closed gap: a state field read in a list the render draws itself takes its first value" {
    // The roles plugin's RolesNewForm, built as an installed plugin's view (no engine):
    // `selected={state.copy === role.name}` in a map over a prop.
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const code = try lowersNative(arena.allocator(), &.{.{
        "Form.ptsx",
        \\import { Publr } from "publr-jsx";
        \\export type FormProps = { copy: string; roles: Array<{ name: string; label: string }> };
        \\export const state = Publr.reactive({ copy: "", busy: false });
        \\export function Form({ copy, roles }: FormProps) {
        \\  state.copy = copy;
        \\  return (
        \\    <select name="copy">
        \\      {roles.map((role) => (<option value={role.name} selected={state.copy === role.name}>{role.label}</option>))}
        \\    </select>
        \\  );
        \\}
    }}, "Form");
    try expectContains(code, "if (std.mem.eql(u8, props.copy, role.name)) try w.writeAll(\" selected\");");
}

test "closed gap: an action handed to a component names its store" {
    // A menu item's handler inside a dropdown with an action of the same name: the bare
    // name reached the dropdown's own `toggle` first.
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const sources = [_][2][]const u8{
        .{
            "Menu.ptsx",
            \\import { Publr } from "publr-jsx";
            \\export const state = Publr.reactive({ open: false });
            \\export const toggle = () => { state.open = !state.open; };
            \\export function Menu({ children }: { children?: JSX.Element }) {
            \\  return <div onClick={toggle}>{children}</div>;
            \\}
        },
        .{
            "Item.ptsx",
            \\export type ItemProps = { onClick?: (event: MouseEvent) => void; children?: JSX.Element };
            \\export function Item({ onClick, children }: ItemProps) {
            \\  return <button onClick={onClick}>{children}</button>;
            \\}
        },
        .{
            "Page.ptsx",
            \\import { Publr } from "publr-jsx";
            \\import { Menu } from "./Menu.ptsx";
            \\import { Item } from "./Item.ptsx";
            \\export const state = Publr.reactive({ on: false });
            \\export const toggle = () => { state.on = !state.on; };
            \\export function Page() {
            \\  return <section onClick={toggle}><Menu><Item onClick={toggle}>Flip</Item></Menu></section>;
            \\}
        },
    };
    const page = try compile(arena.allocator(), &sources, "Page");
    try expectContains(page, ".onClick = \"page::toggle\"");
    // Its own element keeps the bare name: its store is the nearest.
    try expectContains(page, "data-p-on=\\\"click:toggle\\\"");
    const menu = try compile(arena.allocator(), &sources, "Menu");
    try expectContains(menu, "data-p-on=\\\"click:toggle\\\"");
}

test "closed gap: an object prop that may be null" {
    // A field kind's editor: `value: Place | null`, null for a new record.
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const sources = [_][2][]const u8{
        .{
            "Shown.ptsx",
            \\export type ShownProps = { place: { name: string; lat: number } | null };
            \\export function Shown({ place }: ShownProps) {
            \\  return <i>{place?.name ?? "Nowhere"}</i>;
            \\}
        },
        .{
            "Fields.ptsx",
            \\import { Shown } from "./Shown.ptsx";
            \\type Place = { name: string; lat: number };
            \\export type FieldsProps = { ctx: { value: Place | null } };
            \\export function Fields({ ctx }: FieldsProps) {
            \\  return (
            \\    <div>
            \\      <input value={ctx.value?.name ?? ""} />
            \\      <input value={`${ctx.value?.lat ?? 0}`} />
            \\      {ctx.value !== null && <p>{ctx.value.name}</p>}
            \\      <input value={ctx.value === null ? "" : `${ctx.value.lat}`} />
            \\      <b>{ctx.value ? ctx.value.name : "None"}</b>
            \\      <Shown place={ctx.value} />
            \\    </div>
            \\  );
            \\}
        },
    };
    const code = try lowersNative(arena.allocator(), &sources, "Fields");
    try expectContains(code, "value: ?Value,");
    try expectContains(code, "(if (props.ctx.value) |present_1| @as(?[]const u8, present_1.name) else null) orelse \"\"");
    try expectContains(code, "(if (props.ctx.value) |present_2| @as(?f64, present_2.lat) else null)");
    try expectContains(code, "try rt.escape(w, (props.ctx.value).?.name);");
    try expectContains(code, ".place = (if (props.ctx.value) |present_");
    // A ternary narrows as `&&` does: the arm where the value is there unwraps it.
    try expectContains(code, "(if ((props.ctx.value == null)) \"\" else try std.fmt.allocPrint(arena, \"{s}\", .{ try rt.number_to_string(arena, (props.ctx.value).?.lat), }))");
    try std.testing.expectEqual(2, std.mem.count(u8, code, "try rt.escape(w, (props.ctx.value).?.name);"));
    const shown = try lowersNative(arena.allocator(), &sources, "Shown");
    try expectContains(shown, "place: ?Place,");
}

test "closed gap: a union of values that may be null" {
    // A dimension's setting on the field panel: `value: "same" | "own" | null`, null while
    // the field holds none of the owner's values.
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const sources = [_][2][]const u8{
        .{
            "Printed.ptsx",
            \\export type PrintedProps = { ctx: { value: "same" | "own" | null } };
            \\export function Printed({ ctx }: PrintedProps) {
            \\  return <input type="checkbox" checked={ctx.value === "own"} data-held={ctx.value ?? "same"} />;
            \\}
        },
    };
    const code = try lowersNative(arena.allocator(), &sources, "Printed");
    try expectContains(code, "@\"same\", @\"own\",");
    try expectContains(code, "value: ?CtxValue,");
}

test "closed gap: a text, number or switch prop that may be null" {
    // A field's help view: `value: string | null`, null while the field holds nothing.
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const sources = [_][2][]const u8{
        .{
            "Meter.ptsx",
            \\export type MeterProps = { text: string | null; size: number | null; on: boolean | null };
            \\export function Meter({ text, size, on }: MeterProps) {
            \\  return <i title={text ?? ""}>{(text ?? "").length >= 10 ? "Fair" : "Weak"}{size ?? 0}{on === true && <b>On</b>}</i>;
            \\}
        },
        .{
            "Help.ptsx",
            \\import { Meter } from "./Meter.ptsx";
            \\export type HelpProps = { ctx: { value: string | null } };
            \\export function Help({ ctx }: HelpProps) {
            \\  return (
            \\    <div>
            \\      {ctx.value !== null && <p>{ctx.value}</p>}
            \\      <Meter text={ctx.value} size={null} on={null} />
            \\    </div>
            \\  );
            \\}
        },
    };
    const meter = try lowersNative(arena.allocator(), &sources, "Meter");
    try expectContains(meter, "text: ?[]const u8,");
    try expectContains(meter, "size: ?f64,");
    try expectContains(meter, "on: ?bool,");
    // The browser's expressions see none as null, as declared.
    try expectContains(meter, "rt.slot_nullable(arena, props.publr_bind_size, props.size)");
    try expectContains(meter, "(if (props.on) |present_1| (present_1 == true) else false)");
    const help = try lowersNative(arena.allocator(), &sources, "Help");
    try expectContains(help, "value: ?[]const u8,");
    try expectContains(help, ".text = props.ctx.value");
}

test "closed gap: String(x) lowers without the engine" {
    // An installed plugin's view: `String(row.count)` in a list.
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const code = try lowersNative(arena.allocator(), &.{.{
        "Counts.ptsx",
        \\export type CountsProps = { rows: Array<{ name: string; count: number; on: boolean }> };
        \\export function Counts({ rows }: CountsProps) {
        \\  return <ul>{rows.map((row) => <li title={String(row.on)}>{row.name}: {String(row.count)}</li>)}</ul>;
        \\}
    }}, "Counts");
    try expectContains(code, "(try rt.number_to_string(arena, row.count))");
    try expectContains(code, "(if (row.on) \"true\" else \"false\")");
}

test "closed gap: a list of another component's state the types do not shape draws its rows" {
    // A field's help frames: `(editor.panels[field.name] ?? []).map(…)` inside the fields'
    // own loop, the editor's state a record of lists by field.
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const sources = [_][2][]const u8{
        .{
            "Shown.ptsx",
            \\export function Shown({ src }: { src: string }) { return <iframe src={src}></iframe>; }
        },
        .{
            "Editor.ptsx",
            \\import { Publr } from "publr-jsx";
            \\import { Fields } from "./Fields.ptsx";
            \\export const state = Publr.reactive({ panels: {} as Record<string, Array<{ label: string; src: string }>> });
            \\export function Editor({ fields }: { fields: Array<{ name: string }> }) {
            \\  return <form><Fields fields={fields} /></form>;
            \\}
        },
        .{
            "Fields.ptsx",
            \\import { Shown } from "./Shown.ptsx";
            \\import { state as editor } from "./Editor.ptsx";
            \\export function Fields({ fields }: { fields: Array<{ name: string }> }) {
            \\  return (
            \\    <ul>
            \\      {fields.map((field) => (
            \\        <li>
            \\          {field.name}
            \\          {(editor.panels[field.name] ?? []).map((panel) => <Shown key={panel.label} src={panel.src} />)}
            \\        </li>
            \\      ))}
            \\    </ul>
            \\  );
            \\}
        },
    };
    const code = try compile(arena.allocator(), &sources, "Fields");
    // In both arms: the fields bound by a caller, and handed in plain.
    try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, code, "try rt.value_rows(arena, (try rt.evaluate("));
    // Drawn by the server from the engine's answer, each row a value read field by field.
    try expectContains(code, "try rt.value_rows(arena, (try rt.evaluate(");
    try expectContains(code, "const row_key_");
    try expectContains(code, "try rt.value_json(arena, (try rt.value_member(arena, panel, \"label\")))");
    try expectContains(code, ".src = (try rt.value_into([]const u8, arena, (try rt.value_member(arena, panel, \"src\"))))");
}

fn lowersWithoutEngine(a: std.mem.Allocator, comptime name: []const u8, source: []const u8) ![]const u8 {
    const ir = try pjsx.compiler.createPjsxModule(a, source, name ++ ".ptsx", .{});
    var program = try pjsx.targets.zig.Program.init(a, &.{ir});
    program.request = pjsx.targets.zig.requestFields(struct {
        path: []const u8,
    });
    return program.listing(a, name) catch |e| {
        std.debug.print("\n{s} pjsx diagnostic: {s}\n", .{ name, pjsx.lastError() });
        return e;
    };
}

test "closed gap: a string's methods and a body's helper lower without the engine" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const code = try lowersWithoutEngine(a, "Codes",
        \\import { Publr } from "publr-jsx";
        \\export function Codes({ title, items }: { title: string; items: Array<{ id: string; name: string }> }) {
        \\  const upper = title.trim().toUpperCase();
        \\  const label = (name: string) => name.toLowerCase() + "!";
        \\  return <div>
        \\    <span>{upper}</span>
        \\    {items.map((item) => <p title={label(item.name)}>{item.id.startsWith("a") ? "A" : "B"}</p>)}
        \\  </div>;
        \\}
    );
    try expectContains(code, "rt.cased(arena, rt.trimmed(");
    const filtered = try lowersWithoutEngine(a, "Choices",
        \\export function Choices({ fields, choices }: { fields: Array<{ name: string }>; choices: Array<{ field: string; label: string }> }) {
        \\  return <div>{fields.map((field) => <ul>{choices.filter((choice) => choice.field === field.name).map((choice) => <li>{choice.label}</li>)}</ul>)}</div>;
        \\}
    );
    try expectContains(filtered, ") continue;");
    try expectContains(code, "std.mem.startsWith(u8, ");
}

test "closed gap: a page drawn by a layout component carries its state on its first own element" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const code = compile(a, &.{
        .{
            "Shell.ptsx",
            \\export function Shell({ children }: { children: JSX.Element }) {
            \\  return <main>{children}</main>;
            \\}
        },
        .{
            "Page.ptsx",
            \\import { Publr } from "publr-jsx";
            \\import { Shell } from "./Shell.ptsx";
            \\export function Page({ title }: { title: string }) {
            \\  const state = Publr.reactive({ open: false });
            \\  const toggle = () => {
            \\    state.open = !state.open;
            \\  };
            \\  return <Shell><div><button onClick={toggle}>{title}</button>{state.open && <p>Open</p>}</div></Shell>;
            \\}
        },
    }, "Page") catch |e| {
        std.debug.print("\npjsx diagnostic: {s}\n", .{pjsx.lastError()});
        return e;
    };
    try expectContains(code, "data-p-store");
}

fn lowersScript(a: std.mem.Allocator, comptime name: []const u8, source: []const u8) ![]const u8 {
    var irs: std.ArrayList(*const pjsx.compiler.ModuleIR) = .empty;
    try irs.append(a, try pjsx.compiler.createPjsxModule(a, source, name ++ ".ptsx", .{}));
    var program = try pjsx.targets.zig.Program.init(a, irs.items);
    program.request = pjsx.targets.zig.requestFields(struct {
        path: []const u8,
    });
    program.expressions_field = "publr_expressions";
    return pjsx.targets.render_js.programFile(a, program) catch |e| {
        std.debug.print("\npjsx diagnostic: {s}\n", .{pjsx.lastError()});
        return e;
    };
}

test "closed gap: an inline arrow hands a row's values to an action" {
    // customers' AddressBook: `onClick={() => remove(index)}` inside `.map`. The event names
    // the action; `data-p-args-click` carries the arguments as JSON, drawn on the server and
    // bound in the list's template, and the store's action reads them back.
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const source =
        \\import { Publr } from "publr-jsx";
        \\export function Rows({ items = [] }: { items?: string[] }) {
        \\  const state = Publr.reactive({ items: items });
        \\  const remove = (index: number, item: string) => {
        \\    state.items = state.items.filter((_, at) => at !== index && item !== "");
        \\  };
        \\  return <ul>{state.items.map((item, index) => <li><button onClick={() => remove(index, item)}>{item}</button></li>)}</ul>;
        \\}
    ;
    const native = try lowersWithoutEngine(a, "Rows", source);
    try expectContains(native, "try rt.escape((&row_writer_3.writer), (try std.json.Stringify.valueAlloc(arena, .{ index, item, }, .{})));");
    try expectContains(native, "data-p-on=\\\"click:remove\\\" data-p-bind=\\\"data-p-args-click:$e_Rows_1\\\"");

    const script = try lowersScript(a, "Rows", source);
    try expectContains(script, "e_Rows_1: ({ index, item }) => JSON.stringify([index, item]),");
    try expectContains(script, "\"data-p-args-click\", (rt.evaluate(");
    try expectContains(script, "\"e_Rows_1\", publr_state, { \"index\": index, \"item\": item, })");

    var irs = [_]*const pjsx.compiler.ModuleIR{try pjsx.compiler.createPjsxModule(a, source, "Rows.ptsx", .{})};
    var program = try pjsx.targets.zig.Program.init(a, &irs);
    try expectContains(try program.storesFile(a), "remove(...JSON.parse(context.el.getAttribute(`data-p-args-${context.event.type}`) || \"[]\"))");
}

test "closed gap: a non-empty array literal as a state's first value" {
    // An island's own list to start from: texts, or objects of the same fields.
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const texts =
        \\import { Publr } from "publr-jsx";
        \\export function Tags() {
        \\  const state = Publr.reactive({ tags: ["a", "b"] });
        \\  return <ul>{state.tags.map((tag) => <li>{tag}</li>)}</ul>;
        \\}
    ;
    try expectContains(try lowersWithoutEngine(a, "Tags", texts), "for (@as([]const []const u8, &.{ \"a\", \"b\", }), 0..) |tag, ");
    _ = try lowersScript(a, "Tags", texts);

    const objects =
        \\import { Publr } from "publr-jsx";
        \\export function Rows() {
        \\  const state = Publr.reactive({ rows: [{ name: "a", count: 1, on: true }, { count: 2, name: "b", on: false }] });
        \\  return <ul>{state.rows.map((row) => <li hidden={!row.on}>{row.name} {row.count}</li>)}</ul>;
        \\}
    ;
    const code = try lowersWithoutEngine(a, "Rows", objects);
    try expectContains(code, "pub const Literal_1Item = struct {");
    try expectContains(code, "@as([]const Literal_1Item, &.{ .{ .name = \"a\", .count = @as(f64, 1), .on = true, }, .{ .name = \"b\", .count = @as(f64, 2), .on = false, }, })");
    const script = try lowersScript(a, "Rows", objects);
    try expectContains(script, "const $t2 = [{ \"name\": \"a\", \"count\": 1, \"on\": true, }, { \"name\": \"b\", \"count\": 2, \"on\": false, }, ];");

    try rejects(a, "Mixed",
        \\import { Publr } from "publr-jsx";
        \\export function Mixed() {
        \\  const state = Publr.reactive({ rows: [{ name: "a" }, { label: "b" }] });
        \\  return <ul>{state.rows.map((row) => <li>{row.name}</li>)}</ul>;
        \\}
    , "an array literal's objects must have the same fields");
}

test "closed gap: an object literal of texts in a component's body is a map" {
    // `const labels: Record<string, string> = { … }; … {labels[kind]}`.
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const source =
        \\export function Label({ kind = "a" }: { kind?: string }) {
        \\  const labels: Record<string, string> = { a: "Ready", b: "Sent" };
        \\  return <p>{labels[kind] ?? "Unknown"}</p>;
        \\}
    ;
    const code = try lowersWithoutEngine(a, "Label", source);
    try expectContains(code, "if (std.mem.eql(u8, publr_key_");
    try expectContains(code, "break :publr_lookup_");
    _ = try lowersScript(a, "Label", source);
}

/// As an installed plugin's views are lowered: no engine, so every expression lowers or the
/// lowering refuses it.
fn compileWithoutEngine(a: std.mem.Allocator, sources: []const [2][]const u8, which: []const u8) ![]const u8 {
    var irs: std.ArrayList(*const pjsx.compiler.ModuleIR) = .empty;
    for (sources) |pair| {
        try irs.append(a, try pjsx.compiler.createPjsxModule(a, pair[1], pair[0], .{}));
    }
    var program = try pjsx.targets.zig.Program.init(a, irs.items);
    program.request = pjsx.targets.zig.requestFields(struct {
        path: []const u8,
    });
    return program.listing(a, which) catch |e| {
        std.debug.print("\n{s} pjsx diagnostic: {s}\n", .{ which, pjsx.lastError() });
        return e;
    };
}

const button_source =
    \\export type ButtonProps = { tone?: "neutral" | "error"; onClick?: (event: MouseEvent) => void; children?: JSX.Element };
    \\export function Button({ onClick, children }: ButtonProps) {
    \\  return <button type="button" onClick={onClick}>{children}</button>;
    \\}
;

const layout_source =
    \\export function Layout({ title, meta, children }: { title: string; meta?: JSX.Element; children?: JSX.Element }) {
    \\  return <main><h1>{title}</h1>{meta}<section>{children}</section></main>;
    \\}
;

test "closed gap: a row's arrow hands its values to an action through a component" {
    // parcel_lockers' compartments: `<Button onClick={() => remove(one.id)}>` in a table row.
    // The component's root carries the arguments, as it carries any `data-*`.
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const code = try compileWithoutEngine(a, &.{
        .{ "Button.ptsx", button_source },
        .{
            "Rows.ptsx",
            \\import { Publr } from "publr-jsx";
            \\import { Button } from "./Button.ptsx";
            \\export function Rows({ rows }: { rows: Array<{ id: string; label: string }> }) {
            \\  const state = Publr.reactive({ rows: rows });
            \\  const remove = (id: string) => {
            \\    state.rows = state.rows.filter((one) => one.id !== id);
            \\  };
            \\  return <ul>{state.rows.map((one) => <li><Button onClick={() => remove(one.id)}>{one.label}</Button></li>)}</ul>;
            \\}
        },
    }, "Rows");
    try expectContains(code, ".{ .name = \"data-p-args-click\", .value = (try std.json.Stringify.valueAlloc(arena, .{ one.id, }, .{})) }");
    try expectContains(code, ".onClick = \"rows::remove\"");
}

test "closed gap: a text fills an enum prop by its tag" {
    // `<Status tone={row.tone}>`, the tone a text the plugin wrote.
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const code = try compileWithoutEngine(a, &.{
        .{ "Button.ptsx", button_source },
        .{
            "Tones.ptsx",
            \\import { Button } from "./Button.ptsx";
            \\export function Tones({ rows }: { rows: Array<{ tone: string; label: string }> }) {
            \\  return <div>{rows.map((row) => <Button tone={row.tone}>{row.label}</Button>)}</div>;
            \\}
        },
    }, "Tones");
    try expectContains(code, "if (std.mem.eql(u8, publr_text_");
    try expectContains(code, "\"error\")) break :publr_tag_");
    try expectContains(code, "break :publr_tag_");
    try expectContains(code, "null; })");
}

test "closed gap: a list's filter, some, find and a list of texts' join lower without the engine" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const code = try lowersWithoutEngine(a, "Lists",
        \\export function Lists({ rows, tags }: { rows: Array<{ id: string; free: boolean }>; tags: string[] }) {
        \\  const free = rows.filter((one) => one.free);
        \\  const later = rows.filter((one, at) => at > 0 && !one.free);
        \\  const first = rows.find((one) => one.free);
        \\  return <div>
        \\    <p>{free.length} {later.length}</p>
        \\    {rows.some((one) => one.free) && <p>Some free</p>}
        \\    {rows.every((one) => one.free) && <p>All free</p>}
        \\    {first && <p>{first.id}</p>}
        \\    <p>{tags.join(", ")}</p>
        \\  </div>;
        \\}
    );
    try expectContains(code, "try arena.alloc(std.meta.Elem(@TypeOf(publr_all_");
    try expectContains(code, "@floatFromInt(publr_at_");
    try expectContains(code, "@as(?std.meta.Elem(@TypeOf(");
    try expectContains(code, "(try std.mem.join(arena, \", \", props.tags))");
}

test "closed gap: a read and a write through publr/operations in a component's body" {
    // booking's page: `const read = query(…)` beside the state; only the browser runs it.
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const code = try lowersWithoutEngine(a, "Booked",
        \\import { Publr } from "publr-jsx";
        \\import { call, query } from "publr/operations";
        \\export function Booked({ booking }: { booking: { id: string; state: string } }) {
        \\  const state = Publr.reactive({ booking: booking });
        \\  const read = query("booking.get", () => ({ booking: state.booking.id }), { seeded: true });
        \\  const cancelling = call("booking.cancel");
        \\  Publr.effect(() => {
        \\    if (read.value) state.booking = read.value;
        \\  });
        \\  const cancel = () => {
        \\    cancelling({ booking: state.booking.id });
        \\  };
        \\  return <div><p>{state.booking.state}</p><button onClick={cancel}>Cancel</button></div>;
        \\}
    );
    try expectContains(code, "props.booking.state");
}

test "closed gap: a write through publr/operations read in markup draws idle" {
    // A plugin's notes page: the button waits while `addEntry` runs and its error shows
    // under it. The server render draws the write as it is before anyone calls it.
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const source =
        \\import { Publr } from "publr-jsx";
        \\import { call } from "publr/operations";
        \\export function NotesPage({ title }: { title: string }) {
        \\  const state = Publr.reactive({ text: "" });
        \\  const addEntry = call("notes.add");
        \\  const add = () => {
        \\    addEntry({ text: state.text });
        \\  };
        \\  return <div>
        \\    <h1>{title}</h1>
        \\    <button disabled={addEntry.isPending} onClick={add}>Add</button>
        \\    {addEntry.isPending ? <span>Saving</span> : null}
        \\    {addEntry.error ? <p class="error">{String(addEntry.error)}</p> : null}
        \\    {addEntry.isError && <p>Refused</p>}
        \\  </div>;
        \\}
    ;
    const code = try lowersWithoutEngine(a, "NotesPage", source);
    // Drawn idle: not disabled, no "Saving", no error.
    try expectContains(code, "if (false) try w.writeAll(\" disabled\");");
    try expectContains(code, "data-p-bind=\\\"disabled:$e_NotesPage_");
    try expectContains(code, "<template data-p-template=\\\"NotesPage-0\\\" data-p-if=\\\"$e_NotesPage_");
    try expectContains(code, "<template data-p-template=\\\"NotesPage-1\\\" data-p-if=\\\"$e_NotesPage_");
    // The browser reads the store's one write, made by its factory, and follows it.
    var irs = [_]*const pjsx.compiler.ModuleIR{try pjsx.compiler.createPjsxModule(a, source, "NotesPage.ptsx", .{})};
    var program = try pjsx.targets.zig.Program.init(a, &irs);
    _ = try program.listing(a, "NotesPage");
    const stores = try program.storesFile(a);
    try expectContains(stores, "() => addEntry.isPending,");
    try expectContains(stores, "() => addEntry.error,");
    try expectContains(stores, "() => String(addEntry.error),");
    try expectContains(stores, "() => addEntry.isError,");
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, stores, "call(\"notes.add\")"));
}

test "closed gap: a write's error read in markup is drawn absent and shown by the browser" {
    // The same page with `call` imported under another name, reading only the error.
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const source =
        \\import { Publr } from "publr-jsx";
        \\import { call as write } from "publr/operations";
        \\export function NotesError({ title }: { title: string }) {
        \\  const state = Publr.reactive({ text: "" });
        \\  const addEntry = write("notes.add");
        \\  const add = () => {
        \\    addEntry({ text: state.text });
        \\  };
        \\  return <div title={addEntry.error ? "Refused" : title}>
        \\    <button onClick={add}>Add</button>
        \\    {addEntry.error ? <p>Could not add</p> : null}
        \\  </div>;
        \\}
    ;
    const code = try lowersWithoutEngine(a, "NotesError", source);
    try expectContains(code, "data-p-if=\\\"$e_NotesError_");
    try expectContains(code, "props.title");
    try expectContains(code, "(if (false) \"Refused\" else props.title)");
    try expectContains(code, "\"title:\", publr_wire");
}

test "closed gap: a view's ctx.call read in markup draws idle too" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const code = try lowersWithoutEngine(a, "CtxNotes",
        \\import { Publr } from "publr-jsx";
        \\export function CtxNotes({ ctx }: { ctx: { call: (name: string) => (input: unknown) => Promise<any> } }) {
        \\  const state = Publr.reactive({ text: "" });
        \\  const note = ctx.call("sampler.note");
        \\  const add = () => {
        \\    note({ note: state.text });
        \\  };
        \\  return <div><button disabled={note.isPending} onClick={add}>Add</button></div>;
        \\}
    );
    try expectContains(code, "if (false) try w.writeAll(\" disabled\");");
    try expectContains(code, "data-p-bind=\\\"disabled:$e_CtxNotes_");
}

test "closed gap: a handler calling a write is handed to a component as an action" {
    // The sampler's note count: `add` calls `ctx.call(…)`'s write, `<Button onClick={add}>`.
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const code = try compileWithoutEngine(a, &.{
        .{ "Button.ptsx", button_source },
        .{
            "Count.ptsx",
            \\import { Publr } from "publr-jsx";
            \\import { call } from "publr/operations";
            \\import { Button } from "./Button.ptsx";
            \\export function Count({ ctx }: { ctx: { call: (name: string) => (input: unknown) => Promise<any> } }) {
            \\  const state = Publr.reactive({ total: 0 });
            \\  const note = ctx.call("sampler.note");
            \\  const save = call("sampler.save");
            \\  const add = () => note({ note: "from the panel" });
            \\  const keep = () => save({ total: state.total });
            \\  return <div><Button onClick={add}>Add</Button><Button onClick={keep}>Keep</Button></div>;
            \\}
        },
    }, "Count");
    try expectContains(code, "Button.render(");
}

test "closed gap: an empty list in a conditional takes the other arm's rows" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const code = try lowersWithoutEngine(a, "Maybe",
        \\export function Maybe({ rows, hidden }: { rows: Array<{ id: string }>; hidden: boolean }) {
        \\  const shown = hidden ? [] : rows;
        \\  return <ul>{shown.map((row) => <li>{row.id}</li>)}</ul>;
        \\}
    );
    try expectContains(code, "(if (props.hidden) @as(@TypeOf(props.rows), &.{}) else props.rows)");
}

test "closed gap: a page's store sits on its layout's root, around every part it fills" {
    // A page drawn by a layout, its state read in `meta` and in its children alike: the
    // store goes on the element the layout opens first, so both are inside it.
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const code = try compileWithoutEngine(a, &.{
        .{ "Layout.ptsx", layout_source },
        .{
            "Page.ptsx",
            \\import { Publr } from "publr-jsx";
            \\import { Layout } from "./Layout.ptsx";
            \\export function Page({ booking }: { booking: { status: string } }) {
            \\  const state = Publr.reactive({ booking: booking, open: false });
            \\  const toggle = () => {
            \\    state.open = !state.open;
            \\  };
            \\  return <Layout title="Booking" meta={<span>{state.booking.status}</span>}>
            \\    <button onClick={toggle}>Open</button>
            \\    <button onClick={toggle}>Close</button>
            \\  </Layout>;
            \\}
        },
    }, "Page");
    try expectContains(code, "rt.RootAttributeWriter.written(w, store_attributes_");
    try expectContains(code, "writeAll(\" data-p-store=\\\"page\\\" data-p=\\\"{&quot;booking&quot;:\");");
    try expectContains(code, "Layout.render((&store_writer_");
}

test "a call the render cannot run names itself" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const ir = try pjsx.compiler.createPjsxModule(a,
        \\const shout = (text: string) => text;
        \\export function Loud({ title }: { title: string }) {
        \\  return <p>{title.padStart(4, " ")}</p>;
        \\}
    , "Loud.ptsx", .{});
    var program = try pjsx.targets.zig.Program.init(a, &.{ir});
    try std.testing.expectError(error.Pjsx, program.listing(a, "Loud"));
    try expectContains(pjsx.lastError(), "the call padStart(…) is not lowered here");
}

test "closed gap: a component taking its props whole hands the ones its handlers read to the browser" {
    // affiliates' page: `(props: AffiliatesOneProps)`, a handler reading `props.id`.
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const source =
        \\import { Publr } from "publr-jsx";
        \\export function Whole(props: { id: string; name: string }) {
        \\  const state = Publr.reactive({ said: "" });
        \\  const save = () => {
        \\    state.said = props.id;
        \\  };
        \\  return <div><p>{props.name}</p><button onClick={save}>{state.said}</button></div>;
        \\}
    ;
    const code = try lowersWithoutEngine(a, "Whole", source);
    try expectContains(code, "&quot;$id&quot;:");
    var irs = [_]*const pjsx.compiler.ModuleIR{try pjsx.compiler.createPjsxModule(a, source, "Whole.ptsx", .{})};
    var program = try pjsx.targets.zig.Program.init(a, &irs);
    const stores = try program.storesFile(a);
    try expectContains(stores, "Publr.createLocalStore(\"whole\", ({ props }) => {");
    try std.testing.expect(std.mem.indexOf(u8, stores, "const props = undefined;") == null);
}

test "closed gap: a list prop read by many live bindings rides once in the store's seed" {
    // Cloud's merge approve page: the change at `state.at` read in two dozen places, each
    // binding once writing the whole list.
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const source =
        \\import { Publr } from "publr-jsx";
        \\export function Review({ entries, title }: { entries: Array<{ id: string; href: string }>; title: string }) {
        \\  const state = Publr.reactive({ at: 0 });
        \\  const next = () => {
        \\    state.at = state.at + 1;
        \\  };
        \\  return <div>
        \\    <h1>{title}</h1>
        \\    <a href={entries[state.at]?.href ?? ""}>{entries[state.at]?.id ?? ""}</a>
        \\    <button disabled={state.at + 1 >= entries.length} onClick={next}>Next</button>
        \\    <ul>{entries.map((entry) => <li>{entry.id}</li>)}</ul>
        \\  </div>;
        \\}
    ;
    const code = try lowersWithoutEngine(a, "Review", source);
    // Written once, beside the state; no binding hands it again.
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, code, "rt.write_seed_value(w, arena, props.entries)"));
    try std.testing.expect(std.mem.indexOf(u8, code, "props.entries)") == std.mem.indexOf(u8, code, "rt.write_seed_value(w, arena, props.entries)").? + "rt.write_seed_value(w, arena, ".len);
    try expectContains(code, "data-p-bind=\\\"href:$e_Review_");
    var irs = [_]*const pjsx.compiler.ModuleIR{try pjsx.compiler.createPjsxModule(a, source, "Review.ptsx", .{})};
    var program = try pjsx.targets.zig.Program.init(a, &irs);
    _ = try program.listing(a, "Review");
    const stores = try program.storesFile(a);
    // The store reads it from its props, and its expressions from there.
    try expectContains(stores, "Publr.createLocalStore(\"review\", ({ props }) => {");
    try expectContains(stores, "const entries = props?.[\"entries\"]");
    try expectContains(stores, "((run) => (scope) => run(new Proxy(scope, { get: (target, key) => key === \"entries\" ? props?.[key] : target[key] })))(({ entries }) => (entries[state.at]?.href ?? \"\")),");
}

test "closed gap: a list prop read by a module-level store's bindings rides once in its seed" {
    // The merge approve page itself: its state at module level, the store its root's.
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const source =
        \\import { Publr } from "publr-jsx";
        \\export const state = Publr.reactive({ at: 0 });
        \\export const next = () => {
        \\  state.at = state.at + 1;
        \\};
        \\export function Approve({ entries }: { entries: Array<{ id: string; href: string }> }) {
        \\  return <div>
        \\    <a href={entries[state.at]?.href ?? ""}>{entries[state.at]?.id ?? ""}</a>
        \\    <button disabled={state.at + 1 >= entries.length} onClick={next}>Next</button>
        \\  </div>;
        \\}
    ;
    const code = try lowersWithoutEngine(a, "Approve", source);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, code, "props.entries)"));
    try expectContains(code, "&quot;$entries&quot;:");
    var irs = [_]*const pjsx.compiler.ModuleIR{try pjsx.compiler.createPjsxModule(a, source, "Approve.ptsx", .{})};
    var program = try pjsx.targets.zig.Program.init(a, &irs);
    _ = try program.listing(a, "Approve");
    const stores = try program.storesFile(a);
    try expectContains(stores, "props }) => {");
    try expectContains(stores, "key === \"entries\" ? props?.[key] : target[key]");
}

test "closed gap: an item read with ?. past either end of its list is absent" {
    // Cloud's merge approve page hands the change at `state.at` to its components: an empty
    // list, or the change before the first, reads as JavaScript reads it, never past the slice.
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const sources: []const [2][]const u8 = &.{
        .{
            "Link.ptsx",
            \\export function Link({ href, children }: { href: string; children?: JSX.Element }) {
            \\  return <a href={href}>{children}</a>;
            \\}
        },
        .{
            "Pager.ptsx",
            \\import { Publr } from "publr-jsx";
            \\import { Link } from "./Link.ptsx";
            \\export const state = Publr.reactive({ at: 0 });
            \\export const next = () => {
            \\  state.at = state.at + 1;
            \\};
            \\export function Pager({ entries }: { entries: Array<{ id: string; href: string }> }) {
            \\  return <div>
            \\    <Link href={entries[-1]?.href ?? ""}>Before</Link>
            \\    <Link href={entries?.[0]?.href ?? ""}>First</Link>
            \\    <Link href={entries[state.at]?.href ?? ""}>This</Link>
            \\    <button onClick={next}>Next</button>
            \\  </div>;
            \\}
        },
    };
    // Drawn by the server where it reads no state: bounds-checked, a constant before the
    // start included (it compiled to a negative `usize` once).
    for ([_][]const u8{ try compileWithoutEngine(a, sources, "Pager"), try compile(a, sources, "Pager") }) |code| {
        try expectContains(code, "rt.item_at(props.entries, (-@as(f64, 1)))");
        try expectContains(code, "rt.item_at(props.entries, @as(f64, 0))");
        try std.testing.expect(std.mem.indexOf(u8, code, "props.entries[") == null);
    }
}

test "closed gap: a value read from a write follows it in the browser" {
    // The notes page with the write's state named first: `busy`, `label` and `either` draw
    // idle and are the store's to follow, read from its one write.
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const source =
        \\import { Publr } from "publr-jsx";
        \\import { call } from "publr/operations";
        \\export function NotesBusy({ title }: { title: string }) {
        \\  const state = Publr.reactive({ text: "", saving: false });
        \\  const addEntry = call("notes.add");
        \\  const busy = addEntry.isPending;
        \\  const either = addEntry.isPending || state.saving;
        \\  const label = busy ? "Saving" : "Add";
        \\  const add = () => {
        \\    addEntry({ text: state.text });
        \\  };
        \\  return <div>
        \\    <h1>{title}</h1>
        \\    <p hidden={either}>{label}</p>
        \\    <button disabled={busy} onClick={add}>{label}</button>
        \\    {busy ? <span>Saving</span> : null}
        \\  </div>;
        \\}
    ;
    const code = try lowersWithoutEngine(a, "NotesBusy", source);
    try expectContains(code, "if (false) try w.writeAll(\" disabled\");");
    try expectContains(code, "(if (local_1) \"Saving\" else \"Add\")");
    try expectContains(code, "data-p-show=\\\"$e_NotesBusy_");
    try expectContains(code, "data-p-if=\\\"$e_NotesBusy_");
    _ = try lowers(a, "NotesBusy", source);
    var irs = [_]*const pjsx.compiler.ModuleIR{try pjsx.compiler.createPjsxModule(a, source, "NotesBusy.ptsx", .{})};
    var program = try pjsx.targets.zig.Program.init(a, &irs);
    _ = try program.listing(a, "NotesBusy");
    const stores = try program.storesFile(a);
    try expectContains(stores, "() => { const either = (addEntry.isPending || state.saving); return !either; },");
    try expectContains(stores, "() => { const busy = addEntry.isPending; const label = (busy ? \"Saving\" : \"Add\"); return label; },");
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, stores, "call(\"notes.add\")"));
}

test "closed gap: a read through publr/operations draws the answer the server has" {
    // A count read again after every write: its first answer is the page's `total`; a read
    // with no first answer draws none, and neither waits on the server.
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const source =
        \\import { Publr } from "publr-jsx";
        \\import { query } from "publr/operations";
        \\export function NotesCount({ total }: { total: number }) {
        \\  const state = Publr.reactive({ text: "" });
        \\  const counted = query("notes.count", undefined, { initial: total, seeded: true });
        \\  const found = query("notes.find", () => ({ text: state.text }));
        \\  const loading = found.isPending;
        \\  return <div>
        \\    <p class="count">{counted.value ?? 0}</p>
        \\    <p class="found" hidden={counted.isPending}>{found.value ?? "nothing yet"}</p>
        \\    {loading ? <span>Looking</span> : null}
        \\    {found.isError && <p>Refused</p>}
        \\  </div>;
        \\}
    ;
    for ([_][]const u8{ try lowersWithoutEngine(a, "NotesCount", source), try lowers(a, "NotesCount", source) }) |code| {
        try expectContains(code, "rt.write_number(w, (@as(?@TypeOf(props.total), props.total) orelse @as(f64, 0)));");
        try expectContains(code, "rt.escape(w, \"nothing yet\");");
        try expectContains(code, "if (false) try w.writeAll(\" hidden\");");
        try expectContains(code, "data-p-show=\\\"$e_NotesCount_");
        try expectContains(code, "data-p-if=\\\"$e_NotesCount_");
    }
    var irs = [_]*const pjsx.compiler.ModuleIR{try pjsx.compiler.createPjsxModule(a, source, "NotesCount.ptsx", .{})};
    var program = try pjsx.targets.zig.Program.init(a, &irs);
    _ = try program.listing(a, "NotesCount");
    const stores = try program.storesFile(a);
    try expectContains(stores, "() => (counted.value ?? 0),");
    try expectContains(stores, "() => found.isPending,");
    try expectContains(stores, "() => found.isError,");
}

test "closed gap: a view's ctx reads and writes, typed as Publr's admin types them, draw as they stand" {
    // The sampler's note count: `ctx.call(…)`'s write and `ctx.query(…)`'s read, with
    // `ctx` typed as `@publr/admin/Document.ptsx` types it.
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const code = try lowersWithoutEngine(a, "CtxCount",
        \\import { Publr } from "publr-jsx";
        \\export type ViewRead = { readonly value: any; readonly isPending: boolean; readonly isLoaded: boolean; readonly isError: boolean; readonly error: unknown; refresh(): void };
        \\export type ViewWrite = ((input: unknown) => Promise<any>) & { readonly isPending: boolean; readonly isError: boolean; readonly error: unknown; readonly value: any };
        \\export type ViewCtx = {
        \\  person: { name: string; email: string };
        \\  query: (name: string, input?: () => unknown, options?: { initial?: unknown; seeded?: boolean }) => ViewRead;
        \\  call: (name: string) => ViewWrite;
        \\};
        \\export function CtxCount({ total, ctx }: { total: number; ctx: ViewCtx }) {
        \\  const state = Publr.reactive({ total: total });
        \\  const counted = ctx.query("sampler.count", () => ({}), { seeded: true });
        \\  const note = ctx.call("sampler.note");
        \\  const add = () => note({ note: "from the panel" });
        \\  return <div>
        \\    <p>{state.total} by {ctx.person.name}</p>
        \\    <p hidden={!counted.isLoaded}>{counted.value?.count ?? "not yet"}</p>
        \\    <button disabled={note.isPending} onClick={add}>Add</button>
        \\  </div>;
        \\}
    );
    try expectContains(code, "if (false) try w.writeAll(\" disabled\");");
    try expectContains(code, "data-p-bind=\\\"disabled:$e_CtxCount_");
    try expectContains(code, "rt.escape(w, \"not yet\");");
}

test "closed gap: an item read by a plain index past either end fails the render, naming the read" {
    // `entries[i].x` throws a TypeError in JavaScript; on the server the render fails with an
    // error naming the read, and never reads past the slice.
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const sources: []const [2][]const u8 = &.{
        .{
            "Pager.ptsx",
            \\import { Publr } from "publr-jsx";
            \\export const state = Publr.reactive({ at: 0 });
            \\export const next = () => {
            \\  state.at = state.at + 1;
            \\};
            \\export function Pager({ entries }: { entries: Array<{ id: string; href: string }> }) {
            \\  return <div>
            \\    <a href={entries[0].href}>First</a>
            \\    <a href={entries[state.at].href}>This</a>
            \\    <button onClick={next}>Next</button>
            \\  </div>;
            \\}
        },
    };
    for ([_][]const u8{ try compileWithoutEngine(a, sources, "Pager"), try compile(a, sources, "Pager") }) |code| {
        try expectContains(code, "(try rt.item_in(props.entries, @as(f64, 0), error.@\"entries[0] has no item at that index\"))");
        try std.testing.expect(std.mem.indexOf(u8, code, "props.entries[") == null);
    }
}

test "closed gap: a component's helper with early returns, read in a list, is run by the server's engine" {
    // Cloud's staff Projects page: `stateOf(row.state).label` with `stateOf` choosing by
    // `if (…) return …;`. It failed the build with "a server value for an expression that
    // is not compiled": a function with statements could not be carried to the engine.
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const code = try lowers(a, "Projects",
        \\import { Publr } from "publr-jsx";
        \\type Row = { slug: string; state: string };
        \\export function Projects({ rows }: { rows: Row[] }) {
        \\  const stateOf = (kind: string): { label: string; tone: string } => {
        \\    if (kind === "held") return { label: Publr.t("Held"), tone: "error" };
        \\    if (kind === "moving") { return { label: Publr.t("Moving"), tone: "info" }; }
        \\    return { label: Publr.t("Unknown"), tone: "neutral" };
        \\  };
        \\  const state = Publr.reactive({ rows: rows });
        \\  return <ul>{state.rows.map((row) => <li>{stateOf(row.state).label}</li>)}</ul>;
        \\}
    );
    try expectContains(code, "((kind === \"held\") ? ({ \"label\": Publr.t(\"Held\"), \"tone\": \"error\" }) : ((kind === \"moving\") ? ");
}

test "closed gap: a module's capitalised constant reaches the browser beside its helpers" {
    // Cloud's staff Projects page, first cut: rows read `STATES[row.state]`, a module
    // constant. The server drew the page, but the browser's store lacked `STATES` (every
    // capitalised name was taken for a component), so redrawing the rows threw.
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const source =
        \\import { Publr } from "publr-jsx";
        \\type Row = { slug: string; state: string };
        \\const STATES: Record<string, { label: string }> = { held: { label: "Held" }, "": { label: "Unknown" } };
        \\export function Projects({ rows }: { rows: Row[] }) {
        \\  const state = Publr.reactive({ rows: rows });
        \\  return <ul>{state.rows.map((row) => <li>{(STATES[row.state] ?? STATES[""]).label}</li>)}</ul>;
        \\}
    ;
    var irs = [_]*const pjsx.compiler.ModuleIR{try pjsx.compiler.createPjsxModule(a, source, "Projects.ptsx", .{})};
    var program = try pjsx.targets.zig.Program.init(a, &irs);
    program.request = pjsx.targets.zig.requestFields(struct {
        path: []const u8,
    });
    program.expressions_field = "publr_expressions";
    _ = program.listing(a, "Projects") catch |failure| {
        std.debug.print("\npjsx diagnostic: {s}\n", .{pjsx.lastError()});
        return failure;
    };
    const stores = try program.storesFile(a);
    try expectContains(stores, "const STATES = {");
}

test "closed gap: a component's constant text map is never captured by the children it draws" {
    // Cloud's staff Projects page: `const NOTE_TONES: Record<string, string> = {…}` in the
    // component, beside a `<Status>` with children. The map is lowered from its entries and
    // never declared, yet the children's capture took `&local_1`: "use of undeclared
    // identifier 'local_1'" when the generated Zig compiled.
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const code = try compile(a, &.{
        .{
            "Badge.ptsx",
            \\export function Badge({ children }: { children: JSX.Element }) {
            \\  return <span>{children}</span>;
            \\}
        },
        .{
            "Notes.ptsx",
            \\import { Publr } from "publr-jsx";
            \\import { Badge } from "./Badge.ptsx";
            \\export function Notes() {
            \\  const TONES: Record<string, string> = { good: "success", danger: "error" };
            \\  const state = Publr.reactive({ open: false });
            \\  return <div><Badge>{state.open ? "on" : "off"}</Badge></div>;
            \\}
        },
    }, "Notes");
    try std.testing.expect(std.mem.indexOf(u8, code, "local_1") == null);
}

const StatusTypes = struct {
    fn load(_: *anyopaque, _: std.mem.Allocator, _: []const u8, specifier: []const u8) pjsx.Error!?pjsx.TypeSource {
        if (!std.mem.eql(u8, specifier, "./Status.ptsx")) return null;
        return .{
            .filename = "Status.ptsx",
            .code =
            \\export const STATUS_TONES = ["neutral", "success", "error"] as const;
            \\export type StatusTone = (typeof STATUS_TONES)[number];
            ,
        };
    }
};

test "closed gap: `[] as Row[]` keeps its item fields when Row reads an imported type" {
    // Cloud's staff Projects page: `rows: [] as Row[]` in the state, `Row` with
    // `tone: StatusTone` from `@publr/ui/Status.ptsx`. The asserted type was read with no
    // resolver, so the rows lost their fields: "member \"name\" of a string".
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var context: u8 = 0;
    const module = try pjsx.compiler.createPjsxModule(a,
        \\import { Publr } from "publr-jsx";
        \\import type { StatusTone } from "./Status.ptsx";
        \\type Row = { name: string; tone: StatusTone };
        \\export function Projects({ rows }: { rows: Row[] }) {
        \\  const state = Publr.reactive({ rows: [] as Row[] });
        \\  return <ul>{state.rows.map((row) => <li>{row.name}</li>)}</ul>;
        \\}
    , "Projects.ptsx", .{
        .resolver = .{
            .context = &context,
            .load = StatusTypes.load,
        },
    });
    var irs = [_]*const pjsx.compiler.ModuleIR{module};
    var program = try pjsx.targets.zig.Program.init(a, &irs);
    program.request = pjsx.targets.zig.requestFields(struct {
        path: []const u8,
    });
    program.expressions_field = "publr_expressions";
    const code = program.listing(a, "Projects") catch |failure| {
        std.debug.print("\npjsx diagnostic: {s}\n", .{pjsx.lastError()});
        return failure;
    };
    try expectContains(code, "data-p-text=\\\"$row.name\\\"");
}

test "closed gap: a literal list prop whose items read state is redrawn as the state changes" {
    // Cloud's staff Projects page: `<SegmentedControl options={[{ …, pressed: state.only ===
    // "all" }, …]} />`. The server drew the chosen option, but the list crossed with no wire,
    // so the browser kept the first choice pressed after a click.
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const code = try compile(a, &.{
        .{
            "Choices.ptsx",
            \\export type Choice = { key: string; label: string; pressed: boolean };
            \\export function Choices({ options }: { options: Choice[] }) {
            \\  return <div>{options.map((option) => <button aria-pressed={option.pressed}>{option.label}</button>)}</div>;
            \\}
        },
        .{
            "Filter.ptsx",
            \\import { Publr } from "publr-jsx";
            \\import { Choices } from "./Choices.ptsx";
            \\export function Filter() {
            \\  const state = Publr.reactive({ only: "all" });
            \\  return <div><Choices options={[
            \\    { key: "all", label: "All", pressed: state.only === "all" },
            \\    { key: "held", label: "Held", pressed: state.only === "held" },
            \\  ]} /></div>;
            \\}
        },
    }, "Filter");
    try expectContains(code, ".publr_bind_options = \"$e_Filter_");
}

test "a translated message is a literal string wherever the call is" {
    // Dawid, 2026-12-16: only literal strings are messages. Cloud's staff Projects page wrote
    // `Publr.t(STATES[row.state].label)`: it rendered English, and its words never reached the
    // `.pot`. Refused in markup, in a helper the engine runs and in a browser handler alike.
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    try rejects(arena.allocator(), "Markup",
        \\import { Publr } from "publr-jsx";
        \\const STATES: Record<string, { label: string }> = { held: { label: "Held" } };
        \\export function Markup({ kind }: { kind: string }) {
        \\  return <p>{Publr.t(STATES[kind].label)}</p>;
        \\}
    , "Publr.t takes its texts as literal strings");
    try rejects(arena.allocator(), "Plural",
        \\import { Publr } from "publr-jsx";
        \\export function Plural({ count, other }: { count: number; other: string }) {
        \\  return <p>{Publr.tn("{count} project", other, count)}</p>;
        \\}
    , "Publr.tn takes its texts as literal strings");
    try rejects(arena.allocator(), "Handler",
        \\import { Publr } from "publr-jsx";
        \\export function Handler({ word }: { word: string }) {
        \\  const state = Publr.reactive({ said: "" });
        \\  const say = () => {
        \\    state.said = Publr.tx("button", `${word}!`);
        \\  };
        \\  return <button onClick={say}>{state.said}</button>;
        \\}
    , "Publr.tx takes its texts as literal strings");
}

test "a translated message may be a plain template, with its values free" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    _ = try lowers(arena.allocator(), "Free",
        \\import { Publr } from "publr-jsx";
        \\export function Free({ version, count }: { version: string; count: number }) {
        \\  return <p>{Publr.t(`Every project is current`)} {Publr.t("On Publr {version}", { version: version })} {Publr.tn("{count} project", "{count} projects", count)}</p>;
        \\}
    );
}

const GuideTypes = struct {
    fn load(_: *anyopaque, _: std.mem.Allocator, _: []const u8, specifier: []const u8) pjsx.Error!?pjsx.TypeSource {
        if (!std.mem.eql(u8, specifier, "./Guide.ptsx")) return null;
        return .{
            .filename = "Guide.ptsx",
            .code =
            \\export type StepCopy = { label: string; value: string };
            \\export type GuideStep = { title: string; copies: StepCopy[] };
            ,
        };
    }
};

test "closed gap: two lists of one imported item type declare its nested types once each" {
    // Cloud's DnsMove: `dnssecSteps: [] as GuideStep[]` and `nameserverSteps: [] as
    // GuideStep[]`, `GuideStep` with `copies: StepCopy[]`. Each list declared its nested
    // `CopiesItem` under the same name: "duplicate struct member name 'CopiesItem'".
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var context: u8 = 0;
    const module = try pjsx.compiler.createPjsxModule(a,
        \\import { Publr } from "publr-jsx";
        \\import type { GuideStep } from "./Guide.ptsx";
        \\type Row = { name: string; copies: { label: string; value: string }[] };
        \\export function Steps({ rows }: { rows: Row[] }) {
        \\  const state = Publr.reactive({ first: [] as GuideStep[], second: [] as GuideStep[] });
        \\  return <ul>
        \\    {state.first.map((step) => <li>{step.title}</li>)}
        \\    {state.second.map((step) => <li>{step.title}</li>)}
        \\    {rows.map((row) => <li>{row.name}</li>)}
        \\  </ul>;
        \\}
    , "Steps.ptsx", .{
        .resolver = .{
            .context = &context,
            .load = GuideTypes.load,
        },
    });
    var irs = [_]*const pjsx.compiler.ModuleIR{module};
    var program = try pjsx.targets.zig.Program.init(a, &irs);
    program.request = pjsx.targets.zig.requestFields(struct {
        path: []const u8,
    });
    program.expressions_field = "publr_expressions";
    const code = program.listing(a, "Steps") catch |failure| {
        std.debug.print("\npjsx diagnostic: {s}\n", .{pjsx.lastError()});
        return failure;
    };
    var declared: std.StringHashMapUnmanaged(void) = .empty;
    var lines = std.mem.splitScalar(u8, code, '\n');
    while (lines.next()) |line| {
        if (!std.mem.startsWith(u8, line, "pub const ")) continue;
        const rest = line["pub const ".len..];
        const name = rest[0 .. std.mem.indexOfScalar(u8, rest, ' ') orelse continue];
        if (declared.contains(name)) {
            std.debug.print("\n{s} is declared twice in:\n{s}\n", .{ name, code });
            return error.TestDuplicateDeclaration;
        }
        try declared.put(a, name, {});
    }
    try std.testing.expect(declared.contains("CopiesItem"));
}

const update_family =
    \\import { Publr } from "publr-jsx";
    \\export const state = Publr.reactive({ runs: "" });
    \\export function Update({ children }: { children?: JSX.Element }) { return <section><p>{state.runs}</p>{children}</section>; }
;

test "a family's state read beside its root lowers, naming the family's store" {
    // Cloud's project Details: `import { ProjectUpdate, state as update }`, `{update.runs}`
    // beside `<ProjectUpdate />`. A plain path lowered to `$runs` read the module's own store
    // (stayed at its first value); it names `update` now, and the browser takes the `update`
    // island the read's own island drew.
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // In a compiled expression, in a plain path, in a guard, in a row and through a binding.
    for ([_][]const u8{
        "<dd>{update.runs !== \"\" ? update.runs : \"-\"}</dd>",
        "<dd>{update.runs}</dd>",
        "{update.runs !== \"\" && <dd>On it</dd>}",
        "<ul>{state.names.map((name) => <li>{name} {update.runs}</li>)}</ul>",
        "<dd title={runs}>Release</dd>",
    }) |read| {
        const detail = try std.fmt.allocPrint(a,
            \\import {{ Publr }} from "publr-jsx";
            \\import {{ Update, state as update }} from "./Update.ptsx";
            \\export const state = Publr.reactive({{ names: [] as string[] }});
            \\export function Detail() {{
            \\  const runs = update.runs;
            \\  return <div>{s}<Update /></div>;
            \\}}
        , .{read});
        _ = compile(a, &.{
            .{ "Update.ptsx", update_family },
            .{ "Detail.ptsx", detail },
        }, "Detail") catch |failure| {
            std.debug.print("\n{s}\npjsx diagnostic: {s}\n", .{ read, pjsx.lastError() });
            return failure;
        };
    }
    // The plain read keeps the store's name.
    const plain = try compile(a, &.{
        .{ "Update.ptsx", update_family },
        .{
            "Detail.ptsx",
            \\import { Publr } from "publr-jsx";
            \\import { Update, state as update } from "./Update.ptsx";
            \\export const state = Publr.reactive({ name: "" });
            \\export function Detail() {
            \\  return <div><h1>{state.name}</h1><Update /><p>{update.runs}</p></div>;
            \\}
        },
    }, "Detail");
    try expectContains(plain, "$update::runs");
    try std.testing.expect(std.mem.indexOf(u8, plain, "\\\"$runs\\\"") == null);
}

test "a family's state read inside its root's children or in a part drawn there lowers" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // Between `<Update>` and `</Update>` is the family's island.
    const inside = compile(a, &.{
        .{ "Update.ptsx", update_family },
        .{
            "Detail.ptsx",
            \\import { Publr } from "publr-jsx";
            \\import { Update, state as update } from "./Update.ptsx";
            \\export const state = Publr.reactive({ name: "" });
            \\export const forget = () => { update.runs = ""; };
            \\export function Detail() {
            \\  return <div><h1>{state.name}</h1><button onClick={forget}>Forget</button><Update><dd>{update.runs !== "" ? update.runs : "-"}</dd></Update></div>;
            \\}
        },
    }, "Detail") catch |failure| {
        std.debug.print("\npjsx diagnostic: {s}\n", .{pjsx.lastError()});
        return failure;
    };
    try expectContains(inside, "// slot e_Detail_1: ({ update }) => ((update.runs !== \"\") ? update.runs : \"-\")");
    // The slot sits in Detail's store, made before Update's: in the browser it reads
    // `update` from the nearest `update` island around the binding, not from Detail's
    // scope, which has none (it threw `Cannot read properties of undefined`).
    var irs: std.ArrayList(*const pjsx.compiler.ModuleIR) = .empty;
    try irs.append(a, try pjsx.compiler.createPjsxModule(a, update_family, "Update.ptsx", .{}));
    try irs.append(a, try pjsx.compiler.createPjsxModule(a,
        \\import { Publr } from "publr-jsx";
        \\import { Update, state as update } from "./Update.ptsx";
        \\export const state = Publr.reactive({ name: "" });
        \\export function Detail() {
        \\  return <div><h1>{state.name}</h1><Update><dd>{update.runs !== "" ? `ran ${update.runs}` : "-"}</dd></Update></div>;
        \\}
    , "Detail.ptsx", .{}));
    var program = try pjsx.targets.zig.Program.init(a, irs.items);
    program.request = pjsx.targets.zig.requestFields(struct {
        path: []const u8,
    });
    program.expressions_field = "publr_expressions";
    _ = try program.listing(a, "Detail");
    const stores = try program.storesFile(a);
    try expectContains(stores,
        \\      e_Detail_1: ((run) => (scope) => run(new Proxy(scope, { get: (target, key) => key === "update" ? new Proxy({}, { get: (_, field) => typeof field === "string" ? target["update::" + field] : undefined }) : target[key] })))(({ update }) => ((update.runs !== "") ? `ran ${update.runs}` : "-")),
    );
    // A part that does not draw the root may be drawn inside it: only its callers know.
    _ = compile(a, &.{
        .{ "Update.ptsx", update_family },
        .{
            "Runs.ptsx",
            \\import { state as update } from "./Update.ptsx";
            \\export function Runs() { return <dd>{update.runs}</dd>; }
        },
    }, "Runs") catch |failure| {
        std.debug.print("\npjsx diagnostic: {s}\n", .{pjsx.lastError()});
        return failure;
    };
}

const shared_counter =
    \\import { Publr } from "publr-jsx";
    \\const { reactive } = Publr;
    \\export const counter = reactive({ runs: 0 });
    \\export function Shared() {
    \\  return <section><p>Shared: {counter.runs}</p><button onClick={() => { counter.runs = counter.runs + 1; }}>+1</button></section>;
    \\}
;
const local_counter =
    \\import { Publr } from "publr-jsx";
    \\const { state } = Publr;
    \\export function Local() {
    \\  const runs = state(0);
    \\  return <section><p>Local: {runs.value}</p><button onClick={() => { runs.value = runs.value + 1; }}>+1</button></section>;
    \\}
;
const pair_of_both =
    \\import { Shared, counter } from "./Shared.ptsx";
    \\import { Local } from "./Local.ptsx";
    \\export function Pair() {
    \\  return <div><Shared /> <Shared /><Local /> <Local /><p>Read beside: {counter.runs}</p></div>;
    \\}
;

test "state at a module's top level is the module's one store; a component's own values are its instance's" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var irs: std.ArrayList(*const pjsx.compiler.ModuleIR) = .empty;
    try irs.append(a, try pjsx.compiler.createPjsxModule(a, shared_counter, "Shared.ptsx", .{}));
    try irs.append(a, try pjsx.compiler.createPjsxModule(a, local_counter, "Local.ptsx", .{}));
    try irs.append(a, try pjsx.compiler.createPjsxModule(a, pair_of_both, "Pair.ptsx", .{}));
    var program = try pjsx.targets.zig.Program.init(a, irs.items);
    program.request = pjsx.targets.zig.requestFields(struct {
        path: []const u8,
    });
    program.expressions_field = "publr_expressions";
    const shared = try program.listing(a, "Shared");
    const local = try program.listing(a, "Local");
    const pair = try program.listing(a, "Pair");
    const stores = try program.storesFile(a);
    // Each `<Shared />` is an island of the one `shared` store; each `<Local />` has its own.
    try expectContains(shared, "<section data-p-store=\\\"shared\\\"");
    try expectContains(local, "<section data-p-store=\\\"local\\\"");
    try expectContains(local, "data-p-text=\\\"$runs\\\"");
    // The read beside names the module's store, wherever it sits.
    try expectContains(pair, "data-p-text=\\\"$shared::runs\\\"");
    try expectContains(stores, "Publr.createModuleStore(\"shared\", () => {\n  const counter = Publr.reactive({ runs: 0 });");
    try expectContains(stores, "    state: counter,");
    try expectContains(stores, "Publr.createLocalStore(\"local\", () => {");
    try expectContains(stores, "const own = Publr.reactive({ runs: 0 });");
    // The handlers written in place run as the stores' actions.
    try expectContains(shared, "data-p-on=\\\"click:onClick2\\\"");
    try expectContains(stores, "const onClick2 = () => { own.runs = own.runs + 1; };");
    try expectContains(stores, "const onClick2 = () => { counter.runs = counter.runs + 1; };");
}

test "a component's own value is read and written as `.value`, and kept with Publr.state alone" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    try rejects(arena.allocator(), "Bare",
        \\import { Publr } from "publr-jsx";
        \\export function Bare() {
        \\  const runs = Publr.state(0);
        \\  return <p title={runs}>{runs.value}</p>;
        \\}
    , "`runs` is a component's own value: read and write it as `runs.value`");
    try rejects(arena.allocator(), "Both",
        \\import { Publr } from "publr-jsx";
        \\export function Both() {
        \\  const runs = Publr.state(0);
        \\  const state = Publr.reactive({ open: false });
        \\  return <p>{runs.value}{state.open}</p>;
        \\}
    , "with `Publr.state\\(…\\)` or with one `Publr.reactive");
    // Two values of one component: one store of its own, each value a field.
    const code = try lowers(arena.allocator(), "Two",
        \\import { Publr } from "publr-jsx";
        \\export function Two({ start = 0 }: { start?: number }) {
        \\  const runs = Publr.state(start);
        \\  const open = Publr.state(false);
        \\  return <button aria-expanded={open.value} onClick={() => { open.value = !open.value; runs.value += 1; }}>{runs.value}</button>;
        \\}
    );
    try expectContains(code, "data-p-store=\\\"two\\\"");
    try expectContains(code, "data-p-bind=\\\"aria-expanded:$open\\\"");
}

test "a ref a component keeps in its body is its own store's" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var irs: std.ArrayList(*const pjsx.compiler.ModuleIR) = .empty;
    try irs.append(a, try pjsx.compiler.createPjsxModule(a,
        \\import { Publr } from "publr-jsx";
        \\export function Copy({ text }: { text: string }) {
        \\  const copied = Publr.state(false);
        \\  const hidden = Publr.ref();
        \\  const copy = () => { copied.value = (hidden.current as HTMLElement | null) !== null && text !== ""; };
        \\  return <span><button onClick={copy}>{copied.value ? "Copied" : "Copy"}</button><span ref={hidden}>{text}</span></span>;
        \\}
    , "Copy.ptsx", .{}));
    var program = try pjsx.targets.zig.Program.init(a, irs.items);
    const code = try program.listing(a, "Copy");
    try expectContains(code, "data-p-ref=\\\"hidden\\\"");
    const stores = try program.storesFile(a);
    try expectContains(stores, "const hidden = Publr.ref();");
    try expectContains(stores, "\"hidden\": hidden");
}

const menu_root =
    \\import { Publr } from "publr-jsx";
    \\const { state, context } = Publr;
    \\export const MenuContext = context<{ open: State<boolean> }>();
    \\export function Menu({ startOpen = false, children }: { startOpen?: boolean; children?: JSX.Element }) {
    \\  const open = state(startOpen);
    \\  const clicks = state(0);
    \\  const trigger = Publr.ref();
    \\  let opened = 0;
    \\  const toggle = () => { open.value = !open.value; clicks.value++; opened++; };
    \\  Publr.effect(() => { if (open.value) (trigger.current as HTMLElement | null)?.focus(); });
    \\  return <div class="menu"><MenuContext value={{ open, clicks, toggle, trigger }}>{children}</MenuContext></div>;
    \\}
;
const menu_trigger =
    \\import { MenuContext } from "./Menu.ptsx";
    \\export function MenuTrigger({ children }: { children?: JSX.Element }) {
    \\  const { open, toggle, trigger } = MenuContext.use();
    \\  return <button ref={trigger} aria-expanded={open.value} onClick={toggle}>{children}</button>;
    \\}
;
const menu_content =
    \\import { MenuContext } from "./Menu.ptsx";
    \\export function MenuContent({ children }: { children?: JSX.Element }) {
    \\  const menu = MenuContext.use();
    \\  return <ul hidden={!menu.open.value}>{children}</ul>;
    \\}
;
const two_menus =
    \\import { Menu } from "./Menu.ptsx";
    \\import { MenuTrigger } from "./MenuTrigger.ptsx";
    \\import { MenuContent } from "./MenuContent.ptsx";
    \\export function Two() {
    \\  return <main><Menu><MenuTrigger>A</MenuTrigger><MenuContent><li>a</li></MenuContent></Menu><Menu startOpen><MenuTrigger>B</MenuTrigger><MenuContent><li>b</li><Menu><MenuTrigger>C</MenuTrigger></Menu></MenuContent></Menu></main>;
    \\}
;

test "a context's root keeps a store for each one drawn; the parts read the nearest root's" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var irs: std.ArrayList(*const pjsx.compiler.ModuleIR) = .empty;
    try irs.append(a, try pjsx.compiler.createPjsxModule(a, menu_root, "Menu.ptsx", .{}));
    try irs.append(a, try pjsx.compiler.createPjsxModule(a, menu_trigger, "MenuTrigger.ptsx", .{}));
    try irs.append(a, try pjsx.compiler.createPjsxModule(a, menu_content, "MenuContent.ptsx", .{}));
    try irs.append(a, try pjsx.compiler.createPjsxModule(a, two_menus, "Two.ptsx", .{}));
    var program = try pjsx.targets.zig.Program.init(a, irs.items);
    program.request = pjsx.targets.zig.requestFields(struct {
        path: []const u8,
    });
    program.expressions_field = "publr_expressions";
    const root = try program.listing(a, "Menu");
    const trigger = try program.listing(a, "MenuTrigger");
    const content = try program.listing(a, "MenuContent");
    const stores = try program.storesFile(a);
    // Each root's element carries a store of its own; the parts name the root's store,
    // which the browser finds as the nearest root around them.
    try expectContains(root, "<div data-p-store=\\\"menu\\\"");
    try expectContains(trigger, "menu::open");
    try expectContains(trigger, "data-p-on=\\\"click:toggle\\\"");
    try expectContains(content, "menu::open");
    try expectContains(stores, "Publr.createContextStore(\"menu\", ");
    try expectContains(stores, "const MenuContext = Publr.reactive({ open: undefined, clicks: 0 });");
    try expectContains(stores, "let opened = 0;");
    try expectContains(stores, "}, \"MenuContext\");");
    try std.testing.expect(std.mem.indexOf(u8, stores, "createModuleStore(\"menu\"") == null);
}

const dropdown_root =
    \\import { Publr } from "publr-jsx";
    \\const { state, context } = Publr;
    \\export const DropdownContext = context<{ open: State<boolean> }>();
    \\export function Dropdown({ children }: { children?: JSX.Element }) {
    \\  const open = state(false);
    \\  return <DropdownContext value={{ open }}>{children}</DropdownContext>;
    \\}
;

const DropdownSource = struct {
    fn load(_: *anyopaque, _: std.mem.Allocator, _: []const u8, specifier: []const u8) pjsx.Error!?pjsx.TypeSource {
        if (!std.mem.eql(u8, specifier, "./Dropdown.ptsx")) return null;
        return .{
            .filename = "Dropdown.ptsx",
            .code = dropdown_root,
        };
    }
};

test "a context's provider with no element of its own draws a box that takes no room; a part's own handler reads the nearest root's" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const part =
        \\import { DropdownContext } from "./Dropdown.ptsx";
        \\export function DropdownTrigger({ children }: { children?: JSX.Element }) {
        \\  const { open } = DropdownContext.use();
        \\  return <button aria-expanded={open.value} onClick={() => { open.value = !open.value; }}>{children}</button>;
        \\}
    ;
    var context: u8 = 0;
    const resolver: pjsx.TypeResolver = .{
        .context = &context,
        .load = DropdownSource.load,
    };
    var irs: std.ArrayList(*const pjsx.compiler.ModuleIR) = .empty;
    try irs.append(a, try pjsx.compiler.createPjsxModule(a, dropdown_root, "Dropdown.ptsx", .{
        .resolver = resolver,
    }));
    try irs.append(a, try pjsx.compiler.createPjsxModule(a, part, "DropdownTrigger.ptsx", .{
        .resolver = resolver,
    }));
    var program = try pjsx.targets.zig.Program.init(a, irs.items);
    program.request = pjsx.targets.zig.requestFields(struct {
        path: []const u8,
    });
    program.expressions_field = "publr_expressions";
    const root = try program.listing(a, "Dropdown");
    const trigger = try program.listing(a, "DropdownTrigger");
    const stores = try program.storesFile(a);
    try expectContains(root, "<div data-p-store=\\\"dropdown\\\" style=\\\"display:contents\\\"");
    try expectContains(trigger, "aria-expanded:$dropdown::open");
    try expectContains(trigger, "data-p-on=\\\"click:onClick");
    try expectContains(stores, "Publr.createContextStore(\"dropdown\", ");
    // The part's handler runs in a store of its own, reading the nearest root's.
    try expectContains(stores, "Publr.createLocalStore(\"dropdown-trigger\", ({ above }) => {");
    try expectContains(stores, "const DropdownContext = above(\"dropdown\");");
}

test "a context is refused where it cannot work" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // A value of its own: the root provides it.
    try std.testing.expectError(error.Pjsx, pjsx.compiler.createPjsxModule(a,
        \\import { Publr } from "publr-jsx";
        \\export const state = Publr.context({ open: false });
        \\export function Menu({ children }: { children?: JSX.Element }) { return <div>{children}</div>; }
    , "Menu.ptsx", .{}));
    // Declared but not provided.
    try std.testing.expectError(error.Pjsx, pjsx.compiler.createPjsxModule(a,
        \\import { Publr } from "publr-jsx";
        \\export const MenuContext = Publr.context();
        \\export function Menu({ children }: { children?: JSX.Element }) { return <div>{children}</div>; }
    , "Menu.ptsx", .{}));
    // A provided function that reads the props.
    try std.testing.expectError(error.Pjsx, pjsx.compiler.createPjsxModule(a,
        \\import { Publr } from "publr-jsx";
        \\export const MenuContext = Publr.context();
        \\export function Menu({ label, children }: { label: string; children?: JSX.Element }) {
        \\  const say = () => console.log(label);
        \\  return <MenuContext value={{ say }}><div>{children}</div></MenuContext>;
        \\}
    , "Menu.ptsx", .{}));
    // `use()` away from the top of a component's body.
    try std.testing.expectError(error.Pjsx, pjsx.compiler.createPjsxModule(a,
        \\import { MenuContext } from "./Menu.ptsx";
        \\export function Part() {
        \\  const read = () => MenuContext.use();
        \\  return <b onClick={read}>x</b>;
        \\}
    , "Part.ptsx", .{}));
}

test "a component's own store carries the module's constants and helpers its handlers read" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const source =
        \\import { Publr } from "publr-jsx";
        \\const navigation = Publr.stores.navigation;
        \\const shared = Publr.createStore("pane", () => ({ state: { on: false } }));
        \\const PREFIX = "#";
        \\function label(id: number) { return PREFIX + id; }
        \\export function Picker() {
        \\  const picked = Publr.state("");
        \\  const pick = () => { navigation.pickMedia({ label: label(1) }); picked.value = "x"; };
        \\  return <button onClick={pick}>{picked.value}</button>;
        \\}
    ;
    var irs: std.ArrayList(*const pjsx.compiler.ModuleIR) = .empty;
    try irs.append(a, try pjsx.compiler.createPjsxModule(a, source, "Picker.ptsx", .{}));
    var program = try pjsx.targets.zig.Program.init(a, irs.items);
    const stores = try program.storesFile(a);
    try expectContains(stores, "const navigation = Publr.stores.navigation;");
    try expectContains(stores, "const PREFIX = \"#\";");
    try expectContains(stores, "function label(id) { return PREFIX + id; }");
    // The shared store is made once, as the module loads, never again in the factory.
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, stores, "createStore(\"pane\""));
}
