// The render runtime as JavaScript (`targets/render_js.zig`): what `runtime/server.zig` and
// `runtime/values.zig` give the `zig` target's render, the same meaning. It runs after the
// program's compiled expressions (`Program.serverFile`: `views`, `publrLookup`, `publrFill`),
// in the host's script engine. The host answers `__publr_classes(parts)` (the class stack
// merged with the page's class book); a page in a language sets `__publr_messages`.

// -- types: what a declared type gives a value it fills --

const T = (() => {
  const kinds = {};
  const make = (kind, extra) => Object.assign({ kind }, extra);
  kinds.any = make("any");
  kinds.string = make("string");
  kinds.number = make("number");
  kinds.boolean = make("boolean");
  kinds.optional = (child) => make("optional", { child });
  kinds.slice = (child) => make("slice", { child });
  kinds.enumeration = (tags) => make("enumeration", { tags });
  // A struct: its fields as `[name, type, default?]`, read on first use (a module's types
  // may name each other in any order), and its functions and constants.
  kinds.structure = (fields, decls) => {
    const type = Object.create(null);
    Object.defineProperties(type, Object.getOwnPropertyDescriptors(decls));
    let read = null;
    Object.defineProperty(type, "$fields", { get: () => (read ??= fields()) });
    Object.defineProperty(type, "kind", { value: "struct" });
    return type;
  };
  const isNode = (value) => value instanceof rtNode;
  const convert = (type, value) => {
    if (type === undefined || type === null) return value;
    switch (type.kind) {
      case "optional":
        return value === null || value === undefined ? null : convert(type.child, value);
      case "string":
        return value === null || value === undefined ? "" : value;
      case "slice":
        return Array.isArray(value) ? value.map((item) => convert(type.child, item)) : value;
      case "struct":
        return value !== null && typeof value === "object" && !isNode(value) && !Array.isArray(value)
          ? kinds.fill(type, value)
          : value;
      default:
        return value;
    }
  };
  // A literal coerced to a struct: every field it gives, converted to the field's type, and
  // the default of every field it leaves out.
  kinds.fill = (type, value) => {
    if (!type || type.kind !== "struct") return value;
    if (value instanceof Instance || isNode(value)) return value;
    const filled = {};
    for (const [name, fieldType, fallback] of type.$fields) {
      const given = value === null || value === undefined ? undefined : value[name];
      if (given !== undefined) filled[name] = convert(fieldType, given);
      else if (fallback) filled[name] = fallback();
      else if (fieldType && fieldType.kind === "optional") filled[name] = null;
    }
    return filled;
  };
  kinds.array = (type, items) => items.map((item) => convert(type, item));
  kinds.convert = convert;
  kinds.field = (type, name) => {
    if (!type || type.kind !== "struct") return kinds.any;
    for (const [field, fieldType] of type.$fields) if (field === name) return fieldType;
    return kinds.any;
  };
  kinds.info = (type) => ({
    pointer: { child: type && type.kind === "slice" ? type.child : kinds.any },
    optional: { child: type && type.kind === "optional" ? type.child : kinds.any },
  });
  kinds.has = (type, name) => {
    if (type === kinds.request) return true;
    if (!type || type.kind !== "struct") return false;
    return type.$fields.some(([field]) => field === name);
  };
  kinds.request = make("any");
  return kinds;
})();

// -- writers --

class Writer {
  constructor() {
    this.parts = [];
    this.writer = this;
  }
  writeAll(text) {
    this.parts.push(text);
  }
  writeByte(char) {
    this.parts.push(typeof char === "number" ? String.fromCharCode(char) : char);
  }
  print(format, args) {
    this.parts.push(rtFormat(format, args));
  }
  written() {
    return this.parts.join("");
  }
}

// Counts what would be written: a node's emptiness.
class Counting {
  constructor() {
    this.count = 0;
    this.writer = this;
  }
  writeAll(text) {
    this.count += text.length;
  }
  writeByte() {
    this.count += 1;
  }
  print(format, args) {
    this.count += rtFormat(format, args).length;
  }
}

