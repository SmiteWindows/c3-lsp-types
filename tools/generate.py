#!/usr/bin/env python3
"""Generate C3 (c3c 0.8.6) LSP type definitions from the official LSP metaModel.

Modeled after ribru17/gen-lsp-types (which emits Rust from the same metamodel).
Run:  python tools/generate.py [metaModel.json]
Output: src/lsp_types.c3 (declarations) and src/lsp_codec.c3 (JSON codecs).
"""

import json
import os
import re
import sys
from collections import OrderedDict

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.dirname(HERE)

# Reserved words of C3 0.8.6, verbatim from the language reference
# (MANUAL.md, "11_1_1 Keywords"): the built-in type names plus every
# declaration/statement keyword. Kept exact instead of "roughly right", because a
# missing entry silently emits an identifier the compiler rejects, and a spurious
# entry renames a perfectly legal field (e.g. `self` -> `self_`).
#
# Verified against the compiler, not just the manual:
#   * every name below is rejected as a member name ("A valid member name was
#     expected here"), so it must be escaped;
#   * `self`, `new`, `trap`, `unreachable`, `typeof`, `distinct` and `operator`
#     are NOT reserved — they compile as struct members and as locals, so they
#     must not be escaped. (`new` is the stdlib allocator function, `@operator`
#     is an attribute, `trap`/`unreachable` are stdlib functions.)
C3_TYPE_KEYWORDS = frozenset("""
any bfloat bool char double fault float float16 float128 ichar int int128 iptr
long short sz typeid uint uint128 untypedlist uptr ushort usz void
""".split())

C3_STATEMENT_KEYWORDS = frozenset("""
alias asm assert attrmacro bitstruct break case catch const constset continue
default defer do else enum excuse extern false fn for foreach foreach_r if
import inline interface lengthof macro module nextcase null return static
struct switch tlocal true try typedef union var while
""".split())

C3_KEYWORDS = C3_TYPE_KEYWORDS | C3_STATEMENT_KEYWORDS

# 24 type names + 43 keywords; the count catches typos when this list is edited.
assert len(C3_KEYWORDS) == 67, f"expected 67 C3 reserved words, got {len(C3_KEYWORDS)}"

# Not keywords, despite looking like it. Escaping them would produce wrong field
# names; `--self-test` asserts these stay unescaped.
C3_NOT_KEYWORDS = frozenset("""
distinct new operator self trap typeof unreachable
""".split())

BASE_TYPES = {
    "string": "String",
    "integer": "long",
    "uinteger": "uint",
    "decimal": "double",
    "boolean": "bool",
    "null": "NullValue",
    "DocumentUri": "DocumentUri",
    "URI": "Uri",
    "RegExp": "String",
}

OPAQUE_ALIASES = {"LSPAny", "LSPObject", "LSPArray"}


# ---------------------------------------------------------------- naming utils
def snake(name):
    name = re.sub(r"([A-Z]+)([A-Z][a-z])", r"\1_\2", name)
    name = re.sub(r"([a-z0-9])([A-Z])", r"\1_\2", name)
    return name.replace("-", "_").lower()


def pascal(name):
    return name[:1].upper() + name[1:] if name else name


def const_name(text):
    text = re.sub(r"[^A-Za-z0-9]+", "_", text)
    text = re.sub(r"([a-z0-9])([A-Z])", r"\1_\2", text)
    return text.upper()


def c3_field_name(json_name):
    """LSP JSON property name -> C3 member identifier.

    Keywords get a trailing underscore (`static` -> `static_`); names starting
    with a digit get a leading one, since JSON allows `2d` but C3 does not.
    """
    c3 = snake(json_name)
    if c3 in C3_KEYWORDS:
        c3 += "_"
    if c3[:1].isdigit():
        c3 = "_" + c3
    return c3


def self_test():
    """Check the reserved-word table and the escaping it drives.

    Pure string checks, no compiler needed; catches the two ways this table goes
    wrong: a reserved word that is not escaped (invalid C3), and a non-keyword
    that is escaped (wrong member name for every user of the library).
    """
    problems = []

    raw = sorted(C3_KEYWORDS & C3_NOT_KEYWORDS)
    if raw:
        problems.append(f"listed both as keyword and non-keyword: {raw}")

    for word in sorted(C3_KEYWORDS):
        escaped = c3_field_name(word)
        if escaped != word + "_":
            problems.append(f"keyword {word!r} escaped as {escaped!r}, want {word + '_'!r}")
        if escaped in C3_KEYWORDS:
            problems.append(f"escaped keyword {escaped!r} is still reserved")

    for word in sorted(C3_NOT_KEYWORDS):
        escaped = c3_field_name(word)
        if escaped != word:
            problems.append(f"non-keyword {word!r} was escaped to {escaped!r}")

    # Ordinary LSP properties must follow the documented mapping, nothing else.
    samples = {
        "range": "range",
        "newText": "new_text",
        "textDocument": "text_document",
        "kind": "kind",
        "2d": "_2d",
    }
    for prop, want in samples.items():
        escaped = c3_field_name(prop)
        if escaped != want:
            problems.append(f"property {prop!r} mapped to {escaped!r}, want {want!r}")

    if problems:
        for p in problems:
            print("self-test FAIL:", p)
        return 1
    print(f"self-test OK: {len(C3_KEYWORDS)} reserved words escaped, "
          f"{len(C3_NOT_KEYWORDS)} near-misses left alone")
    return 0


def doc_lines(doc, indent="\t", since=None):
    """Field-level comment block: plain comments, no annotations.

    A member cannot carry `@param`/`@since` annotations of its own (the
    compiler rejects contracts on non-generic declarations), so the LSP
    version tags of a property become prose: `Since 3.16.0: ...`.
    """
    if not doc and not since:
        return []
    out = []
    mentioned = set()
    for line in (doc or "").split("\n"):
        if not line and not out:
            continue
        m = SINCE_TAG.match(line)
        if m and SINCE_VERSION.match(m.group(2)):
            version, rest = m.group(2), m.group(3).strip().lstrip("-— ").strip()
            mentioned.add(version)
            line = f"Since {version}: {rest}" if rest else f"Since {version}"
        elif line.strip():
            m = DOC_TAG.match(line)
            if m:
                line = f"{m.group(1)}{m.group(2)}"
            line = tidy_prose(line)
        out.append(f"{indent}//{(' ' + line) if line else ''}".rstrip())
    version, note = split_since(since)
    if version and version not in mentioned:
        out.append(f"{indent}//")
        out.append(f"{indent}// Since {version}: {note}" if note else f"{indent}// Since {version}")
    return out


DOC_TAG = re.compile(r"^(\s*)@(.*)$")
SINCE_TAG = re.compile(r"^(\s*)@since\s+(\S+)\s*(.*)$")
SINCE_VERSION = re.compile(r"^(\d+\.\d+(?:\.\d+)?)$")
INLINE_SINCE = re.compile(r"\s+@since\s+(\d+\.\d+(?:\.\d+)?)\.?")


def tidy_prose(line):
    """Make a metaModel documentation line safe to paste as C3 doc prose.

    A tag mid-sentence (e.g. "is deprecated @since 3.16.0.") cannot become an
    annotation — only a line-leading '@' does — so it is rewritten as prose.
    """
    return INLINE_SINCE.sub(r" (since \1)", line)


def split_since(value):
    """Split a metaModel `since` value into (version, note).

    A few entries carry prose after the version, e.g. ServerInfo's
    "3.18.0 ServerInfo type name added." or Position's "3.17.0 - support for
    negotiated position encoding.". The annotation only takes the version; the
    note stays in the prose so the information is not lost.
    """
    if not value:
        return None, ""
    value = " ".join(value.split())
    if not value[0].isdigit():
        head, _, tail = value.partition(" ")
        if head.lower() in ("version", "since", "v") and tail and tail[0].isdigit():
            value = tail
    parts = value.split(None, 1)
    version = parts[0].strip(",.;")
    note = parts[1].strip() if len(parts) > 1 else ""
    note = note.lstrip("-— ").strip()
    if not SINCE_VERSION.match(version):
        return None, " ".join(x for x in (version, note) if x)
    return version, note


def wrap_text(text, width=72):
    """Wrap a one-paragraph note so doc comments stay readable."""
    words, lines, cur = text.split(), [], ""
    for w in words:
        if cur and len(cur) + 1 + len(w) > width:
            lines.append(cur)
            cur = w
        else:
            cur = f"{cur} {w}" if cur else w
    if cur:
        lines.append(cur)
    return lines


def doc_block(doc, indent="", since=None):
    """Render metaModel documentation as a C3 doc comment block.

    C3 has exactly one doc form (`<* ... *>`) and turns a leading `@word` inside
    it into a documentation annotation. Two consequences drive this function:

    * free text must all come before the first annotation, so every `@since` of
      the metaModel is pulled out of the prose and re-emitted at the end;
    * a custom annotation needs a string argument, so the version is quoted:
      `@since "3.16.0"`. Anything after the version on the same line is prose.

    This block is documentation only. 0.8.6 accepts `@`-prefixed directives here
    no matter what they look like, but it does not resolve them, so an attribute
    written inside never becomes a tag; the tag that reflection reads is emitted
    next to the declaration itself. Versions that only appear inside someone's
    documentation text stay here, and so does every `@since` of an alias, which
    has nowhere else to live.

    Tags C3 has no place for (`@deprecated`, `@proposed`, ...) are flattened into
    plain text rather than becoming annotations.
    """
    text = (doc or "").replace("<*", "< *").replace("*>", "* >").replace("*/", "* /")
    prose, versions, noted = [], [], set()
    for line in text.split("\n"):
        line = line.rstrip()
        m = SINCE_TAG.match(line)
        if m and SINCE_VERSION.match(m.group(2)):
            version = m.group(2)
            if version not in versions:
                versions.append(version)
            rest = m.group(3).strip().lstrip("-— ").strip()
            if rest:
                prose.append(f"Since {version}: {rest}")
                noted.add(version)
            continue
        m = DOC_TAG.match(line)
        if m:
            line = m.group(1) + m.group(2)
        prose.append(tidy_prose(line))
    while prose and not prose[0].strip():
        prose.pop(0)
    while prose and not prose[-1].strip():
        prose.pop()
    version, note = split_since(since)
    if version and version not in versions:
        versions.insert(0, version)
    if note and version not in noted and note[:24] not in " ".join(p.strip() for p in prose):
        if prose:
            prose.append("")
        prose.extend(wrap_text(f"Since {version}: {note}"))
    if not prose and not versions:
        return []
    out = [f"{indent}<*"]
    for line in prose:
        out.append(f"{indent} {line}".rstrip())
    if versions:
        if prose:
            out.append("")
        for ver in versions:
            out.append(f'{indent} @since "{ver}"')
    out.append(f"{indent}*>")
    return out


