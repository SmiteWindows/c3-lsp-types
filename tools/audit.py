"""Structural audit: does the generated C3 match metaModel.json exactly?

This is the check that does not depend on running C3 code, and it covers the
cases the round-trip tests cannot reach (types that `blank_*` cannot build):

  * every structure has exactly its flattened property set (own + `extends` +
    `mixins`, own definition winning on a name clash) with the right
    optionality (`Field{T}` vs plain `T`);
  * every integer enumeration is a `constset` carrying each declared value;
  * every string enumeration has one constant per declared value;
  * the method table covers every request and notification and nothing else.

Usage:
    python tools/audit.py [metaModel.json]

Exit code is 0 when clean, 1 when anything differs.
"""

import json
import os
import re
import sys

TOOLS = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.dirname(TOOLS)
sys.path.insert(0, TOOLS)
import generate as G  # noqa: E402  (reuse the name mapping, do not duplicate it)

MM = sys.argv[1] if len(sys.argv) > 1 else os.path.join(TOOLS, "metaModel.json")


def index_declarations(lines):
    """name -> (kind, body lines, @Since tag or None).

    Bodies run to the first line that is just '}'. A declaration line may carry the
    `@Since("3.16.0")` tag after its name, so the pattern has to allow it; a
    generic header (`struct Field <Type>`) has no tag and no parentheses.
    """
    decls = {}
    for i, line in enumerate(lines):
        m = re.match(r'^(struct|enum|constset) ([A-Za-z_0-9]+)(?: <[^>]*>)?(?: @Since\("([^"]*)"\))?\s*$', line)
        if not m:
            continue
        j = i + 1
        while j < len(lines) and lines[j] != "}":
            j += 1
        decls[m.group(2)] = (m.group(1), lines[i : j + 1], m.group(3))
    return decls


# One struct member: `<type> <name> @Json("<wire key>") @Since("<version>");`.
# Both annotations are optional so that a member which lost one is reported
# instead of skipped.
MEMBER_RE = re.compile(
    r'^\t(\S.*?)\s+([A-Za-z_0-9]+)(?:\s+@Json\("([^"]*)"\))?(?:\s+@Since\("([^"]*)"\))?;'
)


def read_codec_keys():
    """struct name -> wire keys written by its `to_object`, in order.

    The codec is the second, independent statement of the same fact: if a member
    is renamed in one place and not the other, the JSON silently changes shape,
    which no round-trip test can catch because both sides move together.
    """
    path = os.path.join(ROOT, "src", "lsp_codec.c3")
    lines = open(path, encoding="utf-8").read().split("\n")
    keys = {}
    current = None
    for line in lines:
        m = re.match(r"fn Object\* ([A-Za-z_0-9]+)\.to_object", line)
        if m:
            current = m.group(1)
            keys.setdefault(current, [])
            continue
        if current is None:
            continue
        if line == "}":
            current = None
            continue
        for k in re.findall(r'_o\.set\("([^"]*)"', line):
            if k not in keys[current]:
                keys[current].append(k)
    return keys


