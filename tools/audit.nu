#!/usr/bin/env nu
# audit_native.nu — the release audit, written in Nu rather than translated from Python.
#
# Shape: each artefact is read once into typed buckets, then a single joined table
# (`rows`, one row per C3 declaration) is checked under one `par-each`. Messages are
# for a human; there is no promise of byte-identical stdout against tools/audit.py.
#
# What it establishes:
#   * every metaModel structure has a C3 struct with exactly the members, optional
#     wrapping, `@Json` wire key and member `@Since` the metaModel implies
#   * the encoder writes those keys, in that order, and its doc block constrains every
#     numeric member and every integer union arm
#   * constant sets keep the metaModel numbers; string enumerations keep their values
#   * closed integer sets are membership-tested on decode, open ones are not
#   * declarations carry `@Since` exactly when the metaModel versions them, and the doc
#     block says `@since "x.y.z"`; member prose `// Since x.y.z` agrees with the tag
#   * the dispatch table carries exactly the metaModel methods, and the four JSON-RPC
#     envelopes stay out of the generated types and keep their member rules
#   * doc comments use the C3 doc form, not XML tags or backticked annotation prose
#
# Usage: nu tools/audit_native.nu

let ROOT = (($env.CURRENT_FILE | path dirname) | path dirname)

const DECL_RE = '^(?<kind>struct|enum|constset|alias) (?<name>[A-Za-z_0-9]+)(?: <[^>]*>)?(?: : [A-Za-z_0-9]+)?(?: = [^;]+;)?\s*(?:@Since\("(?<tag>[^"]*)"\))?\s*$'
const MEMBER_RE = '^\t(?<ty>\S.*?)\s+(?<name>[A-Za-z_0-9]+)(?:\s+@Json\("(?<key>[^"]*)"\))?(?:\s+@Since\("(?<tag>[^"]*)"\))?;'
const ENC_RE = '^fn Object\* (?<n>[A-Za-z_0-9]+)\.to_object'
const DEC_RE = '^fn (?<ret>\w+)\? decode_(?<n>\w+)\('
const HELPER_RE = '^fn bool (?<h>[a-z0-9_]+_is_declared)\(long v\)'
const CONST_STRING_RE = '^const String (?<n>[A-Z0-9_]+) = "(?<v>.*)";$'
const SINCE_VERSION_RE = '^\d+\.\d+(?:\.\d+)?$'
const VERSION_RE = '\b(?<v>\d+\.\d+(?:\.\d+)?)\b'
const BACKTICK = "\u{60}"

const C3_KEYWORDS = [
    any bfloat bool char double fault float float16 float128 ichar int int128 iptr
    long short sz typeid uint uint128 untypedlist uptr ushort usz void
    alias asm assert attrmacro bitstruct break case catch const constset continue
    default defer do else enum excuse extern false fn for foreach foreach_r if
    import inline interface lengthof macro module nextcase null return static
    struct switch tlocal true try typedef union var while
]

# --------------------------------------------------------------- small helpers

def rec-put [rec: record, key: string, val: any]: nothing -> record {
    if ($key in ($rec | columns)) { $rec | update $key $val } else { $rec | insert $key $val }
}

def pascal [name: string]: nothing -> string {
    if ($name | is-empty) { $name } else {
        ($name | str substring 0..0 | str uppercase) + ($name | str substring 1..)
    }
}

def snake [name: string]: nothing -> string {
    $name
    | str replace -a -r '([A-Z]+)([A-Z][a-z])' '${1}_${2}'
    | str replace -a -r '([a-z0-9])([A-Z])' '${1}_${2}'
    | str replace -a '-' '_'
    | str lowercase
}

def c3-field-name [json_name: string]: nothing -> string {
    mut c3 = (snake $json_name)
    if $c3 in $C3_KEYWORDS { $c3 = $c3 + '_' }
    if ($c3 =~ '^\d') { $c3 = '_' + $c3 }
    $c3
}