class Gen:
    def __init__(self, meta):
        self.meta = meta
        self.structs = OrderedDict((s["name"], s) for s in meta["structures"])
        self.aliases = OrderedDict((a["name"], a["type"]) for a in meta["typeAliases"])
        self.alias_decls = OrderedDict((a["name"], a) for a in meta["typeAliases"])
        self.enums = OrderedDict((e["name"], e) for e in meta["enumerations"])
        # Integer enumerations may be open: `supportsCustomValues` says the listed
        # values are only the predefined ones, and a peer may invent more (LSP's
        # ErrorCodes / LSPErrorCodes / WatchKind are like that). Those must not be
        # range-checked on decode; the closed ones must be.
        self.open_enums = {
            e["name"] for e in meta["enumerations"] if e.get("supportsCustomValues")
        }
        self.requests = meta["requests"]
        self.notifications = meta["notifications"]
        self.or_types = OrderedDict()      # name -> list of variant type dicts
        self.tuples = OrderedDict()        # name -> list of item type dicts
        self.literals = OrderedDict()      # name -> literal type dict
        self.type_names = {}               # id(type dict) -> generated type name
        self.taken = set(self.structs) | set(self.aliases) | set(self.enums)
        self.type_names_taken = set(self.taken)
        self.diagnostics = []
        self.flatten_cache = {}

    # ------------------------------------------------------------ registration
    def unique(self, base):
        name, n = base, 2
        while name in self.type_names_taken:
            name = f"{base}{n}"
            n += 1
        self.type_names_taken.add(name)
        return name

    def register(self, t, base):
        """Assign a generated type name to an anonymous or/tuple/literal type."""
        if not isinstance(t, dict):
            return
        base = base.lstrip("_")
        kind = t["kind"]
        if kind == "or":
            if id(t) in self.type_names:
                return
            name = self.unique(base)
            self.type_names[id(t)] = name
            self.or_types[name] = t
            for i, item in enumerate(t["items"]):
                self.register_nested(item, name + "Item" if item["kind"] != "reference" else name)
        elif kind == "tuple":
            if id(t) in self.type_names:
                return
            name = self.unique(base)
            self.type_names[id(t)] = name
            self.tuples[name] = t
        elif kind == "literal":
            if id(t) in self.type_names:
                return
            name = self.unique(base)
            self.type_names[id(t)] = name
            self.literals[name] = t

    def register_nested(self, t, base):
        kind = t["kind"]
        if kind == "array":
            self.register_nested(t["element"], base)
        elif kind == "map":
            self.register_nested(t["value"], base)
        else:
            self.register(t, base)

    def build(self):
        for name, st in self.structs.items():
            for prop in st["properties"]:
                self.register_nested(prop["type"], name + pascal(prop["name"]))
        for name, t in self.aliases.items():
            if t["kind"] == "or" and name not in OPAQUE_ALIASES:
                self.type_names[id(t)] = name
                self.or_types[name] = t
                for item in t["items"]:
                    self.register_nested(item, name + "Item")
            else:
                self.register_nested(t, name + "Item")
        for r in self.requests + self.notifications:
            type_name = r["typeName"]
            for label, key in (("Params", "params"), ("Result", "result"), ("PartialResult", "partialResult")):
                t = r.get(key)
                if not t:
                    continue
                if t["kind"] == "or":
                    base = type_name.replace("Request", "").replace("Notification", "") + label
                    self.register(t, base)
                else:
                    self.register_nested(t, type_name + label)
        self.analyse_cycles()

    # ------------------------------------------------------------- type naming
    def union_variants(self, t):
        """Variant list with 'null' removed (null is represented by the absent state)."""
        items = [i for i in t["items"] if not (i["kind"] == "base" and i["name"] == "null")]
        return items or t["items"]

    def base_text(self, name):
        if name in ("DocumentUri", "URI"):
            return BASE_TYPES[name]
        return BASE_TYPES[name]

    def c3_type(self, t):
        kind = t["kind"]
        if kind == "base":
            return self.base_text(t["name"])
        if kind == "reference":
            name = t["name"]
            if name in OPAQUE_ALIASES:
                return "Object*"
            if name in self.structs or name in self.enums or name in self.aliases:
                return name
            raise KeyError(f"unknown reference {name}")
        if kind == "array":
            inner = self.c3_type(t["element"])
            return inner + "[]"
        if kind == "map":
            return "map::HashMap{String, " + self.c3_type(t["value"]) + "}"
        if kind in ("or", "tuple", "literal"):
            if id(t) not in self.type_names:
                raise KeyError("unregistered anonymous type")
            return self.type_names[id(t)]
        if kind == "stringLiteral":
            return "String"
        raise KeyError(f"unhandled kind {kind}")

    def is_opaque(self, t):
        return t["kind"] == "reference" and t["name"] in OPAQUE_ALIASES

    def is_alias_of_string(self, t):
        if t["kind"] != "reference":
            return False
        name = t["name"]
        if name not in self.aliases:
            return False
        inner = self.aliases[name]
        return inner["kind"] == "base" and inner["name"] in ("string", "DocumentUri", "URI")

    # ------------------------------------------------------------- cycle graph
    def allows_null(self, t):
        """True if the JSON null literal is a legal value of t."""
        kind = t["kind"]
        if kind == "base":
            return t["name"] == "null"
        if kind == "or":
            return any(self.allows_null(i) for i in t["items"])
        if kind == "reference":
            name = t["name"]
            if name in self.aliases:
                return self.allows_null(self.aliases[name])
            return name in self.or_types and any(
                self.allows_null(i) for i in self.or_types[name]["items"])
        return False

    def value_target(self, t):
        """Name of the type contained *by value* by t, or None."""
        kind = t["kind"]
        if kind == "reference":
            name = t["name"]
            if name in OPAQUE_ALIASES:
                return None
            if name in self.structs or name in self.or_types or name in self.tuples or name in self.literals:
                return name
            if name in self.aliases:
                return self.value_target(self.aliases[name])
            return None
        if kind in ("or", "tuple", "literal"):
            return self.type_names.get(id(t))
        return None

    def analyse_cycles(self):
        edges = {}
        for name in self.structs:
            targets = set()
            for p in self.flat_props(name):
                target = self.value_target(p["type"])
                if target:
                    targets.add(target)
            edges[name] = targets
        for name, t in self.or_types.items():
            targets = set()
            for v in self.union_variants(t):
                target = self.value_target(v)
                if target:
                    targets.add(target)
            edges[name] = targets
        for name in self.tuples:
            edges[name] = set()
        for name in self.literals:
            edges[name] = set()

        self.cyclic = set()
        state = {}          # 0 = visiting, 1 = done
        stack = []

        def walk(node, path):
            if state.get(node) == 0:
                cycle = path[path.index(node):]
                self.cyclic.update(cycle)
                return
            if state.get(node) == 1:
                return
            state[node] = 0
            path.append(node)
            for nxt in edges.get(node, ()):
                walk(nxt, path)
            path.pop()
            state[node] = 1

        for node in edges:
            walk(node, [])

    def field_is_ptr(self, owner, t):
        target = self.value_target(t)
        return target is not None and target in self.cyclic and owner in self.cyclic

    def flat_props(self, name):
        if name in self.flatten_cache:
            return self.flatten_cache[name]
        st = self.structs[name]
        props = OrderedDict()
        seen = {}
        for parent in list(st.get("extends", [])) + list(st.get("mixins", [])):
            pname = parent["name"]
            if pname not in self.structs:
                self.diagnostics.append(f"skip non-struct parent {pname} of {name}")
                continue
            for p in self.flat_props(pname):
                props[p["name"]] = p
                seen[p["name"]] = pname
        for p in st["properties"]:
            if p["name"] in props:
                prev = props[p["name"]]
                if json.dumps(prev["type"]) != json.dumps(p["type"]):
                    self.diagnostics.append(
                        f"{name}: property {p['name']} defined twice with different types "
                        f"(from {seen.get(p['name'])}) - own definition wins")
            props[p["name"]] = p
        out = list(props.values())
        self.flatten_cache[name] = out
        return out