def audit_enums(meta, src_text, codec_text):
    """Closed integer sets are range-checked; open ones are left open.

    The metaModel marks an integer enumeration `supportsCustomValues` when the
    listed values are only the predefined ones (LSPErrorCodes, WatchKind). The
    inverse -- an unlisted value of a *closed* set -- is a protocol violation and
    must be refused on decode, which is what the per-enum membership test does.
    """
    problems = []
    ints = {
        e["name"]: [v["value"] for v in e["values"]]
        for e in meta["enumerations"]
        if e["type"].get("name") != "string"
    }
    open_enums = {e["name"] for e in meta["enumerations"] if e.get("supportsCustomValues")}

    used = set()

    def walk(t):
        if isinstance(t, dict):
            if t.get("kind") == "reference" and t.get("name") in ints:
                used.add(t["name"])
            for v in t.values():
                walk(v)
        elif isinstance(t, list):
            for v in t:
                walk(v)

    for s in meta["structures"]:
        for p in s.get("properties", []):
            walk(p["type"])
    for m in meta["requests"] + meta["notifications"]:
        walk(m.get("params", []))
        walk(m.get("result", {}))
        walk(m.get("errorData", {}))

    sites_checked = 0
    for name, values in ints.items():
        helper = G.snake(name) + "_is_declared"
        m = re.search(
            r"fn bool " + re.escape(helper) + r"\(long v\) @inline\n\{\n\treturn (.*?);",
            src_text,
        )
        sites = len(re.findall(r"\b" + re.escape(helper) + r"\(", codec_text))
        if name in open_enums:
            if m or sites:
                problems.append(f"{name}: open set is range-checked (it must accept unknown values)")
            continue
        if name in used and not m:
            problems.append(f"{name}: closed set has no membership test")
            continue
        if not m:
            continue
        got = sorted(int(x) for x in re.findall(r"v == (-?\d+)", m.group(1)))
        if got != sorted(values):
            problems.append(f"{name}: membership test {got} != declared {sorted(values)}")
        if name in used and sites == 0:
            problems.append(f"{name}: membership test exists but no decoder calls it")
        sites_checked += sites

    return problems, sites_checked, len([n for n in open_enums if n in ints])


def audit_codec_docs(meta, structures, props_of):
    """Every codec function is documented, and every numeric member is constrained.

    Two kinds of failure this catches that a round-trip test cannot:
      * a generated function that lost its `<* ... *>` block (docs are part of the API);
      * a numeric member whose `@require` is missing, so release builds would emit an
        out-of-spec value silently.
    """
    problems = []
    codec = open(os.path.join(ROOT, "src", "lsp_codec.c3"), encoding="utf-8").read().split("\n")

    def doc_of(idx):
        """The `<**>` block immediately above line `idx`, or None."""
        if idx == 0 or codec[idx - 1].strip() != "*>":
            return None
        j = idx - 1
        while j >= 0 and codec[j].strip() != "<*":
            j -= 1
        return codec[j:idx] if j >= 0 else None

    doc_count = 0
    for i, line in enumerate(codec):
        if not (line.startswith("fn ") and (".to_object(&self" in line or "? decode_" in line)):
            continue
        doc = doc_of(i)
        if doc is None:
            problems.append(f"undocumented codec function: {line.strip()}")
            continue
        doc_count += 1
        if not any(l.strip().startswith('@return "') for l in doc):
            problems.append(f"{line.strip()}: doc block has no @return")
        if ".to_object(&self" not in line:
            continue
        # encode side: the struct's numeric members must all be pinned by a contract
        m = re.match(r"fn Object\* ([A-Za-z_0-9]+)\.to_object", line)
        if not m:
            continue
        c3name = m.group(1)
        json_name = next((n for n in structures if G.pascal(n) == c3name), None)
        if json_name is None:
            continue
        reqs = [l for l in doc if l.strip().startswith("@require")]
        for pname, p in props_of(json_name):
            t = p["type"]
            field = G.c3_field_name(pname)
            if t.get("kind") == "base" and t.get("name") in ("integer", "uinteger"):
                if not any(field in r for r in reqs):
                    problems.append(f"{c3name}.{field}: numeric member has no @require")
            elif t.get("kind") == "array":
                el = t.get("element", {})
                if el.get("kind") == "base" and el.get("name") in ("integer", "uinteger"):
                    helper = "all_uintegers" if el["name"] == "uinteger" else "all_integers"
                    if not any(helper in r for r in reqs):
                        problems.append(f"{c3name}.{field}: {helper} contract missing")

    # unions that carry an integer arm must guard it with `self.kind != ...`
    or_codec = 0
    union_ok = []
    for i, line in enumerate(codec):
        m = re.match(r"fn Object\* ([A-Za-z_0-9]+)\.to_object", line)
        if not m:
            continue
        name = m.group(1)
        # or types are not named in metaModel; inspect the generated struct instead
        decl = DECLS.get(name)
        if not decl or decl[0] != "struct":
            continue
        body = "\n".join(decl[1])
        if "Kind kind;" not in body:
            continue
        if not re.search(r"^\t(u?long|uint|long)\s", body, re.M):
            continue
        or_codec += 1
        doc = doc_of(i) or []
        if not any("self.kind !=" in l for l in doc):
            problems.append(f"{name}: integer union arm has no @require")
        else:
            union_ok.append(name)

    # A decoder may only raise faults its doc block names. The contract is what a
    # caller catches on, so a fault that appears in the body but not in the doc is
    # worse than an undocumented function: it invites an unwrap that traps.
    fault_sites = 0
    for i, line in enumerate(codec):
        if not (line.startswith("fn ") and "? decode_" in line):
            continue
        j = i + 1
        while j < len(codec) and codec[j] != "}":
            j += 1
        raised = set(re.findall(r"return ([A-Z_][A-Z_0-9]*)~;", "\n".join(codec[i:j])))
        documented = set()
        for l in doc_of(i) or []:
            s = l.strip()
            if s.startswith("@return?"):
                documented |= set(re.findall(r"[A-Z_][A-Z_0-9]*", s[len("@return?"):].split(":")[0]))
        if raised - documented:
            problems.append(f"{line.strip()}: raises {sorted(raised - documented)}, doc omits it")
        fault_sites += 1

    # doc-comment format: C3 has one doc form (`<* ... *>`), one annotation form
    # (`@tag name : "description"`), and the standard library quotes descriptions
    # rather than turning them into inline code with backticks.
    for fname in ("src/lsp_types.c3", "src/lsp_codec.c3", "src/lsp_rpc.c3"):
        path = os.path.join(ROOT, fname)
        for n, line in enumerate(open(path, encoding="utf-8").read().split("\n"), 1):
            s = line.strip()
            if s.startswith("//!"):
                problems.append(f"{fname}:{n}: '//!' is a plain comment, not a doc comment")
            if "<summary>" in s or "</summary>" in s or "<param name=" in s or s.startswith("<return>"):
                problems.append(f"{fname}:{n}: XML-style tag inside a C3 doc comment")
            if s.startswith("@") and ": `" in s:
                problems.append(f"{fname}:{n}: annotation description uses backticks, expected \"...\"")

    print(f"codec functions documented: {doc_count}")
    print(f"unions with integer arms guarded: {or_codec} ({', '.join(sorted(union_ok))})")
    return problems