def split-since [value: any]: nothing -> record {
    if ($value == null) or ($value | is-empty) { return {version: null} }
    mut v = ($value | into string | str replace -a -r '\s+' ' ' | str trim)
    if not ($v =~ '^\d') {
        let at = ($v | str index-of ' ')
        let head = (if $at < 0 { $v } else { $v | str substring 0..<$at })
        let tail = (if $at < 0 { '' } else { $v | str substring ($at + 1).. })
        if (($head | str lowercase) in [version since v]) and (not ($tail | is-empty)) and ($tail =~ '^\d') {
            $v = $tail
        }
    }
    let parts = ($v | split row -r '\s+')
    let version = ($parts | first | str replace -r '^[.,;]+' '' | str replace -r '[.,;]+$' '')
    if not ($version =~ $SINCE_VERSION_RE) { return {version: null} }
    {version: $version}
}

def since-version [value: any]: nothing -> any {
    (split-since $value).version
}

def mentioned-versions [text: any]: nothing -> list {
    let t = (if $text == null { '' } else { $text | into string })
    if ($t | is-empty) { return [] }
    $t | lines | each {|l| $l | parse -r $VERSION_RE | get --optional v } | flatten | compact | uniq
}

# own properties + inherited ones, in the order the generator emits them
def props-of [name: string, structures: record]: nothing -> record {
    let s = ($structures | get $name)
    mut merged = {}
    mut order = []
    mut probs = []
    let bases = ((($s | get --optional extends) | default []) | append (($s | get --optional mixins) | default []))
    for ext in $bases {
        let ref = ($ext | get --optional name)
        let kind = ($ext | get --optional kind)
        if ($kind != 'reference') or ($ref == null) or (not ($ref in ($structures | columns))) {
            $probs = ($probs | append $"($name): unsupported base entry")
            continue
        }
        let sub = (props-of $ref $structures)
        $probs = ($probs ++ $sub.problems)
        for pair in $sub.props {
            if not ($pair.name in ($merged | columns)) { $order = ($order | append $pair.name) }
            $merged = (rec-put $merged $pair.name $pair.prop)
        }
    }
    for p in (($s | get --optional properties) | default []) {
        let pn = ($p | get name)
        if not ($pn in ($merged | columns)) { $order = ($order | append $pn) }
        $merged = (rec-put $merged $pn $p)
    }
    mut props = []
    for k in $order { $props = ($props | append {name: $k, prop: ($merged | get $k)}) }
    {props: $props, problems: $probs}
}

# ------------------------------------------------------------------- ingestion
# One pass per artefact; everything downstream reads buckets, never the raw file.

def scan-decls [src: list]: nothing -> record {
    mut out = {}
    for it in ($src | enumerate) {
        let line = $it.item
        if not ($line =~ $DECL_RE) { continue }
        let m = (($line | parse -r $DECL_RE) | first)
        $out = (rec-put $out $m.name {kind: $m.kind, start: $it.index, tag: ($m | get --optional tag)})
    }
    $out
}

# One walk over the file yields both buckets: `bodies` (lines between a declaration
# and its closing brace) and `consts` (the `const String` lines that follow a
# `alias X = String;`, which have no braces at all).
def scan-regions [src: list, decls: record]: nothing -> record {
    let order = ($decls | transpose name d | sort-by {|r| $r.d.start })
    let starts = ($order | get d | get start)
    let names = ($order | get name)
    let kinds = ($order | get d | get kind)
    let total = ($starts | length)

    mut bodies = {}
    mut consts = {}
    mut cur = ''
    mut buf = []
    mut in_body = false
    mut oi = 0

    for it in ($src | enumerate) {
        let line = $it.item
        if ($oi < $total) and (($starts | get $oi) == $it.index) {
            if ($cur != '') and $in_body { $bodies = (rec-put $bodies $cur $buf) }
            $cur = ($names | get $oi)
            $buf = []
            # an alias has no braced body: what follows it are its `const String` lines
            $in_body = (($kinds | get $oi) != 'alias')
            $oi = $oi + 1
            continue
        }
        if not $in_body {
            if ($cur != '') and (($line | str trim) =~ $CONST_STRING_RE) {
                let got = (($consts | get --optional $cur) | default [])
                $consts = (rec-put $consts $cur ($got | append ($line | str trim)))
            }
            continue
        }
        if $line == '}' {
            $bodies = (rec-put $bodies $cur $buf)
            $buf = []
            $in_body = false
            continue
        }
        $buf = ($buf | append $line)
    }
    if ($cur != '') and $in_body { $bodies = (rec-put $bodies $cur $buf) }
    {bodies: $bodies, consts: $consts}
}