# ------------------------------------------------------------------- emission
class Emit:
    def __init__(self, gen):
        self.g = gen
        self.decls = []
        self.codec = []
        self.tmp = 0
        self.test_cases = 0
        self.skipped = []

    def fresh(self, prefix="_t"):
        self.tmp += 1
        return f"{prefix}{self.tmp}"

    # ---- encode helpers: emit statements and return a variable holding Object*
    def enc(self, t, expr, lines, indent, ptr=False):
        var = self.fresh("_j")
        if ptr:
            lines.append(f"{indent}Object* {var} = object::new_null();")
            lines.append(f"{indent}if ({expr} != null) {var} = {expr}.to_object(a);")
            return var
        kind = t["kind"]
        if self.g.is_opaque(t):
            lines.append(f"{indent}Object* {var} = {expr};")
            lines.append(f"{indent}if ({var} == null) {var} = object::new_null();")
            return var
        if kind == "base":
            name = t["name"]
            if name in ("string", "DocumentUri", "URI"):
                lines.append(f"{indent}Object* {var} = object::new_string(a, {expr});")
                return var
            if name == "boolean":
                lines.append(f"{indent}Object* {var} = object::new_bool({expr});")
                return var
            if name == "decimal":
                lines.append(f"{indent}Object* {var} = object::new_float(a, (double){expr});")
                return var
            if name in ("integer", "uinteger"):
                lines.append(f"{indent}Object* {var} = object::new_int(a, (long){expr});")
                return var
            if name == "null":
                lines.append(f"{indent}Object* {var} = object::new_null();")
                return var
        if kind == "stringLiteral":
            lines.append(f"{indent}Object* {var} = object::new_string(a, \"{t['value']}\");")
            return var
        if kind == "reference":
            name = t["name"]
            if self.g.is_alias_of_string(t):
                lines.append(f"{indent}Object* {var} = object::new_string(a, {expr});")
                return var
            if name in self.g.aliases and name not in OPAQUE_ALIASES:
                inner = self.g.aliases[name]
                if inner["kind"] == "or":
                    lines.append(f"{indent}Object* {var} = {expr}.to_object(a);")
                    return var
                return self.enc(inner, expr, lines, indent)
            if name in self.g.enums:
                if self.g.enums[name]["type"].get("name") == "string":
                    lines.append(f"{indent}Object* {var} = object::new_string(a, {expr});")
                else:
                    lines.append(f"{indent}Object* {var} = object::new_int(a, (long){expr});")
                return var
            lines.append(f"{indent}Object* {var} = {expr}.to_object(a);")
            return var
        if kind in ("or", "literal", "tuple"):
            lines.append(f"{indent}Object* {var} = {expr}.to_object(a);")
            return var
        if kind == "array":
            inner = t["element"]
            lines.append(f"{indent}Object* {var} = object::new_array(a);")
            it = self.fresh("_it")
            lines.append(f"{indent}foreach ({it} : {expr})")
            lines.append(f"{indent}{{")
            ev = self.enc(inner, it, lines, indent + "\t")
            lines.append(f"{indent}\t{var}.push({ev});")
            lines.append(f"{indent}}};")
            return var
        if kind == "map":
            lines.append(f"{indent}Object* {var} = object::new_obj(a);")
            k, v = self.fresh("_k"), self.fresh("_v")
            lines.append(f"{indent}{expr}.@each(; {k}, {v})")
            lines.append(f"{indent}{{")
            ev = self.enc(t["value"], v, lines, indent + "\t")
            lines.append(f"{indent}\t{var}.set({k}, {ev});")
            lines.append(f"{indent}}};")
            return var
        raise NotImplementedError(kind)

    # ---- decode helpers: emit statements assigning into target lvalue
    def dec(self, t, target, src, lines, indent, ptr=False):
        kind = t["kind"]
        if ptr:
            base = self.g.c3_type(t)
            lines.append(f"{indent}{target} = alloc::new(a, {base});")
            target = f"(*{target})"
        if self.g.is_opaque(t):
            lines.append(f"{indent}{target} = {src};")
            return
        if kind == "base":
            name = t["name"]
            c3 = self.g.base_text(name)
            if name in ("DocumentUri", "URI"):
                lines.append(f"{indent}{target} = {src}.to_value(String)!;")
                return
            if name == "null":
                lines.append(f"{indent}{target} = (NullValue){{}};")
                return
            if name == "decimal":
                # JSON knows only one number: a conforming client may write `1`
                # where the model says `decimal` (VS Code renders Color that way),
                # so accept an integer payload as well as a float one.
                n = self.fresh("_num")
                lines.append(f"{indent}if (!{src}.is_float() && !{src}.is_int()) return TYPE_MISMATCH~;")
                lines.append(
                    f"{indent}double {n} = {src}.is_float() "
                    f"? {src}.to_value(double)! : (double){src}.to_value(long)!;"
                )
                lines.append(f"{indent}{target} = {n};")
                return
            if name == "integer":
                # LSP `integer` is a signed 32-bit value (-2^31 .. 2^31-1), not the
                # 64-bit `long` it is stored in. Reject anything outside the spec
                # range instead of silently carrying a wider number.
                n = self.fresh("_num")
                lines.append(f"{indent}long {n} = {src}.to_value(long)!;")
                lines.append(f"{indent}if ({n} < -2147483648 || {n} > 2147483647) return TYPE_MISMATCH~;")
                lines.append(f"{indent}{target} = {n};")
                return
            if name == "uinteger":
                # LSP `uinteger` is 0 .. 2^31-1 (not the full `uint` range), and
                # `to_value(uint)` is a bare cast: -1 would wrap to 4294967295 and
                # an out-of-range value would truncate. Check both ends explicitly.
                n = self.fresh("_num")
                lines.append(f"{indent}long {n} = {src}.to_value(long)!;")
                lines.append(f"{indent}if ({n} < 0 || {n} > 2147483647) return TYPE_MISMATCH~;")
                lines.append(f"{indent}{target} = (uint){n};")
                return
            lines.append(f"{indent}{target} = {src}.to_value({c3})!;")
            return
        if kind == "reference":
            name = t["name"]
            if self.g.is_alias_of_string(t) or name in self.g.aliases:
                inner = self.g.aliases.get(name)
                if inner is None:
                    lines.append(f"{indent}{target} = {src}.to_value(String)!;")
                    return
                if inner["kind"] == "or":
                    lines.append(f"{indent}{target} = decode_{snake(name)}(a, {src})!;")
                    return
                self.dec(inner, target, src, lines, indent)
                return
            if name in self.g.enums:
                if self.g.enums[name]["type"].get("name") == "string":
                    lines.append(f"{indent}{target} = {src}.to_value(String)!;")
                elif name in self.g.open_enums:
                    # Open set: the declared values are the predefined ones only,
                    # so an unknown integer is a legal value and must survive.
                    n = self.fresh("_num")
                    lines.append(f"{indent}long {n} = {src}.to_value(long)!;")
                    lines.append(f"{indent}{target} = ({name}){n};")
                else:
                    # Closed set: the metaModel enumerates every legal value, so an
                    # out-of-set integer is a protocol violation, not a new value.
                    n = self.fresh("_num")
                    lines.append(f"{indent}long {n} = {src}.to_value(long)!;")
                    lines.append(
                        f"{indent}if (!{snake(name)}_is_declared({n})) return DECODE_ERROR~;"
                    )
                    lines.append(f"{indent}{target} = ({name}){n};")
                return
            lines.append(f"{indent}{target} = decode_{snake(name)}(a, {src})!;")
            return
        if kind in ("or", "tuple", "literal"):
            lines.append(f"{indent}{target} = decode_{snake(self.g.c3_type(t))}(a, {src})!;")
            return
        if kind == "stringLiteral":
            lit = t["value"]
            lines.append(f"{indent}if (!{src}.is_string() || {src}.s != \"{lit}\") return DECODE_ERROR~;")
            return
        if kind == "array":
            inner = t["element"]
            n = self.fresh("_n")
            arr = self.fresh("_arr")
            i = self.fresh("_i")
            e = self.fresh("_e")
            c3 = self.g.c3_type(inner)
            lines.append(f"{indent}if (!{src}.is_array()) return TYPE_MISMATCH~;")
            lines.append(f"{indent}sz {n} = {src}.get_len();")
            lines.append(f"{indent}{c3}[] {arr} = alloc::new_array(a, {c3}, {n});")
            lines.append(f"{indent}for (sz {i} = 0; {i} < {n}; {i}++)")
            lines.append(f"{indent}{{")
            lines.append(f"{indent}\tObject* {e} = {src}.get_at({i});")
            self.dec(inner, f"{arr}[{i}]", e, lines, indent + "\t")
            lines.append(f"{indent}}}")
            lines.append(f"{indent}{target} = {arr};")
            return
        if kind == "map":
            inner = t["value"]
            c3 = self.g.c3_type(inner)
            m = self.fresh("_m")
            k, v = self.fresh("_k"), self.fresh("_v")
            lines.append(f"{indent}if (!{src}.is_map()) return TYPE_MISMATCH~;")
            lines.append(f"{indent}map::HashMap{{String, {c3}}} {m};")
            lines.append(f"{indent}{m}.init(a);")
            lines.append(f"{indent}{src}.@each_entry(; String {k}, Object* {v})")
            lines.append(f"{indent}{{")
            lines.append(f"{indent}\t{c3} {v}_val;")
            self.dec(inner, f"{v}_val", v, lines, indent + "\t")
            lines.append(f"{indent}\t{m}.set({k}, {v}_val);")
            lines.append(f"{indent}}};")
            lines.append(f"{indent}{target} = {m};")
            return
        raise NotImplementedError(kind)

    # ----------------------------------------------------------- declarations
    def emit_struct(self, name, st):
        out = []
        out.extend(doc_block(st.get("documentation"), since=st.get("since")))
        props = self.g.flat_props(name)
        # The tag has to sit on the declaration: an attribute written inside the doc
        # block is documentation the compiler does not resolve, so it would never
        # reach `T::get_tag("since")`. The doc block keeps the `@since` annotation
        # for docgen, and tools/audit.py checks the two agree.
        sver, _ = split_since(st.get("since"))
        since_attr = f' @Since("{sver}")' if sver else ""
        out.append(f"struct {name}{since_attr}")
        out.append("{")
        if not props:
            out.append("\tchar _reserved;  // zero-sized structs are not allowed")
        for p in props:
            pd = doc_lines(p.get("documentation"), since=p.get("since"))
            out.extend(pd)
            fname = self.field_name(p["name"])
            c3 = self.g.c3_type(p["type"])
            if self.g.field_is_ptr(name, p["type"]):
                c3 += "*"
            # The property's own version rides on the member, where reflection can
            # reach it: `$reflect(T.member).get_tag("since")`. The prose line above
            # stays because docgen does not surface member attributes.
            pver, _ = split_since(p.get("since"))
            since_attr = f' @Since("{pver}")' if pver else ""
            prefix = f"Field{{{c3}}}" if p.get("optional") else c3
            out.append(f'\t{prefix} {fname} @Json("{self.escape_string(p["name"])}"){since_attr};')
        out.append("}")
        out.append("")
        self.decls.extend(out)

    def field_name(self, json_name):
        return c3_field_name(json_name)

    def escape_string(self, s):
        return s.replace("\\", "\\\\").replace('"', '\\"')

    def emit_enum(self, name, e):
        out = []
        t = e["type"]
        base = t.get("name")
        if base == "string":
            doc = (e.get("documentation") or "").strip()
            note = ("String values form an open set: a constant is provided for every value the "
                    "metaModel declares, and unknown values still decode into this alias.")
            doc = f"{doc}\n\n{note}" if doc else note
            out.extend(doc_block(doc, since=e.get("since")))
            out.append(f"alias {name} = String;")
            for v in e["values"]:
                if v.get("documentation") or v.get("since"):
                    out.extend(doc_lines(v.get("documentation"), since=v.get("since")))
                out.append(f"const String {const_name(name)}_{const_name(v['name'])} = \"{self.escape_string(v['value'])}\";")
        else:
            doc = (e.get("documentation") or "").strip()
            if name in self.g.open_enums:
                note = ("Integer values form an open set: a constant is provided for every value "
                        "the metaModel declares, and the protocol lets a peer invent more, so "
                        "decoding accepts any integer.")
            else:
                note = ("Integer values form a closed set (a constset): decoding rejects any value "
                        "the metaModel does not declare.")
            doc = f"{doc}\n\n{note}" if doc else note
            out.extend(doc_block(doc, since=e.get("since")))
            # A constset does not pick up attributes from its doc block (measured on
            # 0.8.6: the tag silently disappears), so the tag goes after the name and
            # the doc block keeps the `@since` annotation for the rendered docs. The
            # two are cross-checked by the audit.
            ever, _ = split_since(e.get("since"))
            since_attr = f' @Since("{ever}")' if ever else ""
            out.append(f"constset {name}{since_attr}")
            out.append("{")
            for i, v in enumerate(e["values"]):
                if v.get("documentation") or v.get("since"):
                    out.extend(doc_lines(v.get("documentation"), "\t", since=v.get("since")))
                comma = "," if i < len(e["values"]) - 1 else ""
                out.append(f"\t{const_name(v['name'])} = {v['value']}{comma}")
            out.append("}")
            if name not in self.g.open_enums:
                # The decoder's membership test lives next to the values it tests,
                # so adding or removing a value cannot leave a stale range check.
                out.append("")
                out.append("<*")
                out.append(f" True when `v` is one of the {len(e['values'])} values `{name}` declares.")
                out.append("")
                out.append(" Decoding uses this to reject anything else: the metaModel marks this")
                out.append(" enumeration as closed, so an unknown integer is a protocol violation.")
                out.append("*>")
                out.append(f"fn bool {snake(name)}_is_declared(long v) @inline")
                out.append("{")
                tests = " || ".join(f"v == {v['value']}" for v in e["values"])
                out.append(f"\treturn {tests};")
                out.append("}")
        out.append("")
        self.decls.extend(out)

    def emit_alias(self, name, t):
        meta = self.g.alias_decls.get(name, {})
        out = []
        if t["kind"] == "or":
            return  # emitted as or-type struct, which picks up the alias docs itself
        doc = meta.get("documentation") or (
            f"Alias of `{self.g.c3_type(t)}` from the LSP metaModel.")
        out.extend(doc_block(doc, since=meta.get("since")))
        if name in OPAQUE_ALIASES:
            out.append(f"alias {name} = Object*;")
        else:
            out.append(f"alias {name} = {self.g.c3_type(t)};")
        out.append("")
        self.decls.extend(out)

    def emit_or_type(self, name, t):
        variants = self.g.union_variants(t)
        # Decoders try variants in order, so the most specific shape must come first:
        # a struct variant with more required keys beats one with fewer, and
        # structs beat the catch-all map/any variants.
        variants = sorted(
            enumerate(variants),
            key=lambda pair: (-self.required_key_count(pair[1]), pair[0]),
        )
        variants = [v for _, v in variants]
        tag = self.g.unique(name + "Kind")
        self.or_tag[name] = tag
        used_fields = {}
        decls = []
        kinds = ["NONE"]
        for v in variants:
            kind_name = self.kind_name(v)
            if kind_name in kinds:
                kind_name = kind_name + "_2"
            kinds.append(kind_name)
            fname = self.variant_field(v)
            base = fname
            n = 2
            while fname in used_fields:
                fname = f"{base}_{n}"
                n += 1
            used_fields[fname] = True
            decls.append((v, kind_name, fname, self.g.field_is_ptr(name, v)))
        out = []
        meta = self.g.alias_decls.get(name) or {}
        summary = ("Untagged union from the LSP metaModel: "
                   + " | ".join(self.variant_text(v) for v in variants)
                   + ".\n\nThe active variant is recorded in kind; "
                     "decoding picks the first variant whose shape matches.")
        prose = (meta.get("documentation") or "").strip()
        if prose:
            summary = prose + "\n\n" + summary
        out.extend(doc_block(summary, since=meta.get("since")))
        out.append(f"enum {tag} : char")
        out.append("{")
        for i, k in enumerate(kinds):
            out.append(f"\t{k},")
        out.append("}")
        out.append("")
        over, _ = split_since(meta.get("since"))
        since_attr = f' @Since("{over}")' if over else ""
        out.append(f"struct {name}{since_attr}")
        out.append("{")
        out.append(f"\t{tag} kind;")
        for v, k, fname, vptr in decls:
            star = "*" if vptr else ""
            out.append(f"\t{self.g.c3_type(v)}{star} {fname};  // {k}")
        out.append("}")
        out.append("")
        self.decls.extend(out)
        self.or_variants[name] = decls

    def variant_text(self, v):
        kind = v["kind"]
        if kind == "base":
            return v["name"]
        if kind == "reference":
            return v["name"]
        if kind == "array":
            return "array of " + self.variant_text(v["element"])
        if kind == "map":
            return "map of " + self.variant_text(v["value"])
        if kind == "stringLiteral":
            return '"' + v["value"] + '"'
        if kind in ("or", "tuple", "literal"):
            return self.g.c3_type(v)
        return kind

    def kind_name(self, v):
        kind = v["kind"]
        if kind == "reference":
            return const_name(v["name"])
        if kind == "base":
            return const_name(v["name"])
        if kind == "array":
            return const_name(self.g.c3_type(v["element"])) + "_LIST"
        if kind == "map":
            return "MAP"
        if kind in ("or", "literal", "tuple"):
            return const_name(self.g.c3_type(v))
        if kind == "stringLiteral":
            return const_name(v["value"])
        raise NotImplementedError(kind)

    def variant_field(self, v):
        kind = v["kind"]
        if kind == "reference":
            return snake(v["name"])
        if kind == "base":
            return snake(v["name"])
        if kind == "array":
            return snake(self.g.c3_type(v["element"]).replace("String", "string")) + "_list"
        if kind == "map":
            return "map"
        if kind in ("or", "literal", "tuple"):
            return snake(self.g.c3_type(v))
        if kind == "stringLiteral":
            return snake(v["value"])
        raise NotImplementedError(kind)

    def variant_type(self, v):
        return self.g.c3_type(v)

    # ------------------------------------------------------------ doc contracts
    # Contracts document and enforce invariants the *caller* owns: values in a typed
    # C3 struct on the way out. Untrusted input is never a contract — a bad payload
    # is a fault from `decode_*`, because a client must not be able to abort us.
    UINTEGER_REQ = "LSP uinteger is 0 .. 2^31-1"
    INTEGER_REQ = "LSP integer is a signed 32-bit value"

    def fn_doc(self, summary, params=(), returns=None, returns_opt=None, requires=(),
               since=None):
        """Render a doc block in the layout the standard library uses.

        Free text first, a blank line, then one annotation per line:
        `@param name : "desc"` (colon required, description quoted — backticks
        would turn prose into inline code in the generated docs), `@require`
        contracts, `@return`, `@return?` for fault lists, and finally the
        `@since "x"` custom annotation for the LSP version that introduced it.
        """
        out = ["<*", f" {summary}", ""]
        for pname, desc in params:
            out.append(f' @param {pname} : "{desc}"')
        for req in requires:
            out.append(f" @require {req}")
        if returns:
            out.append(f' @return "{returns}"')
        if returns_opt:
            names, desc = returns_opt
            out.append(f' @return? {names} : "{desc}"')
        if since:
            version, _ = split_since(since)
            if version:
                out.append(f' @since "{version}"')
        out.append("*>")
        return out

    def encode_requires(self, props):
        """`@require` lines pinning every integer member to its LSP-spec range."""
        reqs = []
        for p in props:
            t = p["type"]
            f = self.field_name(p["name"])
            val = f"self.{f}.value" if p.get("optional") else f"self.{f}"
            guard = f"!self.{f}.present || " if p.get("optional") else ""
            if t.get("kind") == "array":
                el = t["element"]
                if el.get("kind") == "base" and el["name"] in ("uinteger", "integer"):
                    helper = "all_uintegers" if el["name"] == "uinteger" else "all_integers"
                    why = self.UINTEGER_REQ if el["name"] == "uinteger" else self.INTEGER_REQ
                    reqs.append(f'{guard}{helper}({val}) : "{why}"')
                continue
            if t.get("kind") != "base":
                continue
            if t["name"] == "uinteger":
                reqs.append(f'{guard}{val} <= 2147483647 : "{self.UINTEGER_REQ}"')
            elif t["name"] == "integer":
                reqs.append(f'{guard}({val} >= -2147483648 && {val} <= 2147483647) : "{self.INTEGER_REQ}"')
        return reqs

    def encode_requires_or(self, tag, variants):
        """`@require` lines for the union's active variant (guarded by the tag)."""
        reqs = []
        for v, k, fname, _vptr in variants:
            if v.get("kind") != "base" or v["name"] not in ("integer", "uinteger"):
                continue
            if v["name"] == "uinteger":
                cond = f"self.{fname} <= 2147483647"
                why = self.UINTEGER_REQ
            else:
                cond = f"self.{fname} >= -2147483648 && self.{fname} <= 2147483647"
                why = self.INTEGER_REQ
            reqs.append(f'self.kind != {tag}.{k} || ({cond}) : "{why}"')
        return reqs

    # ---------------------------------------------------------------- codecs
    def emit_struct_codec(self, name, st):
        props = self.g.flat_props(name)
        c3type = name
        # ---- encode
        lines = self.fn_doc(
            f"Serialize a `{name}` into a fresh JSON object.",
            params=[("a", "allocator that owns the returned DOM")],
            returns="a new object; JSON keys for absent optional members are omitted",
            requires=self.encode_requires(props),
            since=st.get("since"),
        )
        lines += [f"fn Object* {name}.to_object(&self, Allocator a)", "{"]
        lines.append("\tObject* _o = object::new_obj(a);")
        for p in props:
            fname = self.field_name(p["name"])
            key = p["name"]
            t = p["type"]
            access = f"self.{fname}"
            is_ptr = self.g.field_is_ptr(name, t)
            if p.get("optional"):
                lines.append(f"\tif ({access}.present)")
                lines.append("\t{")
                lines.append(f"\t\tif ({access}.is_null)")
                lines.append("\t\t{")
                lines.append(f"\t\t\t_o.set(\"{key}\", object::new_null());")
                lines.append("\t\t}")
                lines.append("\t\telse")
                lines.append("\t\t{")
                ev = self.enc(t, access + ".value", lines, "\t\t\t", ptr=is_ptr)
                lines.append(f"\t\t\t_o.set(\"{key}\", {ev});")
                lines.append("\t\t}")
                lines.append("\t}")
            else:
                ev = self.enc(t, access, lines, "\t", ptr=is_ptr)
                lines.append(f"\t_o.set(\"{key}\", {ev});")
        lines.append("\treturn _o;")
        lines.append("}")
        lines.append("")
        self.codec.extend(lines)

        # ---- decode
        lines = self.fn_doc(
            f"Decode a `{name}` from a JSON object, rejecting values the LSP schema forbids.",
            params=[
                ("a", "allocator that owns any data referenced by the result"),
                ("_o", "the JSON value; it must be an object"),
            ],
            returns="the decoded value",
            returns_opt=(
                "DECODE_ERROR, MISSING_FIELD, TYPE_MISMATCH",
                "the decoded value, or a fault describing the first violation found",
            ),
            since=st.get("since"),
        )
        lines += [f"fn {c3type}? decode_{snake(name)}(Allocator a, Object* _o)", "{"]
        lines.append(f"\t{c3type} self;")
        lines.append("\tif (!_o.is_map()) return TYPE_MISMATCH~;")
        for p in props:
            fname = self.field_name(p["name"])
            key = p["name"]
            t = p["type"]
            is_ptr = self.g.field_is_ptr(name, t)
            nullable = self.g.allows_null(t)
            v = self.fresh("_v")
            lines.append(f"\tObject*? {v}_opt = _o.get(\"{key}\");")
            if p.get("optional"):
                lines.append(f"\tif (try Object* {v} = {v}_opt)")
                lines.append("\t{")
                lines.append(f"\t\tself.{fname}.present = true;")
                lines.append(f"\t\tif ({v}.is_null())")
                lines.append("\t\t{")
                lines.append(f"\t\t\tself.{fname}.is_null = true;")
                lines.append("\t\t}")
                lines.append("\t\telse")
                lines.append("\t\t{")
                self.dec(t, f"self.{fname}.value", v, lines, "\t\t\t", ptr=is_ptr)
                lines.append("\t\t}")
                lines.append("\t}")
            else:
                lines.append(f"\tif (catch _err = {v}_opt) return MISSING_FIELD~;")
                lines.append(f"\tObject* {v} = {v}_opt;")
                if not nullable:
                    lines.append(f"\tif ({v}.is_null()) return DECODE_ERROR~;")
                self.dec(t, f"self.{fname}", v, lines, "\t", ptr=is_ptr)
        lines.append("\treturn self;")
        lines.append("}")
        lines.append("")
        self.codec.extend(lines)

    def emit_or_codec(self, name, variants):
        tag = self.or_tag[name]
        # encode
        lines = self.fn_doc(
            f"Serialize the `{name}` union as its active variant; the NONE variant becomes JSON null.",
            params=[("a", "allocator that owns the returned DOM")],
            returns="the active variant as JSON, or null when no variant is set",
            requires=self.encode_requires_or(tag, variants),
        )
        lines += [f"fn Object* {name}.to_object(&self, Allocator a)", "{"]
        lines.append("\tswitch (self.kind)")
        lines.append("\t{")
        lines.append(f"\t\tcase NONE:")
        lines.append("\t\t\treturn object::new_null();")
        for v, k, fname, vptr in variants:
            lines.append(f"\t\tcase {k}:")
            ev = self.enc(v, f"self.{fname}", lines, "\t\t\t", ptr=vptr)
            lines.append(f"\t\t\treturn {ev};")
        lines.append("\t}")
        lines.append("}")
        lines.append("")
        self.codec.extend(lines)

        # decode
        lines = self.fn_doc(
            f"Decode the `{name}` union by probing variants in required-key order (narrowest first).",
            params=[
                ("a", "allocator that owns any data referenced by the result"),
                ("_o", "the JSON value; may be null when the union allows it"),
            ],
            returns="the decoded union with `kind` set to the matched variant",
            returns_opt=(
                "DECODE_ERROR, MISSING_FIELD, TYPE_MISMATCH",
                "the first variant whose shape matches, or TYPE_MISMATCH",
            ),
        )
        lines += [f"fn {name}? decode_{snake(name)}(Allocator a, Object* _o)", "{"]
        lines.append(f"\t{name} self;")
        if any(i["kind"] == "base" and i["name"] == "null"
               for i in self.g.or_types[name]["items"]):
            lines.append("\tif (_o.is_null())")
            lines.append("\t{")
            lines.append(f"\t\tself.kind = {tag}.NONE;")
            lines.append("\t\treturn self;")
            lines.append("\t}")
        unreachable_tail = False
        for v, k, fname, vptr in variants:
            guard = self.variant_guard(v, "_o")
            lines.append(f"\t// {k}")
            if guard == "true":
                # catch-all variant: emit it unconditionally, nothing can follow.
                self.dec(v, f"self.{fname}", "_o", lines, "\t", ptr=vptr)
                lines.append(f"\tself.kind = {tag}.{k};")
                lines.append("\treturn self;")
                unreachable_tail = True
                break
            lines.append(f"\tif ({guard})")
            lines.append("\t{")
            self.dec(v, f"self.{fname}", "_o", lines, "\t\t", ptr=vptr)
            lines.append(f"\t\tself.kind = {tag}.{k};")
            lines.append("\t\treturn self;")
            lines.append("\t}")
        if not unreachable_tail:
            lines.append("\treturn TYPE_MISMATCH~;")
        lines.append("}")
        lines.append("")
        self.codec.extend(lines)

    def variant_guard(self, v, src):
        kind = v["kind"]
        if kind == "base":
            name = v["name"]
            if name in ("integer", "uinteger"):
                return f"{src}.is_int()"
            if name == "decimal":
                return f"{src}.is_float() || {src}.is_int()"
            if name in ("string", "DocumentUri", "URI"):
                return f"{src}.is_string()"
            if name == "boolean":
                return f"{src}.is_bool()"
            if name == "null":
                return f"{src}.is_null()"
        if kind == "reference":
            name = v["name"]
            if name in self.g.aliases:
                inner = self.g.aliases[name]
                if inner["kind"] == "base":
                    return self.variant_guard(inner, src)
                if inner["kind"] == "array":
                    return f"{src}.is_array()"
                if inner["kind"] == "map":
                    return f"{src}.is_map()"
                return "true"
            if name in self.g.enums:
                base = self.g.enums[name]["type"].get("name")
                if base == "string":
                    return f"{src}.is_string()"
                return f"{src}.is_int()"
            if name in self.g.structs:
                # a struct variant is a candidate only if its required keys are there,
                # otherwise a narrower variant (e.g. one with fewer required fields)
                # would never be matched.
                req = [p["name"] for p in self.g.flat_props(name) if not p.get("optional")]
                if not req:
                    return f"{src}.is_map()"
                cond = " && ".join(f'{src}.has_key("{k}")' for k in req)
                return f"{src}.is_map() && {cond}"
            return f"{src}.is_map()"
        if kind == "array":
            return f"{src}.is_array()"
        if kind == "map":
            return f"{src}.is_map()"
        if kind == "literal":
            return f"{src}.is_map()"
        if kind == "tuple":
            return f"{src}.is_array()"
        if kind == "stringLiteral":
            return f"{src}.is_string()"
        if kind == "or":
            return "true"
        return "true"

    # ------------------------------------------------------------------ defaults
    SCALARS = ("string", "integer", "uinteger", "decimal", "boolean")

    def blank_fn(self, name):
        """Name of the generated minimal-instance constructor for a type."""
        return f"blank_{snake(name)}"

    def required_key_count(self, v):
        """How many required keys a variant demands; used to order decode probes."""
        if v["kind"] == "reference" and v["name"] in self.g.structs:
            return len([p for p in self.g.flat_props(v["name"]) if not p.get("optional")])
        if v["kind"] == "literal":
            return 1
        return 0

    def or_blank_choice(self, name):
        """Pick the variant a blank or-type value uses: a scalar if possible, else the
        cheapest blankable structure. Returns (tag, statement-or-None).

        Variants are stored widest-first for decoding; blanks iterate narrowest-first so
        that a minimal instance carries as few fabricated keys as possible."""
        variants = sorted(self.or_variants[name], key=lambda e: self.required_key_count(e[0]))
        for v, k, fname, vptr in variants:
            if v["kind"] == "base" and v["name"] in self.SCALARS:
                return k, None
            if vptr:
                continue
            if v["kind"] == "reference" and v["name"] in self.g.structs:
                return k, f"\tself.{fname} = {self.blank_fn(v['name'])}(a);"
            if v["kind"] in ("or", "tuple", "literal"):
                inner = self.g.type_names.get(id(v))
                if inner:
                    return k, f"\tself.{fname} = blank_{snake(inner)}(a);"
            if v["kind"] == "stringLiteral":
                return k, f'\tself.{fname} = "{self.escape_string(v["value"])}";'
        return "NONE", None

    def blank_value(self, t, target, owner):
        """One statement giving `target` a usable default, or None if zeroed is enough."""
        kind = t["kind"]
        if kind == "reference":
            name = t["name"]
            if name in OPAQUE_ALIASES:
                return None
            if name in self.g.aliases:
                inner = self.g.aliases[name]
                if inner["kind"] == "or":
                    return f"\t{target} = blank_{snake(name)}(a);"
                return self.blank_value(inner, target, owner)
            if name in self.g.enums:
                if self.g.enums[name]["type"].get("name") == "string":
                    return None
                first = self.g.enums[name]["values"][0]
                return f"\t{target} = {name}.{const_name(first['name'])};"
            if name == owner:
                return None
            if name in self.g.structs or name in self.g.or_types \
                    or name in self.g.tuples or name in self.g.literals:
                return f"\t{target} = blank_{snake(name)}(a);"
            return None
        if kind == "map":
            return f"\t{target}.init(a);"
        if kind == "stringLiteral":
            return f'\t{target} = "{self.escape_string(t["value"])}";'
        if kind in ("or", "tuple", "literal"):
            return f"\t{target} = blank_{snake(self.g.type_names[id(t)])}(a);"
        return None

    def emit_blank_struct(self, name):
        lines = self.fn_doc(
            f"Build the minimal `{name}`: required members filled in, optional members left absent.",
            params=[("a", "allocator for nested maps and unions")],
            returns="a value that always encodes",
        )
        lines += [f"fn {name} {self.blank_fn(name)}(Allocator a)", "{"]
        lines.append(f"\t{name} self;")
        for p in self.g.flat_props(name):
            if p.get("optional"):
                continue
            stmt = self.blank_value(p["type"], f"self.{self.field_name(p['name'])}", name)
            if stmt:
                lines.append(stmt)
        lines.append("\treturn self;")
        lines.append("}")
        lines.append("")
        self.decls.extend(lines)

    def emit_blank_or(self, name):
        tag = self.or_tag[name]
        kind, stmt = self.or_blank_choice(name)
        lines = self.fn_doc(
            f"Build the minimal `{name}` union: the variant with the fewest required keys is selected.",
            params=[("a", "allocator for nested data")],
            returns="a value that always encodes",
        )
        lines += [f"fn {name} {self.blank_fn(name)}(Allocator a)", "{", f"\t{name} self;"]
        lines.append(f"\tself.kind = {tag}.{kind};")
        if stmt:
            lines.append(stmt)
        lines.append("\treturn self;")
        lines.append("}")
        lines.append("")
        self.decls.extend(lines)

    def emit_blank_plain(self, name):
        out = self.fn_doc(
            f"Build the minimal `{name}`; it carries no members, so it is all zeroes.",
            params=[("a", "allocator; unused, kept for a uniform call shape")],
            returns="a value that always encodes",
        )
        out += [
            f"fn {name} {self.blank_fn(name)}(Allocator a)",
            "{",
            f"\t{name} self;",
            "\treturn self;",
            "}",
            "",
        ]
        self.decls.extend(out)

    # --------------------------------------------------------------- testability
    def or_testable(self, name):
        kind, _stmt = self.or_blank_choice(name)
        return kind != "NONE"

    def testable(self, t, seen=frozenset()):
        kind = t["kind"]
        if kind in ("base", "stringLiteral", "literal", "tuple"):
            return True
        if kind in ("array", "map"):
            return self.testable(t["element"] if kind == "array" else t["value"], seen)
        if kind == "or":
            return any(v["kind"] == "base" and v["name"] in self.SCALARS for v in t["items"])
        if kind == "reference":
            name = t["name"]
            if name in OPAQUE_ALIASES or name in seen:
                return True
            if name in self.g.aliases:
                return self.testable(self.g.aliases[name], seen)
            if name in self.g.enums:
                return True
            if name in self.g.structs:
                return all(self.testable(p["type"], seen | {name})
                           for p in self.g.flat_props(name) if not p.get("optional"))
            if name in self.g.or_types:
                return self.or_testable(name)
            return True
        return True

    def emit_tuple(self, name, t):
        items = t["items"]
        c3 = [self.g.c3_type(i) for i in items]
        out = list(doc_block(
            "Fixed-length JSON array: ["
            + ", ".join(self.variant_text(i) for i in items)
            + "].\n\nEncoded positionally (item0 first); decoding requires at least this "
              "many elements."))
        out.extend([f"struct {name}", "{"])
        for i, ty in enumerate(c3):
            out.append(f"\t{ty} item{i};")
        out.append("}")
        out.append("")
        self.decls.extend(out)
        lines = self.fn_doc(
            f"Serialize the `{name}` tuple as a fixed-length JSON array, item0 first.",
            params=[("a", "allocator that owns the returned DOM")],
            returns="a new array holding every item in declaration order",
        )
        lines += [f"fn Object* {name}.to_object(&self, Allocator a)", "{"]
        lines.append("\tObject* _o = object::new_array(a);")
        for i, ty in enumerate(c3):
            ev = self.enc(items[i], f"self.item{i}", lines, "\t")
            lines.append(f"\t_o.push({ev});")
        lines.append("\treturn _o;")
        lines.append("}")
        lines.append("")
        lines += self.fn_doc(
            f"Decode the `{name}` tuple from a JSON array of at least its arity.",
            params=[
                ("a", "allocator that owns any data referenced by the result"),
                ("_o", "the JSON value; it must be an array"),
            ],
            returns="the decoded tuple with every item filled in",
            returns_opt=(
                "TYPE_MISMATCH",
                "the tuple, or TYPE_MISMATCH when the value is not a long-enough array",
            ),
        )
        lines.append(f"fn {name}? decode_{snake(name)}(Allocator a, Object* _o)")
        lines.append("{")
        lines.append(f"\t{name} self;")
        lines.append("\tif (!_o.is_array() || _o.get_len() < 2) return TYPE_MISMATCH~;")
        for i, ty in enumerate(c3):
            v = self.fresh("_e")
            lines.append(f"\tObject* {v} = _o.get_at({i});")
            self.dec(items[i], f"self.item{i}", v, lines, "\t")
        lines.append("\treturn self;")
        lines.append("}")
        lines.append("")
        self.codec.extend(lines)

    def emit_literal(self, name):
        out = list(doc_block("Empty JSON object: a marker type carrying no properties."))
        out.extend([f"struct {name}", "{", "\tchar _reserved;  // zero-sized structs are not allowed", "}"])
        out.append("")
        self.decls.extend(out)
        codec = self.fn_doc(
            f"Serialize the empty `{name}` literal as an empty JSON object.",
            params=[("a", "allocator that owns the returned DOM")],
            returns="a new, empty object",
        )
        codec += [
            f"fn Object* {name}.to_object(&self, Allocator a)",
            "{",
            "\treturn object::new_obj(a);",
            "}",
            "",
        ]
        codec += self.fn_doc(
            f"Decode the empty `{name}` literal; any JSON object is accepted.",
            params=[
                ("a", "allocator; unused, kept for a uniform call shape"),
                ("_o", "the JSON value; it must be an object"),
            ],
            returns="the decoded marker value, which carries no data",
            returns_opt=("TYPE_MISMATCH", "the marker value, or TYPE_MISMATCH for a non-object"),
        )
        codec += [
            f"fn {name}? decode_{snake(name)}(Allocator a, Object* _o)",
            "{",
            f"\t{name} self;",
            "\tif (!_o.is_map()) return TYPE_MISMATCH~;",
            "\treturn self;",
            "}",
            "",
        ]
        self.codec.extend(codec)

    # ------------------------------------------------------------------ methods
    def emit_methods(self):
        out = []
        out.append("// ---------------------------------------------------------------------------")
        out.append("// Protocol method names (requests and notifications)")
        out.append("// ---------------------------------------------------------------------------")
        out.append("")
        entries = []
        taken = set()
        for r in self.g.requests + self.g.notifications:
            base = const_name(r["method"].replace("/", "_").replace("$", ""))
            name = base
            n = 2
            while name in taken:
                name = f"{base}_{n}"
                n += 1
            taken.add(name)
            entries.append((name, r))
        for name, r in entries:
            if r.get("documentation"):
                out.extend(doc_lines(r["documentation"]))
            out.append(f"const String METHOD_{name} = \"{self.escape_string(r['method'])}\";")
        out.append("")
        out.append("enum MethodKind : char")
        out.append("{")
        out.append("\tUNKNOWN,")
        for name, r in entries:
            out.append(f"\t{name},")
        out.append("}")
        out.append("")
        out.append("struct MethodInfo")
        out.append("{")
        out.append("\tMethodKind kind;")
        out.append("\tString name;")
        out.append("\tbool is_request;")
        out.append("\tString params_type;")
        out.append("\tString result_type;")
        out.append("}")
        out.append("")
        out.append("fn MethodKind method_kind(String method)")
        out.append("{")
        out.append("\tswitch (method)")
        out.append("\t{")
        for name, r in entries:
            out.append(f"\t\tcase \"{self.escape_string(r['method'])}\": return MethodKind.{name};")
        out.append("\t\tdefault:")
        out.append("\t\t\treturn MethodKind.UNKNOWN;")
        out.append("\t}")
        out.append("}")
        out.append("")
        out.append("fn String method_name(MethodKind kind)")
        out.append("{")
        out.append("\tswitch (kind)")
        out.append("\t{")
        for name, r in entries:
            out.append(f"\t\tcase {name}: return METHOD_{name};")
        out.append("\t\tcase UNKNOWN:")
        out.append("\t\t\treturn \"\";")
        out.append("\t}")
        out.append("}")
        out.append("")
        out.append("fn bool is_request_kind(MethodKind kind)")
        out.append("{")
        out.append("\tswitch (kind)")
        out.append("\t{")
        out.append("\t\tcase UNKNOWN:")
        out.append("\t\t\treturn false;")
        for name, r in entries:
            if any(r is n for n in self.g.notifications):
                out.append(f"\t\tcase {name}: return false;")
        out.append("\t\tdefault:")
        out.append("\t\t\treturn true;")
        out.append("\t}")
        out.append("}")
        out.append("")
        out.append("fn MethodInfo method_info(MethodKind kind)")
        out.append("{")
        out.append("\tswitch (kind)")
        out.append("\t{")
        for name, r in entries:
            out.append(f"\t\tcase {name}:")
            out.append("\t\t{")
            out.append("\t\t\treturn {")
            out.append(f"\t\t\t\t.kind = MethodKind.{name},")
            out.append(f"\t\t\t\t.name = METHOD_{name},")
            out.append(f"\t\t\t\t.is_request = {'false' if any(r is n for n in self.g.notifications) else 'true'},")
            out.append(f"\t\t\t\t.params_type = \"{self.type_text(r.get('params'))}\",")
            out.append(f"\t\t\t\t.result_type = \"{self.type_text(r.get('result'))}\",")
            out.append("\t\t\t};")
            out.append("\t\t}")
        out.append("\t\tcase UNKNOWN:")
        out.append("\t\tdefault:")
        out.append("\t\t{")
        out.append("\t\t\treturn { .kind = MethodKind.UNKNOWN };")
        out.append("\t\t}")
        out.append("\t}")
        out.append("}")
        out.append("")
        self.decls.extend(out)

    def type_text(self, t):
        if not t:
            return ""
        return self.variant_text(t)

    # ----------------------------------------------------------------------- run
    def run(self):
        self.or_variants = {}
        self.or_tag = {}
        header = [
            "// ---------------------------------------------------------------------------",
            "// lsp_types.c3 - Language Server Protocol types for C3 (c3c 0.8.6)",
            "//",
            f"// Generated by tools/generate.py from the LSP metaModel {self.g.meta['metaData']['version']}",
            "// Do not edit by hand; re-run the generator instead.",
            "//",
            "// Mirrors ribru17/gen-lsp-types, re-imagined for C3:",
            "//   * optional properties use `Field{T}` (present / explicit-null / value)",
            "//   * untagged \"or\" types become a struct with a `kind` tag plus one field per variant",
            "//   * JSON codecs are generated per type in lsp_codec.c3",
            "// ---------------------------------------------------------------------------",
            "",
            "<*",
            " Language Server Protocol types, generated from the official LSP metaModel.",
            "",
            " Every request, notification, structure, enumeration and alias of the",
            " specification is present; nothing is hand-picked. Optional properties use",
            " `Field{T}` so that absent, explicit null and a value stay distinguishable,",
            " untagged unions become a tagged struct, and the JSON codecs live in",
            " `lsp_codec`. Method metadata is reachable through `method_kind` and",
            " `method_info`, and `blank_*` builds the minimal encodable instance of a type.",
            "*>",
            "module lsp_types;",
            "",
            "import std::collections::map;",
            "import std::collections::maybe;",
            "import std::encoding::json;",
            "import std::collections::object;",
            "import std::core::mem;",
            "",
            "// Faults raised by the generated decoders.",
            "excuse DECODE_ERROR, MISSING_FIELD, TYPE_MISMATCH;",
            "",
            "<*",
            " JSON wire key of a member, as written in the protocol.",
            "",
            " `@Json(\"uri\")` is an attribute macro for the standard `@tag(\"json\", \"uri\")`,",
            " so the key of a property is data, not a string literal buried in the codec.",
            " It is readable at compile time:",
            "",
            " - `$reflect(T.member).get_tag(\"json\")` gives the key of one member.",
            " - `$foreach $m : T::members` plus `$m.get_tag(\"json\")` walks a struct.",
            "",
            " `c3c docgen --json` lists `@Json` under the module's `attrdefs`; the key of",
            " an individual member is not part of the JSON output, so reflection is the",
            " way to read it. The generated codec writes exactly these keys, and",
            " `tools/audit.py` cross-checks the two, so a renamed property cannot drift.",
            " Members of an untagged-union wrapper carry no key: the wrapper has no JSON",
            " object of its own, it is written as the object of its active variant.",
            "*>",
            "attrmacro @Json(key) = @tag(\"json\", key);",
            "",
            "<*",
            " Protocol version that introduced a declaration or a member.",
            "",
            " `@Since(\"3.17.0\")` is an attribute macro for `@tag(\"since\", \"3.17.0\")`.",
            " The compiler keeps it and reflection reads it:",
            "",
            " - `T::get_tag(\"since\")` for a struct, enum or constset.",
            " - `$reflect(T.member).get_tag(\"since\")` for a member, and `.has_tag` to test.",
            "",
            " That is the difference from the plain `@since \"3.17.0\"` annotation, which is",
            " documentation the compiler drops. The two are written together and must",
            " agree: the annotation renders in docgen, the tag is what code can read.",
            "",
            " The tag always goes on the declaration line, never inside the doc block: on",
            " 0.8.6 an attribute written in a doc block is accepted and silently ignored,",
            " so a tag placed there reads as absent rather than as an error. Measured",
            " placement, by kind:",
            "",
            " - `struct Foo @Since(\"3.16.0\")`, also for an untagged-union wrapper.",
            " - `enum Foo @Since(\"3.15.0\")` and `constset Foo @Since(\"3.15.0\")`.",
            " - a member, after its `@Json` key.",
            " - an alias takes no attribute at all (`@tag` is not a valid alias attribute),",
            "   so an alias keeps only the annotation.",
            "",
            " Types are tagged, their codec functions are not: a function's version is the",
            " version of the type it encodes, and nothing reads a function tag.",
            "*>",
            "attrmacro @Since(version) = @tag(\"since\", version);",
            "",
            "<*",
            " Presence- and null-aware optional value.",
            "",
            " LSP's schema distinguishes three states for an optional property: the key is",
            " absent (the default), the key is present with the value null, and the key is",
            " present with a value. Field keeps all three:",
            " - present == false: the property is absent (undefined).",
            " - present and is_null: the property is an explicit JSON null.",
            " - present and not is_null: the property carries a value.",
            "",
            " Use set(), set_null() and clear() instead of touching the three flags by hand.",
            "*>",
            "struct Field <Type>",
            "{",
            "\tbool present;  // property was present in the JSON object",
            "\tbool is_null;  // ... and its value was json null",
            "\tType value;",
            "}",
            "",
            "<* True when the property is present and carries a real value. *>",
            "fn bool Field.has_value(&self) @inline",
            "{",
            "\treturn self.present && !self.is_null;",
            "}",
            "",
            "<*",
            " Store a value: the property becomes present and non-null.",
            "",
            " @param value : \"the value to carry\"",
            "*>",
            "fn void Field.set(&self, Type value) @inline",
            "{",
            "\tself.present = true;",
            "\tself.is_null = false;",
            "\tself.value = value;",
            "}",
            "",
            "<* Mark the property present with an explicit JSON null, dropping any value. *>",
            "fn void Field.set_null(&self) @inline",
            "{",
            "\tself.present = true;",
            "\tself.is_null = true;",
            "}",
            "",
            "<* Return the property to its absent state. *>",
            "fn void Field.clear(&self) @inline",
            "{",
            "\t*self = {};",
            "}",
            "",
            "<*",
            " Value or fallback, never touching the flags.",
            "",
            " @param fallback : \"the value to use when the property is absent or null\"",
            " @return \"the stored value, or `fallback`\"",
            "*>",
            "fn Type Field.or(&self, Type fallback) @inline",
            "{",
            "\treturn self.has_value() ? self.value : fallback;",
            "}",
            "",
            "<*",
            " Non-faulting lookup: an empty Maybe when the property is absent or null.",
            "",
            " @return \"the value, or an empty Maybe\"",
            "*>",
            "fn maybe::Maybe{Type} Field.get(&self) @inline",
            "{",
            "\tif (!self.has_value()) return {};",
            "\treturn { .value = self.value, .has_value = true };",
            "}",
            "",
            "<*",
            " Contract helper: true when every element fits the LSP `uinteger` range.",
            "",
            " `uinteger` is 0 .. 2^31-1 while C3's `uint` is wider, so an array member",
            " cannot be checked inline; its `@require` calls this instead.",
            "",
            " @param values : \"the array to inspect\"",
            " @return \"true when no element exceeds 2^31-1\"",
            "*>",
            "fn bool all_uintegers(uint[] values) @inline",
            "{",
            "\tforeach (v : values)",
            "\t{",
            "\t\tif (v > 2147483647) return false;",
            "\t}",
            "\treturn true;",
            "}",
            "",
            "<*",
            " Contract helper: true when every element fits the LSP `integer` range.",
            "",
            " `integer` is -2^31 .. 2^31-1 while C3's `long` is wider, so an array member",
            " cannot be checked inline; its `@require` calls this instead.",
            "",
            " @param values : \"the array to inspect\"",
            " @return \"true when every element lies in -2^31 .. 2^31-1\"",
            "*>",
            "fn bool all_integers(long[] values) @inline",
            "{",
            "\tforeach (v : values)",
            "\t{",
            "\t\tif (v < -2147483648 || v > 2147483647) return false;",
            "\t}",
            "\treturn true;",
            "}",
            "",
            "<* Placeholder type for the JSON `null` literal. *>",
            "struct NullValue",
            "{",
            "\tchar _reserved;  // zero-sized structs are not allowed",
            "}",
            "",
            "<*",
            " A `DocumentUri` is a URI as defined by RFC 3986, encoded as a string.",
            " The LSP specification requires `file` URIs in the `file://` scheme for",
            " documents on disk; other schemes are transport dependent.",
            "",
            " @since \"3.0.0\"",
            "*>",
            "alias DocumentUri = String;",
            "<*",
            " Alias of `DocumentUri`, kept for symmetry with the metaModel where both",
            " `URI` and `DocumentUri` refer to the same base type.",
            "",
            " @since \"3.0.0\"",
            "*>",
            "alias Uri = String;",
            "<*",
            " A regular expression pattern, as defined by ECMA-262, carried as a string",
            " without delimiters or flags.",
            "",
            " @since \"3.0.0\"",
            "*>",
            "alias RegExp = String;",
            "",
        ]
        # fix the Field struct text (placeholder above is wrong on purpose to keep alignment)
        for name, st in self.g.structs.items():
            self.emit_struct(name, st)
        for name, e in self.g.enums.items():
            self.emit_enum(name, e)
        for name, t in self.g.aliases.items():
            self.emit_alias(name, t)
        for name, t in self.g.or_types.items():
            self.emit_or_type(name, t)
        for name, t in self.g.tuples.items():
            self.emit_tuple(name, t)
        for name in self.g.literals:
            self.emit_literal(name)
        self.emit_methods()
        self.emit_blanks()

        # codecs for every generated composite type
        for name, st in self.g.structs.items():
            self.emit_struct_codec(name, st)
        for name, variants in self.or_variants.items():
            self.emit_or_codec(name, variants)

        return header + self.decls, [
            "module lsp_types;",
            "",
            "import std::collections::map;",
            "import std::collections::object;",
            "import std::core::mem;",
            "import std::encoding::json;",
            "",
            "// ---------------------------------------------------------------------------",
            "// lsp_codec.c3 - generated JSON codecs (Object* DOM, std::encoding::json)",
            "//",
            "// Encoding is a method (`value.to_object(a)`) because the receiver is typed;",
            "// decoding is a free function (`decode_x(a, obj)`) because a C3 method must take",
            "// its own type as the first parameter.",
            "// ---------------------------------------------------------------------------",
            "",
        ] + self.codec

    def emit_blanks(self):
        self.decls.extend([
            "// ---------------------------------------------------------------------------",
            "// Minimal constructors: every map field is initialized, every required",
            "// constset is set to its first valid member, required string literals get",
            "// their mandated value. Optional properties stay absent.",
            "// ---------------------------------------------------------------------------",
            "",
        ])
        for name in self.g.structs:
            self.emit_blank_struct(name)
        for name in self.g.or_types:
            self.emit_blank_or(name)
        for name in list(self.g.tuples) + list(self.g.literals):
            self.emit_blank_plain(name)

    def emit_roundtrip_tests(self):
        """Generate test/generated_roundtrip_test.c3: encode -> decode -> encode per type."""
        out = [
            "<*",
            " Round-trip tests for every generated codec.",
            "",
            " For each type the codecs can handle, build the blank instance, encode it,",
            " decode it back, encode that again, and require the two JSON documents to be",
            " identical. Generated by tools/generate.py; run with `c3c test`.",
            "*>",
            "module lsp_roundtrip_test;",
            "",
            "import lsp_types;",
            "import std::collections::object;",
            "import std::core::mem;",
            "import std::encoding::json;",
            "",
        ]
        skipped = []
        cases = []
        for name in self.g.structs:
            if self.testable({"kind": "reference", "name": name}):
                cases.append((name, f"decode_{snake(name)}"))
            else:
                skipped.append(name)
        for name in self.g.or_types:
            if self.or_testable(name):
                cases.append((name, f"decode_{snake(name)}"))
            else:
                skipped.append(name)
        for name in self.g.tuples:
            cases.append((name, f"decode_{snake(name)}"))
        for name in self.g.literals:
            cases.append((name, f"decode_{snake(name)}"))

        used = set()
        for i, (name, decode) in enumerate(cases):
            fn = f"roundtrip_{snake(name)}"
            base = fn
            n = 2
            while fn in used:
                fn = f"{base}_{n}"
                n += 1
            used.add(fn)
            out.extend([
                f"fn void {fn}() @test",
                "{",
                f"\t{name} value = lsp_types::{self.blank_fn(name)}(tmem);",
                "\tObject* first = value.to_object(tmem);",
                f"\t{name} back = lsp_types::{decode}(tmem, first)!!;",
                "\tObject* second = back.to_object(tmem);",
                "\tString a = json::marshal_try(tmem, first)!!;",
                "\tString b = json::marshal_try(tmem, second)!!;",
                f"\tassert(a == b, \"{name} round-trip: %s != %s\", a, b);",
                "}",
                "",
            ])
        if skipped:
            out.append("// Types without a deterministic blank form (union of structures only):")
            for name in skipped:
                out.append(f"//   {name}")
            out.append("")
        self.test_cases = len(cases)
        self.skipped = skipped
        return out