// `std.fmt.allocPrint`'s `{s}` and `{d}`.
const rtFormat = (format, args) => {
  let index = 0;
  return format.replace(/\{\{|\}\}|\{([sdt]?)\}/g, (whole) => {
    if (whole === "{{") return "{";
    if (whole === "}}") return "}";
    return String(args[index++]);
  });
};

const std = {
  Io: {
    Writer: {
      Allocating: { init: () => new Writer() },
    },
  },
};

// -- nodes: markup a caller hands a component --

class rtNode {
  constructor(raw, draw) {
    this.raw = raw;
    this.draw = draw;
  }
  render(w, arena, options) {
    if (this.raw !== null) return w.writeAll(this.raw);
    return this.draw(w, arena, options?.request ?? null, options?.family ?? null);
  }
  is_empty(arena, options) {
    if (this.raw !== null) return this.raw.length === 0;
    const set = options?.templates ?? null;
    if (set) set.probing += 1;
    const probe = new Counting();
    try {
      this.render(probe, arena, {});
    } catch {
      return false;
    } finally {
      if (set) set.probing -= 1;
    }
    return probe.count === 0;
  }
}

class Templates {
  constructor() {
    this.written = new Set();
    this.probing = 0;
  }
}

class Instance {
  constructor(state, props) {
    this.state = state;
    this.props = props;
    this.json = null;
    this.state_json = null;
  }
  text() {
    if (this.json !== null) return this.json;
    this.json = '{"state":' + this.state_text() + ',"props":' + rtObject(this.props) + "}";
    return this.json;
  }
  state_text() {
    if (this.state_json === null) this.state_json = rtObject(this.state);
    return this.state_json;
  }
}

class Json {
  constructor(text) {
    this.text = text;
  }
}

// A value an expression answered, tagged as the server reads it back (`values.zig`).
class Value {
  constructor(tag, value, parsed) {
    this.tag = tag;
    this.text = value;
    // An array or object's value as parsed, kept beside its JSON: rows and members are read
    // from it, never parsed again for every field; its JSON is written only when asked.
    this.parsed = parsed;
  }
  get value() {
    if (this.text === undefined && this.parsed !== undefined) this.text = JSON.stringify(this.parsed);
    return this.text;
  }
}

const isList = (value) =>
  value.parsed !== undefined ? Array.isArray(value.parsed) : value.text[0] === "[";

const parsedOf = (value) => {
  if (value.parsed === undefined) value.parsed = JSON.parse(value.text);
  return value.parsed;
};
const undefinedValue = new Value("undefined", undefined);
const nullValue = new Value("null", null);

// -- JSON as the Zig render writes it --

const zigNumber = (number) => String(number);

// A Zig value as `std.json` writes it: strings, numbers, booleans, null, arrays and structs.
const writeJson = (value) => {
  if (value === null || value === undefined) return "null";
  if (value instanceof Json) return value.text;
  if (value instanceof Value) {
    switch (value.tag) {
      case "undefined":
      case "null":
        return "null";
      case "boolean":
        return value.value ? "true" : "false";
      case "number":
        return zigNumber(value.value);
      case "string":
        return JSON.stringify(value.value);
      default:
        return value.value;
    }
  }
  if (value instanceof rtNode) return value.is_empty(null, {}) ? "null" : "true";
  if (typeof value === "number") return zigNumber(value);
  if (typeof value === "string" || typeof value === "boolean") return JSON.stringify(value);
  if (Array.isArray(value)) return "[" + value.map(writeJson).join(",") + "]";
  if (typeof value === "object") {
    return "{" + Object.keys(value).map((key) => JSON.stringify(key) + ":" + writeJson(value[key])).join(",") + "}";
  }
  return "null";
};

// A state or scope as a JSON object: an absent optional is left out.
const rtObject = (fields) => {
  const parts = [];
  for (const key of Object.keys(fields)) {
    const value = fields[key];
    if (value === null || value === undefined) continue;
    parts.push(JSON.stringify(key) + ":" + writeJson(value));
  }
  return "{" + parts.join(",") + "}";
};