# Members with the comment block that sits above each one. A `\t// ...;` comment can
# satisfy MEMBER_RE (`// The actual glob pattern;`), so comments never become rows;
# they are attached to the member below them instead, which is where the version
# prose lives.
def scan-members [body: list]: nothing -> list {
    let rows = ($body | enumerate | where {|it|
        ($it.item | str starts-with "\t") and (not (($it.item | str trim) | str starts-with '//')) and ($it.item =~ $MEMBER_RE) })
    $rows | each {|it|
        let m = (($it.item | parse -r $MEMBER_RE) | first)
        mut j = $it.index - 1
        mut prose = []
        while $j >= 0 {
            let t = (($body | get $j) | str trim)
            if not ($t | str starts-with '//') { break }
            $prose = ([$t] ++ $prose)
            $j = $j - 1
        }
        {ty: $m.ty, name: $m.name, key: ($m | get --optional key), tag: ($m | get --optional tag), prose: $prose}
    }
}

# The `<* ... *>` block above index `idx`, the index line excluded. The block is at
# most a dozen lines, so it is collected with `get`: `slice` on the 37k-line codec
# list copies the whole list and cost ~4 ms per call.
def doc-above [lines: list, idx: int]: nothing -> any {
    if $idx <= 0 { return null }
    if ((($lines | get ($idx - 1)) | str trim) != '*>') { return null }
    mut j = $idx - 1
    while $j >= 0 {
        if ((($lines | get $j) | str trim) == '<*') { break }
        $j = $j - 1
    }
    if $j < 0 { return null }
    mut out = []
    mut k = $j
    while $k < $idx {
        $out = ($out | append ($lines | get $k))
        $k = $k + 1
    }
    $out
}

# The doc block above a declaration; for an untagged union the block sits above the
# `enum XKind : char` discriminant, so that line is tried when the struct has none.
def decl-doc [src: list, d: record, name: string]: nothing -> any {
    let start = ($d | get start)
    let direct = (doc-above $src $start)
    if $direct != null { return $direct }
    let lo = ([($start - 60) 0] | math max)
    mut k = $start - 1
    while $k >= $lo {
        if (($src | get $k) =~ ('^enum ' + $name + 'Kind\d* : char')) { return (doc-above $src $k) }
        $k = $k - 1
    }
    null
}

# name -> {enc: {doc, keys}, dec: {doc}}. Two passes: the fn lines give the doc block
# (one lookup per function, not per line), the body lines give the wire keys.
def scan-codecs [codec: list]: nothing -> record {
    mut out = {}
    for it in ($codec | enumerate) {
        let line = $it.item
        if not ($line | str starts-with 'fn ') { continue }
        let doc = (doc-above $codec $it.index)
        let enc = ($line | parse -r $ENC_RE)
        if not ($enc | is-empty) {
            let name = (($enc | first) | get n)
            $out = (rec-put $out $name (rec-put (($out | get --optional $name) | default {}) 'enc' {doc: $doc, keys: []}))
            continue
        }
        let dec = ($line | parse -r $DEC_RE)
        if not ($dec | is-empty) {
            let name = (($dec | first) | get n)
            $out = (rec-put $out $name (rec-put (($out | get --optional $name) | default {}) 'dec' {doc: $doc}))
        }
    }

    mut keys = {}
    mut cur = ''
    for line in $codec {
        if $line == '}' { $cur = ''; continue }
        if ($line | str starts-with 'fn ') {
            let enc = ($line | parse -r $ENC_RE)
            $cur = (if ($enc | is-empty) { '' } else { ($enc | first) | get n })
            continue
        }
        if $cur == '' { continue }
        if not ($line | str contains '_o.set(') { continue }
        for k in ($line | parse -r '_o\.set\("(?<k>[^"]*)"' | get --optional k | compact) {
            let got = (($keys | get --optional $cur) | default [])
            if not ($k in $got) { $keys = (rec-put $keys $cur ($got | append $k)) }
        }
    }
    for name in ($keys | columns) {
        let rec = (($out | get --optional $name) | default {})
        let enc = (($rec | get --optional enc) | default {doc: null, keys: []})
        $out = (rec-put $out $name (rec-put $rec 'enc' (rec-put $enc 'keys' ($keys | get $name))))
    }
    $out
}