def doc_above(lines, idx):
    """The `<* ... *>` block immediately above line `idx`, or None."""
    if idx == 0 or lines[idx - 1].strip() != "*>":
        return None
    j = idx - 1
    while j >= 0 and lines[j].strip() != "<*":
        j -= 1
    return lines[j : idx + 1] if j >= 0 else None


def since_versions(value):
    """Version part of a metaModel `since` value.

    The metaModel is not uniform: `"3.16.0"`, `"3.16.0."`, `"version 3.12.0"` and
    `"3.17.0 - support for ..."` all occur. The generator already normalises all
    four, so the audit asks it rather than keeping a second, weaker parser that
    would disagree exactly where it matters.
    """
    return G.split_since(value)[0]


VERSION_RE = re.compile(r"\b\d+\.\d+(?:\.\d+)?\b")


def mentioned_versions(text):
    """Versions that appear in a chunk of metaModel documentation."""
    return set(VERSION_RE.findall(text or ""))


def audit_since(meta, structures):
    """A version is stated twice, and the two statements must agree.

    Every versioned declaration carries a `@Since("3.17.0")` tag and an
    `@since "3.17.0"` annotation. Both are emitted on purpose: the compiler keeps
    the tag and drops the annotation, so only the tag is readable by code
    (`T::get_tag("since")`), while only the annotation is rendered by docgen.
    This audit is what keeps them from drifting apart.

    The failure modes worth catching without a compiler run:
      * a versioned declaration with no tag, or with a different one;
      * a tag on a declaration the metaModel does not version (invented data);
      * a tag on an alias: C3 rejects every attribute there ("`@tag` is not a
        valid alias attribute"), so an alias keeps only the annotation;
      * a tag inside a doc block, where 0.8.6 accepts the text and silently drops
        it, which would read as "no version" rather than as an error;
      * a version that leaked metaModel prose into the annotation
        (`@since "3.18.0 ServerInfo type name added."`), which is not a version;
      * free text placed after an annotation, which C3 rejects outright
        ("Expected a directive starting with '@' here").
    """
    problems = []
    annotations = tags = 0
    by_c3 = {}
    for s in meta["structures"]:
        by_c3[G.pascal(s["name"])] = s
    for e in meta["enumerations"]:
        by_c3[G.pascal(e["name"])] = e
    for a in meta["typeAliases"]:
        by_c3[G.pascal(a["name"])] = a
    files = ["src/lsp_types.c3", "src/lsp_codec.c3", "src/lsp_rpc.c3"]
    for fname in files:
        path = os.path.join(ROOT, fname)
        lines = open(path, encoding="utf-8").read().split("\n")
        for n, line in enumerate(lines):
            s = line.strip()
            if "@since" in s and not s.startswith("@since") and not re.search(r"`@since[^`]*`", s):
                problems.append(f"{fname}:{n + 1}: '@since' inside prose: {s[:60]!r}")
            if s.startswith("@since"):
                annotations += 1
                if not re.fullmatch(r'@since "[0-9]+\.[0-9]+(?:\.[0-9]+)?"', s):
                    problems.append(f"{fname}:{n + 1}: {s!r} is not '@since \"<version>\"'")
            # A tag inside a doc block is dead text on 0.8.6; only the declaration
            # line and a struct member may carry one.
            if s.startswith("@Since("):
                problems.append(f"{fname}:{n + 1}: @Since tag inside a doc block: {s[:50]!r}")
            # An alias takes no attribute at all; it is matched here because its
            # declaration line does not have the shape the loop below expects.
            if s.startswith("alias ") and "@Since(" in s:
                problems.append(f"{fname}:{n + 1}: alias carries a tag: {s[:50]!r}")
        # declarations whose metaModel entry pins a version
        for n, line in enumerate(lines):
            m = re.match(
                r'^(struct|enum|constset|alias) ([A-Za-z_0-9]+)(?: <[^>]*>)?(?: @Since\("([^"]*)"\))?\s*$',
                line,
            )
            if not m:
                continue
            kind, c3name, tag = m.group(1), m.group(2), m.group(3)
            want = since_versions((by_c3.get(c3name) or {}).get("since"))
            if tag:
                tags += 1
                if kind == "alias":
                    problems.append(f"{fname}:{n + 1}: {c3name}: an alias cannot carry a tag")
                elif want is None:
                    problems.append(
                        f"{fname}:{n + 1}: {c3name} carries @Since(\"{tag}\") "
                        f"but the metaModel does not version it"
                    )
                elif tag != want:
                    problems.append(f"{fname}:{n + 1}: {c3name}: tag {tag} != metaModel {want}")
            elif want and kind != "alias":
                problems.append(f"{fname}:{n + 1}: {c3name} has since {want} but no @Since tag")
            if not want:
                continue
            doc = doc_above(lines, n)
            if doc is None and m.group(1) == "struct":
                # untagged unions are emitted as `enum XKind[2]` + `struct X`; the
                # documentation block sits above the discriminant enum
                tag_re = re.compile(rf"^enum {re.escape(c3name)}Kind\d* : char")
                back = next(
                    (k for k in range(n - 1, max(n - 60, 0), -1) if tag_re.match(lines[k])), None
                )
                if back is not None:
                    doc = doc_above(lines, back)
            if doc is None:
                problems.append(f"{fname}:{n + 1}: {c3name} has since {want} but no doc block")
            elif not any(l.strip() == f'@since "{want}"' for l in doc):
                problems.append(f"{fname}:{n + 1}: {c3name}: missing '@since \"{want}\"'")
        # free text after the first annotation inside a doc block
        i = 0
        while i < len(lines):
            if lines[i].strip() != "<*":
                i += 1
                continue
            j = i + 1
            seen_annotation = False
            while j < len(lines) and lines[j].strip() != "*>":
                s = lines[j].strip()
                if s.startswith("@"):
                    seen_annotation = True
                elif s and seen_annotation:
                    problems.append(f"{fname}:{j + 1}: free text after an annotation: {s[:50]!r}")
                j += 1
            i = j + 1
    # both codec functions of a versioned struct must carry the same annotation
    codec = open(os.path.join(ROOT, "src", "lsp_codec.c3"), encoding="utf-8").read().split("\n")
    codec_docs = 0
    for n, line in enumerate(codec):
        m = re.match(r"fn Object\* ([A-Za-z_0-9]+)\.to_object|fn (\w+)\? decode_(\w+)\(", line)
        if not m:
            continue
        c3name = m.group(1) or G.pascal(m.group(3))
        entry = structures.get(next((k for k in structures if G.pascal(k) == c3name), None), {})
        want = since_versions(entry.get("since"))
        if not want:
            continue
        codec_docs += 1
        doc = doc_above(codec, n) or []
        if not any(l.strip() == f'@since "{want}"' for l in doc):
            problems.append(f"src/lsp_codec.c3:{n + 1}: {c3name} codec missing '@since \"{want}\"'")
    member_lines = open(os.path.join(ROOT, "src", "lsp_types.c3"), encoding="utf-8").read().split("\n")
    member_tags = sum(1 for l in member_lines if MEMBER_RE.match(l) and MEMBER_RE.match(l).group(4))
    print(
        f"@since annotations: {annotations} ({tags} declaration tags, "
        f"{member_tags} member tags, {codec_docs} codec docs on versioned structs)"
    )
    return problems