// -- the expressions --

const tables = new Map();
let lastModule;
let lastState;
let lastTable;

const parseAnswer = (answer) => {
  const text = answer.trim();
  if (text.length === 0 || text === "undefined") return undefinedValue;
  if (text === "null") return nullValue;
  if (text === "true") return new Value("boolean", true);
  if (text === "false") return new Value("boolean", false);
  switch (text[0]) {
    case '"':
      return new Value("string", JSON.parse(text));
    case "[":
    case "{":
      return new Value("json", text);
    default: {
      const number = Number(text);
      return Number.isNaN(number) && text !== "NaN" ? undefinedValue : new Value("number", number);
    }
  }
};

const fromParsed = (value) => {
  if (value === null) return nullValue;
  if (typeof value === "boolean") return new Value("boolean", value);
  if (typeof value === "number") return new Value("number", value);
  if (typeof value === "string") return new Value("string", value);
  return new Value("json", undefined, value);
};

const truthy = (value) => {
  switch (value.tag) {
    case "undefined":
    case "null":
      return false;
    case "boolean":
      return value.value;
    case "number":
      return value.value !== 0 && !Number.isNaN(value.value);
    case "string":
      return value.value.length !== 0;
    default:
      return true;
  }
};

const escape = (text) => {
  let out = "";
  for (const char of String(text)) {
    switch (char) {
      case "&":
        out += "&amp;";
        break;
      case "<":
        out += "&lt;";
        break;
      case ">":
        out += "&gt;";
        break;
      case '"':
        out += "&quot;";
        break;
      case "'":
        out += "&#39;";
        break;
      default:
        out += char;
    }
  }
  return out;
};

const rtNeedsBase = (base, value) => {
  if (base.length === 0 || value.length === 0 || value[0] !== "/") return false;
  if (value.length > 1 && value[1] === "/") return false;
  if (!value.startsWith(base)) return true;
  const rest = value.slice(base.length);
  return !(rest.length === 0 || rest[0] === "/" || rest[0] === "?" || rest[0] === "#");
};

// The value a typed prop is read into from an expression's answer (`values.into`).
const valueInto = (type, value) => {
  switch (type?.kind) {
    case "optional":
      return value.tag === "undefined" || value.tag === "null" ? null : valueInto(type.child, value);
    case "boolean":
      return truthy(value);
    case "number":
      return value.tag === "number" ? value.value : value.tag === "boolean" ? (value.value ? 1 : 0) : NaN;
    case "enumeration":
      if (value.tag === "string" && type.tags.includes(value.value)) return value.value;
      throw new Error("InvalidEnumTag");
    case "string":
      switch (value.tag) {
        case "undefined":
        case "null":
          return "";
        case "boolean":
          return value.value ? "true" : "false";
        case "number":
          return String(value.value);
        default:
          return value.value;
      }
    default:
      if (value.tag === "json") return T.convert(type, JSON.parse(value.value));
      if (type?.kind === "any") return value;
      throw new Error("UnexpectedToken");
  }
};

// -- the slot merge (`asChild`), as `server.zig` has it --

const isTagStart = (char) => (char >= "a" && char <= "z") || (char >= "A" && char <= "Z");
const isSpace = (char) => char === " " || char === "\t" || char === "\n" || char === "\r" || char === "\f" || char === "\v";

const rootAttrInsertPos = (html) => {
  let i = 0;
  while (i < html.length) {
    if (html[i] === "<" && i + 1 < html.length && isTagStart(html[i + 1])) break;
    i += 1;
  }
  if (i >= html.length) return null;
  let j = i + 1;
  let quote = "";
  while (j < html.length) {
    const char = html[j];
    if (quote !== "") {
      if (char === quote) quote = "";
    } else if (char === '"' || char === "'") {
      quote = char;
    } else if (char === ">") break;
    j += 1;
  }
  if (j >= html.length) return null;
  return j > 0 && html[j - 1] === "/" ? j - 1 : j;
};