# The membership helpers, and how often the codec calls each one.
def scan-helpers [src: list]: nothing -> record {
    mut out = {}
    for it in ($src | enumerate) {
        if not ($it.item =~ $HELPER_RE) { continue }
        let h = ((($it.item | parse -r $HELPER_RE) | first).h)
        mut k = $it.index + 1
        let stop = ([($it.index + 6) ($src | length)] | math min)
        mut vals = []
        while $k < $stop {
            let l = ($src | get $k)
            if ($l | str contains 'return ') {
                $vals = (($l | parse -r 'v == (?<v>-?\d+)' | get --optional v) | compact | each {|x| $x | into int } | sort)
                break
            }
            $k = $k + 1
        }
        $out = (rec-put $out $h $vals)
    }
    $out
}

def count-calls [codec: list, needle: string]: nothing -> record {
    let hits = ($codec | where {|l| $l | str contains $needle }
        | each {|l| ($l | parse -r ('(?<h>[a-z0-9_]+' + $needle + ')') | get --optional h) } | flatten | compact)
    if ($hits | is-empty) { return {} }
    $hits | group-by {|x| $x } | transpose k v | reduce -f {} {|r, acc| $acc | insert $r.k ($r.v | length) }
}

# --------------------------------------------------------------------- checks

# The C3 constant names are SCREAMING_SNAKE, the metaModel names are CamelCase, and
# the two do not always segment the same way (`TriggerForIncompleteCompletions`).
# Comparing them with the underscores removed keeps the check on names without
# re-implementing generate.py's word splitter.
def const-key [s: string]: nothing -> string {
    ($s | str uppercase | split row '_' | str join '')
}

def check-struct-members [row: record, s: record, structures: record]: nothing -> list {
    let c3 = $row.name
    let body = $row.body
    if ($body | is-empty) { return [$"($c3): no declaration body"] }

    let members = (scan-members $body | where {|m| $m.name != '_reserved' })
    let flat = (props-of ($s | get name) $structures)
    mut out = $flat.problems

    if ($members | is-empty) and (not ($flat.props | is-empty)) {
        $out = ($out | append $"($c3): declaration has no members")
    }

    let expected = ($flat.props | each {|p|
        let prop = $p.prop
        let t = ($prop | get type)
        let el = (($t | get --optional element) | default {})
        {
            field: (c3-field-name $p.name)
            json: ($prop | get name)
            wrapped: ((($prop | get --optional optional) | default false) == true)
            want: (since-version ($prop | get --optional since))
            allowed: ((mentioned-versions ($prop | get --optional documentation)) | append (since-version ($prop | get --optional since)) | compact | uniq)
            numeric: ((($t | get --optional kind) == 'base') and (($t | get --optional name) in [integer uinteger]))
            elkind: ($el | get --optional kind)
            elname: ($el | get --optional name)
        }
    })

    let names = ($members | get name)
    let exp_names = ($expected | get field)
    for f in ($exp_names | where {|f| not ($f in $names) } | sort) {
        $out = ($out | append $"($c3).($f): missing member")
    }
    for f in ($names | where {|f| not ($f in $exp_names) } | sort) {
        $out = ($out | append $"($c3).($f): member the metaModel does not have")
    }

    for e in $expected {
        let hit = ($members | where name == $e.field)
        if ($hit | is-empty) { continue }
        let got = ($hit | first)
        let is_wrapped = ($got.ty | str starts-with 'Field{')
        if $is_wrapped != $e.wrapped {
            $out = ($out | append $"($c3).($e.field): optional wrapping is ($is_wrapped), metaModel says ($e.wrapped)")
        }
        if ($got | get --optional tag) != $e.want {
            $out = ($out | append $"($c3).($e.field): member @Since (($got | get --optional tag)) != metaModel ($e.want)")
        }
        if ($got | get --optional key) != $e.json {
            $out = ($out | append $"($c3).($e.field): wire key (($got | get --optional key)) != metaModel ($e.json)")
        }

        # docgen does not surface member attributes, so the version is also prose above
        # the member; the tag, the prose and the metaModel have to name one version.
        let claims = ($got.prose | each {|c| $c | parse -r '^// Since (?<v>\d+\.\d+(?:\.\d+)?)' | get --optional v } | flatten | compact)
        if ($e.want != null) and ($claims | where {|c| $c == $e.want } | is-empty) {
            $out = ($out | append $"($c3).($e.field): no '// Since ($e.want)' prose line")
        }
        for c in ($claims | where {|c| $c not-in $e.allowed }) {
            $out = ($out | append $"($c3).($e.field): prose claims version ($c), which the metaModel never names")
        }
    }

    let keys = ($members | get --optional key | compact)
    if ($keys | length) != ($keys | uniq | length) {
        $out = ($out | append $"($c3): duplicate @Json wire key")
    }

    # the encoder writes exactly the annotated keys, in the same order
    let wrote = (($row.enc | get --optional keys) | default [])
    if $wrote != $keys {
        $out = ($out | append $"($c3): codec writes ($wrote | str join ',') but the members annotate ($keys | str join ',')")
    }

    # a numeric member needs a range @require in the encoder's doc block
    let reqs = ((($row.enc | get --optional doc) | default []) | where {|l| $l | str trim | str starts-with '@require' })
    for e in $expected {
        if $e.numeric {
            if ($reqs | where {|r| $r | str contains $e.field } | is-empty) {
                $out = ($out | append $"($c3).($e.field): numeric member has no @require")
            }
        } else if ($e.elkind == 'base') and ($e.elname in [integer uinteger]) {
            let helper = (if $e.elname == 'uinteger' { 'all_uintegers' } else { 'all_integers' })
            if ($reqs | where {|r| $r | str contains $helper } | is-empty) {
                $out = ($out | append $"($c3).($e.field): ($helper) contract missing")
            }
        }
    }
    $out
}