def keyword_escape_test_source():
    """A C3 source file that compiles only if the reserved-word table is right.

    Every reserved word appears as a member name with its trailing underscore;
    the seven near-misses appear raw. If the table ever drifts — a keyword left
    unescaped, or a plain identifier escaped — `c3c test` stops compiling.
    """
    out = [
        "<*",
        " Compile-time proof for the C3 reserved-word table.",
        "",
        " Every reserved word of C3 0.8.6 is usable once escaped with a trailing",
        " underscore, and the names that only *look* reserved (`self`, `new`, ...) are",
        " usable as they are. Generated by tools/generate.py.",
        "*>",
        "module lsp_keyword_escape_test;",
        "",
        "// 67 reserved words, each escaped.",
        "struct Escaped",
        "{",
    ]
    for word in sorted(C3_KEYWORDS):
        out.append(f"\tString {word}_;")
    out.extend([
        "}",
        "",
        "// Legal member names that people mistake for keywords.",
        "struct NotEscaped",
        "{",
    ])
    for word in sorted(C3_NOT_KEYWORDS):
        out.append(f"\tString {word};")
    out.extend([
        "}",
        "",
        "fn void test_reserved_words_are_usable_when_escaped() @test",
        "{",
        "\tEscaped e;",
    ])
    for word in sorted(C3_KEYWORDS):
        out.append(f'\te.{word}_ = "{word}";')
    out.extend([
        '\tassert(e.static_ == "static", "static_ keeps its value");',
        '\tassert(e.foreach_r_ == "foreach_r", "foreach_r_ keeps its value");',
        '\tassert(e.untypedlist_ == "untypedlist", "untypedlist_ keeps its value");',
        "}",
        "",
        "fn void test_non_keywords_need_no_escape() @test",
        "{",
        "\tNotEscaped n;",
    ])
    for word in sorted(C3_NOT_KEYWORDS):
        out.append(f'\tn.{word} = "{word}";')
    out.extend([
        '\tassert(n.self == "self", "self is a plain member name");',
        '\tassert(n.new == "new", "new is a plain member name");',
        "}",
        "",
    ])
    return out