def c3_function_body(text, name):
    """Return the source of the function called `name`, signature and braces included."""
    lines = text.split("\n")
    start = None
    for i, line in enumerate(lines):
        if line.startswith("fn ") and re.search(rf"\b{re.escape(name)}\(", line):
            start = i
            break
    if start is None:
        return None
    depth = 0
    seen = False
    body = []
    for line in lines[start:]:
        body.append(line)
        depth += line.count("{") - line.count("}")
        if "{" in line:
            seen = True
        if seen and depth == 0:
            break
    return "\n".join(body)


# The four base-protocol envelopes live in JSON-RPC 2.0, not in the metaModel, so
# they must never appear in the generated types, and each hand-written builder has
# to keep the member combination the spec allows and no other.
ENVELOPE_NAMES = ("RequestMessage", "ResponseMessage", "NotificationMessage", "ResponseError")


def audit_envelopes(types_text, rpc_text):
    problems = []
    stray = 0
    for name in ENVELOPE_NAMES:
        if re.search(rf"^\s*(?:struct|enum|alias|constset) {name}\b", types_text, re.M):
            problems.append(f"src/lsp_types.c3: defines {name}, which belongs to the base protocol")
            stray += 1
    if '"jsonrpc"' in types_text:
        problems.append(
            'src/lsp_types.c3: mentions "jsonrpc"; the base protocol is not part of the metaModel'
        )
        stray += 1

    # (required member writes, forbidden member writes). The two forbidden lists
    # together are the "exactly one of result and error" rule.
    rules = {
        "response_message": (['set("jsonrpc"', 'set("result"'], ['set("error"']),
        "error_message": (['set("jsonrpc"', 'set("error"'], ['set("result"']),
        "notification_message": (['set("jsonrpc"', 'set("method"'], ['set("id"', "write_to("]),
        "request_message": (['set("jsonrpc"', 'set("method"', "write_to("], []),
    }
    builders = 0
    for name, (needs, forbids) in rules.items():
        body = c3_function_body(rpc_text, name)
        if body is None:
            problems.append(f"src/lsp_rpc.c3: missing builder {name}")
            continue
        builders += 1
        problems += [f"{name}: does not write {n!r}" for n in needs if n not in body]
        problems += [f"{name}: must not write {n!r}" for n in forbids if n in body]

    write_to = c3_function_body(rpc_text, "write_to")
    if write_to is None:
        problems.append("RequestId.write_to: missing")
    else:
        problems += [
            f"RequestId.write_to: tag {tag} is not written"
            for tag in ("INTEGER", "STRING", "UNKNOWN")
            if f"case {tag}:" not in write_to
        ]
        if write_to.count('set("id"') != 3:
            problems.append('RequestId.write_to: each of the three tags must write an "id" member')

    read_id = c3_function_body(rpc_text, "read_id")
    if read_id is None:
        problems.append("read_id: missing")
    else:
        problems += [
            f"read_id: {n} missing from the tag test"
            for n in ("is_int()", "is_string()", "is_null()", "return BAD_ID~;")
            if n not in read_id
        ]

    print(f"envelope builders checked: {builders}; envelope types in generated code: {stray}")
    return problems