# A constant set keeps the metaModel numbers.
def check-int-enum [row: record]: nothing -> list {
    mut out = []
    let got = ($row.body | where {|l| $l =~ '^\t[A-Z0-9_]+ = -?\d+,?$' } | each {|l|
        let p = ($l | str trim | str replace -r ',$' '' | split row ' = ')
        {k: (const-key ($p | first)), v: ($p | last) } })
    for v in ($row.meta.values | where {|v| (($v | get --optional value) | describe) in ['int' 'float'] }) {
        let want = (($v | get value) | into string)
        let hit = ($got | where {|r| $r.k == (const-key ($v | get name)) })
        if ($hit | is-empty) {
            $out = ($out | append $"($row.name).($v | get name): missing from the constant set")
        } else if (($hit | first | get v) != $want) {
            $out = ($out | append $"($row.name).($v | get name): ($hit | first | get v) != metaModel ($want)")
        }
    }
    $out
}

# A string enumeration keeps the metaModel values, as a set: the order of the
# `const String` lines is the generator's business, not the protocol's.
def check-string-enum [row: record]: nothing -> list {
    let got = ($row.consts | each {|l| (($l | parse -r $CONST_STRING_RE) | first).v } | uniq | sort)
    let want = ($row.meta.values | each {|v| $v | get value } | uniq | sort)
    if $got == $want { return [] }
    let missing = ($want | where {|v| $v not-in $got })
    let extra = ($got | where {|v| $v not-in $want })
    mut out = []
    if not ($missing | is-empty) { $out = ($out | append $"($row.name): constants missing ($missing | str join ', ')") }
    if not ($extra | is-empty) { $out = ($out | append $"($row.name): constants the metaModel does not declare ($extra | str join ', '))") }
    if ($out | is-empty) { $out = ($out | append $"($row.name): constants ($got | length) differ from values ($want | length)") }
    $out
}

# Closed integer sets are membership-tested on decode; open ones must stay open, or a
# client sending a future value would be refused by a server that should accept it.
def check-membership [row: record, helpers: record, calls: record]: nothing -> list {
    let h = ((snake ($row.meta | get json)) + '_is_declared')
    let n = (($calls | get --optional $h) | default 0)
    let has = ($h in ($helpers | columns))
    mut out = []
    if $row.meta.open {
        if $has or ($n > 0) {
            $out = ($out | append $"($row.name): open set is range-checked (unknown values must be accepted)")
        }
        return $out
    }
    if ($n > 0) and (not $has) {
        $out = ($out | append $"($row.name): closed set is decoded but has no membership test")
    }
    if $has {
        let got = ($helpers | get $h)
        let want = ($row.meta.values | each {|v| $v | get value } | sort)
        if $got != $want {
            $out = ($out | append $"($row.name): membership test ($got | str join ',') != declared ($want | str join ',')")
        }
    }
    $out
}