def main():
    if len(sys.argv) > 1 and sys.argv[1] == "--self-test":
        sys.exit(self_test())
    meta_path = sys.argv[1] if len(sys.argv) > 1 else os.path.join(HERE, "metaModel.json")
    with open(meta_path, encoding="utf-8") as f:
        meta = json.load(f)
    gen = Gen(meta)
    gen.build()
    emitter = Emit(gen)
    decls, codec = emitter.run()
    tests = emitter.emit_roundtrip_tests()
    os.makedirs(os.path.join(ROOT, "src"), exist_ok=True)
    os.makedirs(os.path.join(ROOT, "test"), exist_ok=True)
    with open(os.path.join(ROOT, "src", "lsp_types.c3"), "w", encoding="utf-8", newline="\n") as f:
        f.write("\n".join(decls) + "\n")
    with open(os.path.join(ROOT, "src", "lsp_codec.c3"), "w", encoding="utf-8", newline="\n") as f:
        f.write("\n".join(codec) + "\n")
    with open(os.path.join(ROOT, "test", "generated_roundtrip_test.c3"), "w", encoding="utf-8", newline="\n") as f:
        f.write("\n".join(tests) + "\n")
    with open(os.path.join(ROOT, "test", "keyword_escape_test.c3"), "w", encoding="utf-8", newline="\n") as f:
        f.write("\n".join(keyword_escape_test_source()) + "\n")
    print(f"structs={len(gen.structs)} aliases={len(gen.aliases)} enums={len(gen.enums)} "
          f"or-types={len(gen.or_types)} tuples={len(gen.tuples)} literals={len(gen.literals)}")
    print(f"roundtrip tests={emitter.test_cases} skipped={len(emitter.skipped)}")
    for d in gen.diagnostics:
        print("note:", d)


if __name__ == "__main__":
    main()