const rootAttrRange = (html, name) => {
  const close = rootAttrInsertPos(html);
  if (close === null) return null;
  let i = 1;
  while (i < close && !isSpace(html[i]) && html[i] !== "/") i += 1;
  while (i < close) {
    const start = i;
    while (i < close && isSpace(html[i])) i += 1;
    if (i >= close || html[i] === "/") break;
    const nameStart = i;
    while (i < close && !isSpace(html[i]) && html[i] !== "=" && html[i] !== "/") i += 1;
    const attrName = html.slice(nameStart, i);
    while (i < close && isSpace(html[i])) i += 1;
    if (i < close && html[i] === "=") {
      i += 1;
      while (i < close && isSpace(html[i])) i += 1;
      if (i < close && (html[i] === '"' || html[i] === "'")) {
        const quote = html[i];
        i += 1;
        while (i < close && html[i] !== quote) i += 1;
        if (i < close) i += 1;
      } else {
        while (i < close && !isSpace(html[i])) i += 1;
      }
    }
    if (attrName === name) return { start, end: i };
  }
  return null;
};

const splice = (html, at, insertion) => html.slice(0, at) + insertion + html.slice(at);
const replaceRange = (html, range, replacement) => html.slice(0, range.start) + replacement + html.slice(range.end);

const encodedAttrValue = (attribute) => {
  const quoteAt = attribute.search(/["']/);
  if (quoteAt < 0) return "";
  const end = attribute.lastIndexOf(attribute[quoteAt]);
  return end > quoteAt ? attribute.slice(quoteAt + 1, end) : "";
};

const attrCond = (name, value) => {
  const w = new Writer();
  rt.write_attr_cond(w, name, value);
  return w.written();
};

const mergeSlotAttr = (html, name, value) => {
  const attribute = attrCond(name, value);
  if (attribute.length === 0) return html;
  const existing = rootAttrRange(html, name);
  if (existing === null) {
    const at = rootAttrInsertPos(html);
    return at === null ? html : splice(html, at, attribute);
  }
  let separator;
  if (name === "class") separator = " ";
  else if (name === "style" || name === "data-p-on" || name === "data-p-ref" || name === "data-p-bind") separator = ";";
  else return replaceRange(html, existing, attribute);
  const previous = encodedAttrValue(html.slice(existing.start, existing.end));
  const next = encodedAttrValue(attribute);
  if (next.length === 0) return html;
  return replaceRange(html, existing, " " + name + '="' + previous + (previous.length === 0 ? "" : separator) + next + '"');
};

const slotMergeBase = (html) => {
  let base = 0;
  for (;;) {
    let i = base;
    while (i < html.length && !(html[i] === "<" && i + 1 < html.length && isTagStart(html[i + 1]))) i += 1;
    if (i >= html.length) return base;
    const slice = html.slice(i);
    const close = rootAttrInsertPos(slice);
    if (close === null) return i;
    const openTag = slice.slice(0, close);
    const transparent = openTag.includes("data-component=") && openTag.includes("display:contents");
    if (!transparent) return i;
    let j = close;
    while (j < slice.length && slice[j] !== ">") j += 1;
    if (j >= slice.length) return i;
    base = i + j + 1;
  }
};

const spliceAttrs = (html, attrs) => {
  let merged = html;
  for (const attr of attrs) {
    if (attr.name === "data-p-on" || attr.name === "data-p-ref" || attr.name === "data-p-bind") {
      merged = mergeSlotAttr(merged, attr.name, attr.value);
      continue;
    }
    const at = rootAttrInsertPos(merged);
    if (at === null) return merged;
    let run = " " + attr.name;
    if (attr.value !== null && attr.value !== undefined) run += '="' + escape(attr.value) + '"';
    if (rootAttrRange(merged, attr.name) === null) merged = splice(merged, at, run);
  }
  return merged;
};

const latinCased = (code, upper) => {
  if (code < 0x80) {
    const char = String.fromCharCode(code);
    return (upper ? char.toUpperCase() : char.toLowerCase()).charCodeAt(0);
  }
  if (code >= 0xc0 && code <= 0xfe && code !== 0xd7 && code !== 0xf7) {
    const isUpper = code <= 0xde;
    if (upper && !isUpper && code !== 0xdf) return code - 0x20;
    if (!upper && isUpper) return code + 0x20;
    return code;
  }
  if (code >= 0x0100 && code <= 0x017e && code !== 0x0130 && code !== 0x0131 && code !== 0x0138 && code !== 0x0149) {
    const oddCapital = (code >= 0x0139 && code <= 0x0148) || (code >= 0x0179 && code <= 0x017e);
    const isUpper = oddCapital ? code % 2 === 1 : code % 2 === 0;
    if (upper && !isUpper) return code - 1;
    if (!upper && isUpper) return code + 1;
  }
  return code;
};

// -- the runtime the render calls --

const rt = {
  request_module: { Request: T.request },
  Node: T.any,
  Value: T.any,
  Family: T.any,
  Placeholder: T.structure(() => [["name", T.string], ["value", T.string]], {}),
  Json: Object.assign(T.structure(() => [["text", T.string]], {}), { make: (fields) => new Json(fields.text) }),
  Templates,
  modules: null,

  escape: (w, text) => w.writeAll(escape(text)),
  concat: (_arena, parts) => parts.join(""),
  cat: (left, right) => (typeof left === "string" ? left + right : left.concat(right)),
  rem: (left, right) => rt.number_rem(left, right),
  index_of: (haystack, needle) => {
    const at = haystack.indexOf(needle);
    return at < 0 ? null : at;
  },
  format: (format, args) => rtFormat(format, args),
  json: (value) => writeJson(value),
  panic: (message) => {
    throw new Error(message);
  },
  unreachable: () => {
    throw new Error("unreachable");
  },
  error_value: (name) => new Error(name),
  raise: (failure) => {
    throw failure instanceof Error ? failure : new Error(String(failure));
  },

  write_number: (w, number) => w.writeAll(String(number)),
  number_to_string: (_arena, number) => String(number),
  number_min: (left, right) => Math.min(left, right),
  number_max: (left, right) => Math.max(left, right),
  number_rem: (left, right) => {
    if (Number.isNaN(left) || Number.isNaN(right) || !Number.isFinite(left) || right === 0) return NaN;
    if (!Number.isFinite(right) || left === 0) return left;
    return left % right;
  },

  translate: (_arena, translator, message) => {
    const count = message.count ?? undefined;
    const found = translator ? publrLookup(message.domain ?? "", message.context ?? "", message.id, count) : null;
    const source = (message.plural ?? "").length > 0 && count !== undefined && count !== 1 ? message.plural : message.id;
    const values = {};
    for (const placeholder of message.values ?? []) values[placeholder.name] = placeholder.value;
    return publrFill(found ?? source, values, count);
  },

  raw: (html) => new rtNode(html, null),
  empty_node: new rtNode("", null),
  block: (capture, body) => new rtNode(null, (w, arena, _request, family) => body.render(capture, w, arena, family)),
  viewed: (capture, body) => new rtNode(null, (w, arena, request) => body.render(capture, w, arena, request)),
  render_to_string: (arena, node) => {
    if (node.raw !== null) return node.raw;
    const out = new Writer();
    node.render(out, arena, {});
    return out.written();
  },
  prop_array: (type, _arena, source) => {
    if (source instanceof Value) return valueInto(type, source);
    return T.convert(type, source);
  },
  prop_default: (type, name) => {
    for (const [field, , fallback] of type.$fields) if (field === name && fallback) return fallback();
    return null;
  },

  write_url_base: (w, base) => w.writeAll(base),
  write_url_base_for: (w, base, value) => {
    if (rtNeedsBase(base, value)) w.writeAll(base);
  },
  needs_base: rtNeedsBase,

  merge_classes: (_arena, parts) => globalThis.__publr_classes(parts),
  write_merged: (w, _arena, parts) => w.writeAll(escape(globalThis.__publr_classes(parts))),
  first_template: (templates, id) => {
    if (templates === null || templates === undefined) return true;
    if (templates.probing > 0) return true;
    if (templates.written.has(id)) return false;
    templates.written.add(id);
    return true;
  },
  write_wire_attr: (w, name, wires) => {
    let any = false;
    for (const wire of wires) {
      if (wire.value === null || wire.value === undefined) continue;
      w.writeAll(any ? ";" : " " + name + '="');
      any = true;
      w.writeAll(escape(wire.prefix));
      w.writeAll(escape(wire.value));
    }
    if (any) w.writeAll('"');
  },
  slot_argument: (arena, wire, value) => {
    if (wire !== null && wire !== undefined) return wire;
    if (value instanceof rtNode) return value.is_empty(arena, {}) ? "null" : "true";
    if (value === null || value === undefined) return "undefined";
    return writeJson(value);
  },
  slot_nullable: (arena, wire, value) => {
    if (wire !== null && wire !== undefined) return wire;
    return value === null || value === undefined ? "null" : rt.slot_argument(arena, null, value);
  },
  style_text: (_arena, pairs) => {
    const parts = [];
    for (const [name, value] of pairs) {
      if (value === null || value === undefined || value.length === 0) continue;
      parts.push(name + ":" + value);
    }
    return parts.length > 0 ? parts.join(";") : null;
  },
  join_optionals: (_arena, values, separator) => {
    const present = values.filter((value) => value !== null && value !== undefined && value.length > 0);
    return present.length > 0 ? present.join(separator) : null;
  },
  invert_wire: (_arena, wire) => {
    if (wire === null || wire === undefined) return null;
    return wire.startsWith("not ") ? wire.slice(4) : "not " + wire;
  },
  write_attr_cond: (w, name, value) => {
    if (value === null || value === undefined) return;
    if (typeof value === "boolean") {
      if (value) w.writeAll(" " + name);
      return;
    }
    w.writeAll(" " + name + '="');
    w.writeAll(typeof value === "number" ? String(value) : escape(value));
    w.writeAll('"');
  },
  initials: (_arena, name) => {
    const words = String(name).split(/[ \t\n\r]+/).filter((word) => word.length > 0).slice(0, 2);
    return words
      .map((word) => {
        const first = [...word][0];
        return first >= "a" && first <= "z" ? first.toUpperCase() : first;
      })
      .join("");
  },
  cased: (_arena, text, upper) => String.fromCodePoint(...[...text].map((char) => latinCased(char.codePointAt(0), upper))),
  trimmed: (text) => text.replace(/^[ \t\r\n\v\f]+|[ \t\r\n\v\f]+$/g, ""),
  gravatar_url: (_arena, email, size) => gravatarUrl(email ?? "", size),
  write_seed_string: (w, text) => {
    let out = "&quot;";
    for (const char of text) {
      const code = char.charCodeAt(0);
      switch (char) {
        case "\\":
          out += "\\\\";
          break;
        case '"':
          out += "\\&quot;";
          break;
        case "\n":
          out += "\\n";
          break;
        case "\r":
          out += "\\r";
          break;
        case "\t":
          out += "\\t";
          break;
        case "&":
          out += "&amp;";
          break;
        case "<":
          out += "&lt;";
          break;
        case ">":
          out += "&gt;";
          break;
        case "'":
          out += "&#39;";
          break;
        default:
          out += code < 0x20 ? "\\u" + code.toString(16).padStart(4, "0") : char;
      }
    }
    w.writeAll(out + "&quot;");
  },
  write_seed_value: (w, _arena, value) => w.writeAll(escape(writeJson(value))),
  write_seed_from_value: (w, value) => {
    switch (value.tag) {
      case "undefined":
      case "null":
        return w.writeAll("null");
      case "boolean":
        return w.writeAll(value.value ? "true" : "false");
      case "number":
        return w.writeAll(String(value.value));
      case "string":
        return rt.write_seed_string(w, value.value);
      default:
        return w.writeAll(escape(value.value));
    }
  },
  splice_attrs: (_arena, html, attrs) => spliceAttrs(html, attrs),
  slot_props: (_arena, child, attrs) => {
    const base = slotMergeBase(child);
    if (rootAttrInsertPos(child.slice(base)) === null) throw new Error("Slot requires exactly one Element child");
    let merged = child.slice(base);
    for (const name of Object.keys(attrs)) {
      const value = attrs[name];
      if (value === null || value === undefined) continue;
      merged = mergeSlotAttr(merged, name, value);
    }
    return base === 0 ? merged : child.slice(0, base) + merged;
  },
  RootAttributeWriter: {
    init: (target, name, value) => {
      let phase = "before";
      const marker = {
        writeAll(text) {
          if (phase === "done") return target.writeAll(text);
          for (let index = 0; index < text.length; index += 1) {
            const char = text[index];
            if (phase === "before") {
              if (char === "<") phase = "tag";
            } else if (isSpace(char) || char === ">" || char === "/") {
              target.writeAll(text.slice(0, index));
              target.writeAll(" " + name);
              if (value !== null && value !== undefined) target.writeAll('="' + escape(value) + '"');
              phase = "done";
              return target.writeAll(text.slice(index));
            }
          }
          return target.writeAll(text);
        },
        writeByte(char) {
          this.writeAll(typeof char === "number" ? String.fromCharCode(char) : char);
        },
        print(format, args) {
          this.writeAll(rtFormat(format, args));
        },
      };
      marker.writer = marker;
      return marker;
    },
  },
  ForwardAttributesWriter: {
    init: (target, _arena, attrs) => {
      let head = "";
      let quote = "";
      let done = false;
      const forward = {
        writeAll(text) {
          if (done) return target.writeAll(text);
          for (let index = 0; index < text.length; index += 1) {
            const char = text[index];
            if (quote !== "") {
              if (char === quote) quote = "";
            } else if (char === '"' || char === "'") {
              quote = char;
            } else if (char === ">") {
              head += text.slice(0, index + 1);
              target.writeAll(spliceAttrs(head, attrs));
              done = true;
              return target.writeAll(text.slice(index + 1));
            }
          }
          head += text;
        },
        writeByte(char) {
          this.writeAll(typeof char === "number" ? String.fromCharCode(char) : char);
        },
        print(format, args) {
          this.writeAll(rtFormat(format, args));
        },
        finish() {
          if (!done) target.writeAll(head);
        },
      };
      forward.writer = forward;
      return forward;
    },
  },

  evaluate: (expressions, _arena, module, slot, state, fields) => {
    if (!expressions) throw new Error("NoExpressions");
    // One render instance hands the same state to every slot: the last table answers it
    // without a key built from the whole state.
    let table;
    if (module === lastModule && state === lastState) {
      table = lastTable;
    } else {
      let byState = tables.get(module);
      if (byState === undefined) tables.set(module, (byState = new Map()));
      table = byState.get(state);
      if (table === undefined) {
        table = globalThis.__publr_table(module, state);
        byState.set(state, table);
      }
      lastModule = module;
      lastState = state;
      lastTable = table;
    }
    return parseAnswer(globalThis.__publr_call(table, slot, rtObject(fields)));
  },
  value_truthy: truthy,
  value_classes: (_arena, value) => {
    switch (value.tag) {
      case "undefined":
      case "null":
      case "boolean":
        return "";
      case "number":
        return String(value.value);
      case "string":
        return value.value;
      default: {
        const words = [];
        const add = (item) => {
          if (typeof item === "string") {
            if (item.length > 0) words.push(item);
          } else if (Array.isArray(item)) {
            for (const inner of item) if (!Array.isArray(inner)) add(inner);
          }
        };
        try {
          add(JSON.parse(value.value));
        } catch {
          return "";
        }
        return words.join(" ");
      }
    }
  },
  value_into: (type, _arena, value) => valueInto(type, value),
  value_of: (_arena, value) => {
    if (value === null || value === undefined) return undefinedValue;
    if (value instanceof Value) return value;
    if (typeof value === "boolean") return new Value("boolean", value);
    if (typeof value === "number") return new Value("number", value);
    if (typeof value === "string") return new Value("string", value);
    return new Value("json", writeJson(value));
  },
  value_rows: (_arena, value) => {
    if (value.tag !== "json" || !isList(value)) return [];
    return parsedOf(value).map(fromParsed);
  },
  value_member: (_arena, value, name) => {
    if (value.tag !== "json" || isList(value)) return undefinedValue;
    const parsed = parsedOf(value);
    return Object.prototype.hasOwnProperty.call(parsed, name) ? fromParsed(parsed[name]) : undefinedValue;
  },
  value_json: (_arena, value) => {
    switch (value.tag) {
      case "undefined":
      case "null":
        return "null";
      case "boolean":
        return value.value ? "true" : "false";
      case "number":
        return String(value.value);
      case "string":
        return JSON.stringify(value.value);
      default:
        return value.value;
    }
  },
  value_tag: (_arena, value, tags) => {
    if (value.tag !== "string") return tags.length;
    const at = tags.indexOf(value.value);
    return at < 0 ? tags.length : at;
  },
  write_value_text: (w, value) => {
    switch (value.tag) {
      case "undefined":
      case "null":
      case "boolean":
        return;
      case "number":
        return w.writeAll(String(value.value));
      default:
        return w.writeAll(escape(value.value));
    }
  },
  write_value_attribute: (w, name, value) => {
    switch (value.tag) {
      case "undefined":
      case "null":
        return;
      case "boolean":
        if (name.startsWith("aria-")) return w.writeAll(" " + name + '="' + (value.value ? "true" : "false") + '"');
        if (value.value) w.writeAll(" " + name);
        return;
      case "number":
        return w.writeAll(" " + name + '="' + String(value.value) + '"');
      default:
        return w.writeAll(" " + name + '="' + escape(value.value) + '"');
    }
  },
  write_json_field: (w, _arena, separator, name, value) => w.writeAll(separator + JSON.stringify(name) + ":" + writeJson(value)),
  json_object: (_arena, fields) => rtObject(fields),
  instance: (state, props) => new Instance(state, props),
  family_of: (store, held, parent) => ({ store, held, parent }),
  family_state: (_arena, family, store, initial) => {
    for (let current = family; current; current = current.parent) {
      if (current.store === store) return new Json(current.held.state_text());
    }
    return new Json(initial);
  },
};

// `T.fill(rt.Json, …)` makes the JSON text the render writes as it is.
const fillStructure = T.fill;
T.fill = (type, value) => (type === rt.Json ? new Json(value.text) : fillStructure(type, value));
T.array = (type, items) => items.map((item) => (type === rt.Json ? new Json(item.text) : T.convert(type, item)));

// One component of the program drawn: its props read into its `Props` (a string prop
// written by a call site, a number or a boolean as it was given), the markup of its
// children, and the page's class book, catalogue and templates behind the request.
globalThis.__publr_render = (name, props, children, catalogue) => {
  const module = rt.modules[name];
  if (!module) throw new Error("no component " + name);
  const request = {
    session: { name: "", email: "", csrf: "", avatar: "" },
    admin: { base: "", path: "", area: "", can_structure: false, can_settings: false, top_bar: null, sidebar: null },
    publr_expressions: true,
    publr_translations: catalogue ? true : null,
    publr_catalogue: "",
    publr_classes: true,
    publr_templates: new Templates(),
  };
  const given = Object.assign({}, props, { publr_request: request });
  if (children !== null && children !== undefined) given.children = rt.raw(children);
  const out = new Writer();
  module.render(out, null, given);
  return out.written();
};