def check-codec-docs [row: record]: nothing -> list {
    mut out = []
    for dir in ['enc' 'dec'] {
        let part = ($row | get --optional $dir)
        if $part == null { continue }
        let doc = (($part | get --optional doc) | default [])
        if ($doc | is-empty) {
            $out = ($out | append $"($row.name): ($dir) function has no doc block")
            continue
        }
        if ($doc | where {|l| $l | str trim | str starts-with '@return "' } | is-empty) {
            $out = ($out | append $"($row.name): ($dir) doc block has no @return")
        }
    }
    $out
}

# Everything that can be said about one declaration, given the buckets around it.
def check-row [row: record, structures: record, helpers: record, calls: record, src: list]: nothing -> list {
    let name = $row.name
    let kind = ($row.d | get kind)
    let tag = ($row.d | get --optional tag)
    let want = (if $row.meta == null { null } else { $row.meta.since })
    mut out = []

    if $tag != null {
        if $kind == 'alias' {
            $out = ($out | append $"($name): an alias cannot carry a tag")
        } else if $want == null {
            # a literal '(' inside $"..." opens an interpolation, so this message is
            # concatenated instead of interpolated
            $out = ($out | append ($name + ' carries @Since(' + '"' + $tag + '"' + ') but the metaModel does not version it'))
        } else if $tag != $want {
            $out = ($out | append $"($name): tag ($tag) != metaModel ($want)")
        }
    } else if ($want != null) and ($kind != 'alias') {
        $out = ($out | append $"($name) has since ($want) but no @Since tag")
    }

    if $want != null {
        let doc = (decl-doc $src $row.d $name)
        if $doc == null {
            $out = ($out | append $"($name) has since ($want) but no doc block")
        } else if (($doc | where {|l| ($l | str trim) == ('@since "' + $want + '"') } | length) == 0) {
            $out = ($out | append ($name + ': doc block is missing ' + $BACKTICK + '@since "' + $want + '"' + $BACKTICK))
        }
    }

    # an integer union arm has to be guarded
    let is_union = ((($row.body | where {|l| $l | str contains 'Kind kind;' } | length) > 0) and (($row.body | where {|l| $l =~ '^\t(u?long|uint|long)\s' } | length) > 0))
    if $is_union and ((($row.enc | get --optional doc) | default [] | where {|l| $l | str contains 'self.kind !=' } | is-empty)) {
        $out = ($out | append $"($name): integer union arm has no `self.kind !=` guard")
    }

    $out = ($out ++ (check-codec-docs $row))

    if $row.meta != null {
        match $row.meta.kind {
            'structure' => { $out = ($out ++ (check-struct-members $row ($structures | get $row.meta.json) $structures)) }
            'int-enum' => { $out = ($out ++ (check-int-enum $row) ++ (check-membership $row $helpers $calls)) }
            'string-enum' => { $out = ($out ++ (check-string-enum $row)) }
            _ => {}
        }
    }
    $out
}

# The dispatch table in types.c3 has to carry exactly the metaModel methods — no more
# (a typo'd arm would never fire), no less (a request with no arm is a stub).
def check-methods [src: list, meta: record]: nothing -> list {
    let arms = ($src | where {|l| $l =~ '^\t*case "' } | each {|l|
        $l | parse -r 'case "(?<m>[^"]+)"' | get m.0 } | uniq)
    let want = ((($meta.requests | each {|r| $r | get method }) ++ ($meta.notifications | each {|n| $n | get method })) | uniq)
    let missing = ($want | where {|m| $m not-in $arms })
    let extra = ($arms | where {|m| $m not-in $want })
    (($missing | each {|m| $"method table missing ($m)" }) ++ ($extra | each {|m| $"method table extra ($m)" }))
}

# The body of a C3 function, brace counted.
def fn-body [lines: list, name: string]: nothing -> any {
    let hits = ($lines | enumerate | where {|it|
        ($it.item | str starts-with 'fn ') and ($it.item | str contains ($name + '(')) } | get index)
    if ($hits | is-empty) { return null }
    let start = ($hits | first)
    mut depth = 0
    mut seen = false
    mut body = []
    mut i = $start
    let n = ($lines | length)
    while $i < $n {
        let l = ($lines | get $i)
        $body = ($body | append $l)
        $depth = $depth + ($l | str contains '{' | into int) - ($l | str contains '}' | into int)
        if ($l | str contains '{') { $seen = true }
        if $seen and ($depth == 0) { break }
        $i = $i + 1
    }
    ($body | str join "\n")
}