def main():
    global DECLS
    meta = json.load(open(MM, encoding="utf-8"))
    src = open(os.path.join(ROOT, "src", "lsp_types.c3"), encoding="utf-8").read().split("\n")
    decls = index_declarations(src)
    DECLS = decls
    structures = {s["name"]: s for s in meta["structures"]}
    problems = []

    def props_of(name):
        s = structures[name]
        merged, order = {}, []
        for ext in list(s.get("extends", [])) + list(s.get("mixins", [])):
            ref = ext.get("name")
            if ext.get("kind") != "reference" or ref not in structures:
                problems.append(f"{name}: unsupported base entry {ext}")
                continue
            for k, v in props_of(ref):
                if k not in merged:
                    order.append(k)
                merged[k] = v
        for p in s.get("properties", []):
            if p["name"] not in merged:
                order.append(p["name"])
            merged[p["name"]] = p
        return [(k, merged[k]) for k in order]

    checked = 0
    keyed = 0
    codec_keys = read_codec_keys()
    for name in structures:
        c3 = G.pascal(name)
        if c3 not in decls:
            problems.append(f"missing declaration for {name} -> {c3}")
            continue
        kind, body, _tag = decls[c3]
        if kind != "struct":
            problems.append(f"{c3}: is {kind}, expected struct")
            continue
        checked += 1
        actual = {}
        prose = {}
        pending = []
        for line in body:
            m = MEMBER_RE.match(line)
            if m:
                if m.group(2) != "_reserved":
                    actual[m.group(2)] = (m.group(1).startswith("Field{"), m.group(3), m.group(4))
                    prose[m.group(2)] = pending
                pending = []
                continue
            s = line.strip()
            if s.startswith("//"):
                pending.append(s)
            elif s:
                pending = []
        expected = {}
        allowed = {}
        for fname, prop in props_of(name):
            f = G.c3_field_name(fname)
            want = since_versions(prop.get("since"))
            expected[f] = (bool(prop.get("optional", False)), prop["name"], want)
            # The metaModel sometimes names a version only in the prose of a property
            # ("Since 3.16.0" with no `since` field), so the prose may legitimately
            # carry a version the tag does not. Only versions the metaModel actually
            # names are allowed; anything else was invented.
            allowed[f] = mentioned_versions(prop.get("documentation")) | ({want} if want else set())
        missing, extra = set(expected) - set(actual), set(actual) - set(expected)
        if missing or extra:
            problems.append(f"{c3}: missing={sorted(missing)} extra={sorted(extra)}")
            continue
        for f, (wrapped, key, want_since) in expected.items():
            got_wrapped, got_key, got_since = actual[f]
            if got_wrapped != wrapped:
                problems.append(
                    f"{c3}.{f}: want {'Field{}' if wrapped else 'plain'}, "
                    f"got {'Field{}' if got_wrapped else 'plain'}"
                )
            # The property's own version is a tag on the member, where reflection
            # reaches it: `$reflect(T.m).get_tag("since")`. It has to be exactly the
            # metaModel version, and exactly nothing when the metaModel has none.
            if got_since != want_since:
                problems.append(
                    f"{c3}.{f}: member tag {got_since} != metaModel since {want_since}"
                )
            # docgen does not surface member attributes, so the same version is also
            # written as prose above the member. The three statements -- metaModel,
            # tag, prose -- have to name one version; the audit is what ties them.
            claims = [c for c in prose.get(f, []) if re.match(r"// Since \d", c)]
            if want_since and not any(c.startswith(f"// Since {want_since}") for c in claims):
                problems.append(f"{c3}.{f}: no '// Since {want_since}' prose line")
            for c in claims:
                ver = re.match(r"// Since (\d+\.\d+(?:\.\d+)?)", c).group(1)
                if ver not in allowed[f]:
                    problems.append(
                        f"{c3}.{f}: prose claims version {ver}, which the metaModel never names"
                    )
            # The @Json annotation is the only description of the wire key, so it
            # has to be present, unique and equal to the metaModel property name.
            if got_key is None:
                problems.append(f"{c3}.{f}: no @Json wire key")
            elif got_key != key:
                problems.append(f"{c3}.{f}: wire key {got_key!r} != metaModel {key!r}")
            else:
                keyed += 1
        keys = [k for _, k, _s in actual.values() if k]
        if len(keys) != len(set(keys)):
            problems.append(f"{c3}: duplicate @Json wire key")
        # A structure that stands for an untagged union has no object of its own,
        # so it must not claim wire keys; every other structure is fully keyed.
        # Cross-check against what the codec actually writes.
        wrote = codec_keys.get(c3, [])
        if set(wrote) != set(keys) or wrote != keys:
            problems.append(f"{c3}: codec keys {wrote} != annotated keys {keys}")

    enums = 0
    for e in meta["enumerations"]:
        name, enums = e["name"], enums + 1
        if e["type"].get("name") == "string":
            start = next(
                (i for i, l in enumerate(src) if l.startswith(f"alias {G.pascal(name)} = String;")), None
            )
            if start is None:
                problems.append(f"missing string enum {name}")
                continue
            region = []
            for line in src[start + 1 :]:
                if line.startswith(("<*", "struct ", "alias ", "enum ", "constset ")):
                    break
                region.append(line)
            got = re.findall(r'^const String [A-Z_0-9]+ = "(.*)";$', "\n".join(region), re.M)
            want = [v["value"] for v in e["values"]]
            if sorted(got) != sorted(want):
                problems.append(f"{name}: constants {sorted(got)} != values {sorted(want)}")
            continue
        entry = decls.get(G.pascal(name))
        if entry is None:
            problems.append(f"missing enumeration {name}")
            continue
        kind, body, _tag = entry
        joined = "\n".join(body)
        if kind != "constset":
            problems.append(f"{name}: expected constset, got {kind}")
            continue
        for v in e["values"]:
            mem = G.const_name(v["name"])
            if not re.search(rf"^\t{re.escape(mem)} = {v['value']}\b", joined, re.M):
                problems.append(f"{name}: member {mem} = {v['value']} missing")

    requests = {r["method"] for r in meta["requests"]}
    notifications = {n["method"] for n in meta["notifications"]}
    table = set(re.findall(r'case "([^"]+)"', "\n".join(src)))
    problems += [f"method table missing {m}" for m in sorted((requests | notifications) - table)]
    problems += [f"method table extra {m}" for m in sorted(table - (requests | notifications))]

    problems += audit_codec_docs(meta, structures, props_of)
    problems += audit_since(meta, structures)
    enum_problems, enum_sites, open_count = audit_enums(
        meta,
        "\n".join(src),
        open(os.path.join(ROOT, "src", "lsp_codec.c3"), encoding="utf-8").read(),
    )
    problems += enum_problems
    problems += audit_envelopes(
        "\n".join(src),
        open(os.path.join(ROOT, "src", "lsp_rpc.c3"), encoding="utf-8").read(),
    )

    print(f"structures checked: {checked}/{len(structures)}")
    print(f"@Json wire keys: {keyed} members, {len(codec_keys)} codecs cross-checked")
    print(f"enumerations checked: {enums}")
    print(f"closed enum decode sites range-checked: {enum_sites}; open integer sets left open: {open_count}")
    print(
        f"methods: {len(requests)} requests + {len(notifications)} notifications "
        f"= {len(requests) + len(notifications)}, table arms {len(table)}"
    )
    print(f"problems: {len(problems)}")
    for p in problems[:40]:
        print("  -", p)
    return 1 if problems else 0


if __name__ == "__main__":
    sys.exit(main())