# The four base-protocol envelopes are JSON-RPC 2.0, not metaModel, so they must not
# appear in the generated types, and each hand-written builder may write only the
# member combination the spec allows.
def check-envelopes [src: list, rpc: list]: nothing -> list {
    mut out = []
    for name in ['RequestMessage' 'ResponseMessage' 'NotificationMessage' 'ResponseError'] {
        if ($src | where {|l| $l =~ ('^\s*(struct|enum|alias|constset) ' + $name + '\b') } | is-empty) { continue }
        $out = ($out | append $"src/lsp_types.c3: defines ($name), which belongs to the base protocol")
    }
    if not ($src | where {|l| $l | str contains '"jsonrpc"' } | is-empty) {
        $out = ($out | append 'src/lsp_types.c3: mentions "jsonrpc"; the base protocol is not part of the metaModel')
    }

    let rules = [
        {n: 'response_message', needs: ['set("jsonrpc"' 'set("result"'], forbids: ['set("error"']}
        {n: 'error_message', needs: ['set("jsonrpc"' 'set("error"'], forbids: ['set("result"']}
        {n: 'notification_message', needs: ['set("jsonrpc"' 'set("method"'], forbids: ['set("id"' 'write_to(']}
        {n: 'request_message', needs: ['set("jsonrpc"' 'set("method"' 'write_to('], forbids: []}
    ]
    for r in $rules {
        let body = (fn-body $rpc $r.n)
        if $body == null {
            $out = ($out | append $"src/lsp_rpc.c3: missing builder ($r.n)")
            continue
        }
        for s in $r.needs {
            if not ($body | str contains $s) { $out = ($out | append ($r.n + ': does not write ' + $s)) }
        }
        for s in $r.forbids {
            if ($body | str contains $s) { $out = ($out | append ($r.n + ': must not write ' + $s)) }
        }
    }

    let wt = (fn-body $rpc 'write_to')
    if $wt == null {
        $out = ($out | append 'RequestId.write_to: missing')
    } else {
        for tag in ['INTEGER' 'STRING' 'UNKNOWN'] {
            if not ($wt | str contains ('case ' + $tag + ':')) {
                $out = ($out | append $"RequestId.write_to: tag ($tag) is not written")
            }
        }
        if (($wt | parse -r 'set\("id"' | length) != 3) {
            $out = ($out | append 'RequestId.write_to: each of the three tags must write an "id" member')
        }
    }

    let rid = (fn-body $rpc 'read_id')
    if $rid == null {
        $out = ($out | append 'read_id: missing')
    } else {
        for s in ['is_int()' 'is_string()' 'is_null()' 'return BAD_ID~;'] {
            if not ($rid | str contains $s) { $out = ($out | append $"read_id: ($s) missing from the tag test") }
        }
    }
    $out
}

# doc-comment format: C3 has one doc form (`<* ... *>`), one annotation form
# (`@tag name : "description"`), and quotes descriptions rather than turning them into
# inline code with backticks.
def check-doc-format [path: string, lines: list]: nothing -> list {
    mut out = []
    # one regex sweep, then the precise rules on the handful of hits: a per-line
    # closure over 37.7k codec lines costs seconds, a regex sweep does not
    let re = ('<(/?summary|param name=|return>)|//!|^\s*@.*: ' + $BACKTICK)
    for it in ($lines | enumerate | where {|x| $x.item =~ $re }) {
        let s = ($it.item | str trim)
        let at = ($it.index + 1)
        if ($s | str starts-with '//!') {
            $out = ($out | append $"($path):($at): '//!' is a plain comment, not a doc comment")
        }
        if ($s | str contains '<summary>') or ($s | str contains '</summary>') or ($s | str contains '<param name=') or ($s | str starts-with '<return>') {
            $out = ($out | append $"($path):($at): XML-style tag inside a C3 doc comment")
        }
        if ($s | str starts-with '@') and ($s | str contains (': ' + $BACKTICK)) {
            $out = ($out | append $"($path):($at): annotation description uses backticks, expected quotes")
        }
    }
    $out
}

# ----------------------------------------------------------------------- main

def main [] {
    let meta = ((open --raw ($ROOT | path join 'tools' 'metaModel.json')) | from json)
    let src = ((open --raw ($ROOT | path join 'src' 'lsp_types.c3')) | lines)
    let codec = ((open --raw ($ROOT | path join 'src' 'lsp_codec.c3')) | lines)
    let rpc = ((open --raw ($ROOT | path join 'src' 'lsp_rpc.c3')) | lines)

    let structures = ($meta.structures | reduce -f {} {|s, acc| $acc | insert ($s | get name) $s })

    # every type the metaModel knows, keyed by its C3 name; helpers generated from
    # anonymous unions and `null` arms are absent here on purpose
    let meta_index = (
        (($meta.structures | each {|s| {k: (pascal ($s | get name)), v: {
            kind: 'structure', json: ($s | get name), since: (since-version ($s | get --optional since))} } })
        ++ ($meta.enumerations | each {|e|
            let t = (($e | get --optional type) | default {})
            {k: (pascal ($e | get name)), v: {
                kind: (if (($t | get --optional name) == 'string') { 'string-enum' } else { 'int-enum' })
                json: ($e | get name)
                since: (since-version ($e | get --optional since))
                values: (($e | get --optional values) | default [])
                open: ((($e | get --optional supportsCustomValues) | default false) == true)
            } } })
        ++ ($meta.typeAliases | each {|a| {k: (pascal ($a | get name)), v: {
            kind: 'alias', json: ($a | get name), since: (since-version ($a | get --optional since))} } }))
        | reduce -f {} {|r, acc| $acc | insert $r.k $r.v })

    let decls = (scan-decls $src)
    let regions = (scan-regions $src $decls)
    let codecs = (scan-codecs $codec)
    let helpers = (scan-helpers $src)
    let calls = (count-calls $codec '_is_declared')

    # one row per declaration: the single table the checks run over
    let rows = ($decls | transpose name d | each {|r|
        let codec_entry = (($codecs | get --optional $r.name) | default {})
        {
            name: $r.name
            d: $r.d
            body: (($regions.bodies | get --optional $r.name) | default [])
            consts: (($regions.consts | get --optional $r.name) | default [])
            enc: ($codec_entry | get --optional enc)
            dec: ($codec_entry | get --optional dec)
            meta: ($meta_index | get --optional $r.name)
        }
    })

    # A metaModel structure has to be a C3 struct and a metaModel enumeration has to be
    # a constset (integer) or an alias (string). Type aliases are left out: the
    # generator legitimately emits an or-type struct for the composite ones, and c3c
    # already refuses a codec that mentions a type nobody declared.
    let want_decl = (
        (($meta.structures | each {|s| {k: (pascal ($s | get name)), kind: 'struct'} })
        ++ ($meta.enumerations | each {|e|
            let t = (($e | get --optional type) | default {})
            {k: (pascal ($e | get name)), kind: (if (($t | get --optional name) == 'string') { 'alias' } else { 'constset' })} }))
    )
    let missing = ($want_decl | where {|w|
            let d = ($decls | get --optional $w.k)
            ($d == null) or (($d | get kind) != $w.kind) }
        | each {|w|
            let d = ($decls | get --optional $w.k)
            let found = (if $d == null { 'nothing' } else { $d | get kind })
            $"($w.k): metaModel wants a ($w.kind), found ($found)" })

    let row_findings = ($rows | par-each {|r| check-row $r $structures $helpers $calls $src })
    let cross = ((check-methods $src $meta)
        ++ (check-envelopes $src $rpc)
        ++ (check-doc-format 'src/lsp_types.c3' $src)
        ++ (check-doc-format 'src/lsp_codec.c3' $codec)
        ++ (check-doc-format 'src/lsp_rpc.c3' $rpc))

    let findings = (($row_findings | flatten) ++ $missing ++ $cross | uniq)

    let by_kind = ($rows | group-by {|r| $r.d | get kind })
    let shape = ($by_kind | columns | each {|k| $"($k) ($by_kind | get $k | length)" } | str join ', ')
    print $"declarations: ($rows | length) — ($shape); codec entries: ($codecs | columns | length); metaModel types: ($meta_index | columns | length)"
    print $"findings: ($findings | length)"
    for f in ($findings | first 40) { print $"  - ($f)" }
    if ($findings | length) > 40 { print $"  ... ($findings | length) - 40 more" }
    if ($findings | is-empty) { exit 0 } else { exit 1 }
}

