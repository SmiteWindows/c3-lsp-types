#!/usr/bin/env nu
# audit.nu — NuShell port of tools/audit.py.
#
# Same checks, same messages, same exit code. Byte-identical stdout is the bar:
# the two scripts are interchangeable in the release gate, so any divergence is a
# bug in this file. `tools/audit.py` stays the reference implementation.
#
# Usage: nu tools/audit.nu [metaModel.json]
#
# Two branches cannot be proven identical, and both are unreachable while the
# metaModel is valid (a base entry that is not a `reference` has to appear first):
#   * `unsupported base entry {ext}` prints a Python dict repr; Nu's record key
#     order after `from json` is not guaranteed to match Python's;
#   * a `props_of` problem raised from inside the codec-docs pass lands at the end
#     of that pass instead of in the middle of `main`'s list — i.e. a different
#     position in the report.

# The audit root: the project root, one level above tools/.
let ROOT = (($env.CURRENT_FILE | path dirname) | path dirname)
const FILES = ['src/lsp_types.c3' 'src/lsp_codec.c3' 'src/lsp_rpc.c3']
const ENVELOPE_NAMES = [RequestMessage ResponseMessage NotificationMessage ResponseError]

const DECL_RE = '^(?<kind>struct|enum|constset) (?<name>[A-Za-z_0-9]+)(?: <[^>]*>)?(?: @Since\("(?<tag>[^"]*)"\))?\s*$'
const DECL4_RE = '^(?<kind>struct|enum|constset|alias) (?<name>[A-Za-z_0-9]+)(?: <[^>]*>)?(?: @Since\("(?<tag>[^"]*)"\))?\s*$'
const MEMBER_RE = '^\t(?<ty>\S.*?)\s+(?<name>[A-Za-z_0-9]+)(?:\s+@Json\("(?<key>[^"]*)"\))?(?:\s+@Since\("(?<tag>[^"]*)"\))?;'
const MEMBER_TAGGED_RE = '^\t\S.*?\s+[A-Za-z_0-9]+(?:\s+@Json\("[^"]*"\))?\s+@Since\("[^"]*"\);'
const ENC_RE = '^fn Object\* (?<n>[A-Za-z_0-9]+)\.to_object'
const SINCE_VERSION_RE = '^\d+\.\d+(?:\.\d+)?$'
const VERSION_RE = '\b(?<v>\d+\.\d+(?:\.\d+)?)\b'

# ---------------------------------------------------------------- formatting
# Python's repr()/str() for the values these messages carry.

def py-str [s: string]: nothing -> string {
    if ($s | str contains "'") and not ($s | str contains '"') {
        '"' + $s + '"'
    } else {
        "'" + $s + "'"
    }
}

def py-list [items: list]: nothing -> string {
    let parts = ($items | each {|it|
        if (($it | describe) == 'string') { py-str $it } else { $it | into string }
    })
    '[' + ($parts | str join ', ') + ']'
}

def py-val [v: any]: nothing -> string {
    if $v == null {
        'None'
    } else if (($v | describe) == 'bool') {
        if $v { 'True' } else { 'False' }
    } else {
        $v | into string
    }
}

# Set a key whether or not it is already there (`insert` refuses existing keys).
def rec-put [rec: record, key: string, val: any]: nothing -> record {
    if ($key in ($rec | columns)) {
        $rec | update $key $val
    } else {
        $rec | insert $key $val
    }
}
# -------------------------------------------------------------------- naming
# Ported from tools/generate.py: the audit must not disagree with the generator
# about what a member is called.

const C3_KEYWORDS = [
    any bfloat bool char double fault float float16 float128 ichar int int128 iptr
    long short sz typeid uint uint128 untypedlist uptr ushort usz void
    alias asm assert attrmacro bitstruct break case catch const constset continue
    default defer do else enum excuse extern false fn for foreach foreach_r if
    import inline interface lengthof macro module nextcase null return static
    struct switch tlocal true try typedef union var while
]

def snake [name: string]: nothing -> string {
    $name
    | str replace -a -r '([A-Z]+)([A-Z][a-z])' '${1}_${2}'
    | str replace -a -r '([a-z0-9])([A-Z])' '${1}_${2}'
    | str replace -a '-' '_'
    | str lowercase
}

def pascal [name: string]: nothing -> string {
    if ($name | is-empty) {
        $name
    } else {
        ($name | str substring 0..0 | str uppercase) + ($name | str substring 1..)
    }
}

def const-name [text: string]: nothing -> string {
    $text
    | str replace -a -r '[^A-Za-z0-9]+' '_'
    | str replace -a -r '([a-z0-9])([A-Z])' '${1}_${2}'
    | str uppercase
}

def c3-field-name [json_name: string]: nothing -> string {
    mut c3 = (snake $json_name)
    if $c3 in $C3_KEYWORDS { $c3 = $c3 + '_' }
    if ($c3 =~ '^\d') { $c3 = '_' + $c3 }
    $c3
}

# metaModel `since` -> {version, note}; version is null when it is not a version.
def split-since [value: any]: nothing -> record {
    if ($value == null) or ($value | is-empty) {
        return {version: null, note: ''}
    }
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
    let note = (if ($parts | length) > 1 { $parts | skip 1 | str join ' ' | str trim } else { '' })
    let note = ($note | str replace -r '^[-— ]+' '' | str trim)
    if not ($version =~ $SINCE_VERSION_RE) {
        return {version: null, note: ([$version $note] | where {|x| not ($x | is-empty) } | str join ' ')}
    }
    {version: $version, note: $note}
}

def since-version [value: any]: nothing -> any {
    # `(f x).field` is not a cell path on the result in this build, so bind first
    let r = (split-since $value)
    $r.version
}

def mentioned-versions [text: any]: nothing -> list {
    let t = (if $text == null { '' } else { $text | into string })
    if ($t | is-empty) { return [] }
    $t | lines | each {|l| $l | parse -r $VERSION_RE | get --optional v } | flatten | where {|x| $x != null } | uniq
}

def get-all [lines: list, re: string, group: string]: nothing -> list {
    $lines | each {|l| $l | parse -r $re | get --optional $group } | flatten | where {|x| $x != null }
}

def cut [s: string, n: int]: nothing -> string {
    let len = ($s | str length)
    if $len <= $n { $s } else { $s | str substring 0..<$n }
}

# Count non-overlapping regex matches in a whole text.
def count-re [text: string, re: string]: nothing -> int {
    if ($text | is-empty) { return 0 }
    (($text | split row -r $re) | length) - 1
}

# ---------------------------------------------------------------- structure

# name -> {kind, start, end, tag}; the body is lines[start..=end].
def index-declarations [src: list]: nothing -> record {
    let close = ($src | enumerate | where {|it| $it.item == '}' } | get index)
    mut out = {}
    for cand in ($src | enumerate | where {|it| $it.item =~ '^(struct|enum|constset) ' }) {
        let rows = ($cand.item | parse -r $DECL_RE)
        if ($rows | is-empty) { continue }
        let m = ($rows | first)
        let end = ($close | where {|c| $c > $cand.index } | first)
        if $end == null { continue }
        $out = ($out | insert $m.name {
            kind: $m.kind
            start: $cand.index
            end: $end
            tag: ($m | get --optional tag)
        })
    }
    $out
}

# struct name -> wire keys its `to_object` writes, in order.
# One pass over the interesting lines only: slicing 500 codec bodies out of a
# 37k-line list costs seconds, because every `skip`/`slice` walks the whole list.
def read-codec-keys [codec: list]: nothing -> record {
    let picked = ($codec | where {|l|
        ($l | str starts-with 'fn ') or ($l | str contains '_o.set(') or ($l == '}')
    })
    mut cur = ''
    mut names = []
    mut pairs = []
    for line in $picked {
        if $line == '}' {
            # end of a body at column 0 closes the current encoder
            $cur = ''
            continue
        }
        if ($line | str starts-with 'fn ') {
            let enc = ($line | parse -r $ENC_RE)
            $cur = (if ($enc | is-empty) { '' } else { ($enc | first) | get n })
            # an encoder that writes no key still gets an empty entry
            if ($cur != '') and (not ($cur in $names)) { $names = ($names | append $cur) }
            continue
        }
        if $cur == '' { continue }
        for k in ($line | parse -r '_o\.set\("(?<k>[^"]*)"' | get --optional k | where {|x| $x != null }) {
            $pairs = ($pairs | append {n: $cur, k: $k})
        }
    }
    let grouped = ($pairs | group-by n)
    $names | reduce -f {} {|n, acc|
        let got = ($grouped | get --optional $n | default [] | get --optional k | default [] | uniq)
        $acc | insert $n $got
    }
}

# What a codec line declares: {dir, name}, or null when it is not a codec fn.
def codec-sig [line: string]: nothing -> any {
    if $line == null { return null }
    let enc = ($line | parse -r $ENC_RE)
    if not ($enc | is-empty) { return {dir: 'enc', name: (($enc | first) | get n)} }
    let dec = ($line | parse -r '^fn (?<ret>\w+)\? decode_(?<n>\w+)\(')
    if not ($dec | is-empty) { return {dir: 'dec', name: (($dec | first) | get n)} }
    null
}

# The `<* ... *>` block immediately above index `idx`, `idx`'s line included.
def doc-above [lines: list, idx: int]: nothing -> any {
    if $idx <= 0 { return null }
    if ((($lines | get ($idx - 1)) | str trim) != '*>') { return null }
    mut j = $idx - 1
    while $j >= 0 {
        if ((($lines | get $j) | str trim) == '<*') { break }
        $j = $j - 1
    }
    if $j < 0 { return null }
    $lines | skip $j | take ($idx - $j + 1)
}

# The `<* ... *>` block above index `idx`, `idx`'s line excluded.
def doc-of [lines: list, idx: int]: nothing -> any {
    if $idx <= 0 { return null }
    if ((($lines | get ($idx - 1)) | str trim) != '*>') { return null }
    mut j = $idx - 1
    while $j >= 0 {
        if ((($lines | get $j) | str trim) == '<*') { break }
        $j = $j - 1
    }
    if $j < 0 { return null }
    $lines | skip $j | take ($idx - $j)
}

# Flattened properties of one structure: bases first, the own definition wins.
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
            $probs = ($probs | append $"($name): unsupported base entry (py-val $ext)")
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
    for k in $order {
        $props = ($props | append {name: $k, prop: ($merged | get $k)})
    }
    {props: $props, problems: $probs}
}

# Source of the function `name`, signature and braces included.
def c3-function-body [text: string, name: string]: nothing -> any {
    let lines = ($text | lines)
    let hit = ($lines | enumerate | where {|it|
        ($it.item | str starts-with 'fn ') and ($it.item =~ ('\b' + $name + '\('))
    } | get index | first)
    if $hit == null { return null }
    mut depth = 0
    mut seen = false
    mut body = []
    for line in ($lines | skip $hit) {
        $body = ($body | append $line)
        $depth = $depth + (count-re $line '\{') - (count-re $line '\}')
        if ($line | str contains '{') { $seen = true }
        if $seen and $depth == 0 { break }
    }
    $body | str join (char newline)
}

# ---------------------------------------------------------------- the passes

def audit-codec-docs [structures: record, src: list, codec: list, decls: record, cache: record, pascal_map: record, body_flags: record]: nothing -> list {
    mut problems = []
    let fn_idx = ($codec | enumerate | where {|it| $it.item | str starts-with 'fn ' } | get index)

    mut doc_count = 0
    for i in $fn_idx {
        let line = ($codec | get $i)
        if not ((($line | str contains '.to_object(&self')) or ($line | str contains '? decode_')) { continue }
        let doc = (doc-of $codec $i)
        if $doc == null {
            $problems = ($problems | append $"undocumented codec function: ($line | str trim)")
            continue
        }
        $doc_count = $doc_count + 1
        if ($doc | where {|l| ($l | str trim | str starts-with '@return "') } | is-empty) {
            $problems = ($problems | append $"($line | str trim): doc block has no @return")
        }
        if not ($line | str contains '.to_object(&self') { continue }
        let sig = (codec-sig $line)
        if $sig == null { continue }
        let c3name = $sig.name
        let json_name = ($pascal_map | get --optional $c3name)
        if $json_name == null { continue }
        let reqs = ($doc | where {|l| ($l | str trim | str starts-with '@require') })
        # the flattened property list is a pure function of the metaModel: main builds
        # it once per structure instead of once per codec function
        let cached = (if ($json_name in ($cache | columns)) { $cache | get $json_name } else { [] })
        let flat = (if (not ($cached | is-empty)) { {props: $cached, problems: []} } else { props-of $json_name $structures })
        $problems = ($problems ++ $flat.problems)
        for pair in $flat.props {
            let field = (c3-field-name $pair.name)
            let t = ($pair.prop | get type)
            let tkind = ($t | get --optional kind)
            let tname = ($t | get --optional name)
            if ($tkind == 'base') and ($tname in [integer uinteger]) {
                if ($reqs | where {|r| $r | str contains $field } | is-empty) {
                    $problems = ($problems | append $"($c3name).($field): numeric member has no @require")
                }
            } else if $tkind == 'array' {
                let el = ($t | get --optional element | default {})
                let elkind = ($el | get --optional kind)
                let elname = ($el | get --optional name)
                if ($elkind == 'base') and ($elname in [integer uinteger]) {
                    let helper = (if $elname == 'uinteger' { 'all_uintegers' } else { 'all_integers' })
                    if ($reqs | where {|r| $r | str contains $helper } | is-empty) {
                        $problems = ($problems | append $"($c3name).($field): ($helper) contract missing")
                    }
                }
            }
        }
    }

    # a union carrying an integer arm must guard it with `self.kind != ...`
    mut or_codec = 0
    mut union_ok = []
    for i in $fn_idx {
        let enc = (($codec | get $i) | parse -r $ENC_RE)
        if ($enc | is-empty) { continue }
        let name = (($enc | first) | get n)
        if not ($name in ($decls | columns)) { continue }
        let decl = ($decls | get $name)
        if $decl.kind != 'struct' { continue }
        let flags = ($body_flags | get --optional $name)
        let is_union = (if $flags == null {
            let body = ($src | slice $decl.start..$decl.end)
            (not ($body | where {|l| $l | str contains 'Kind kind;' } | is-empty)) and (not ($body | where {|l| $l =~ '^\t(u?long|uint|long)\s' } | is-empty))
        } else {
            ($flags.kind_hdr) and ($flags.int_arm)
        })
        if not $is_union { continue }
        $or_codec = $or_codec + 1
        let doc = ((doc-of $codec $i) | default [])
        if ($doc | where {|l| $l | str contains 'self.kind !=' } | is-empty) {
            $problems = ($problems | append $"($name): integer union arm has no @require")
        } else {
            $union_ok = ($union_ok | append $name)
        }
    }

    # a decoder may only raise the faults its own doc block names
    for i in $fn_idx {
        let line = ($codec | get $i)
        if not ($line | str contains '? decode_') { continue }
        mut j = $i + 1
        while ($j < ($codec | length)) and (($codec | get $j) != '}') { $j = $j + 1 }
        mut body_lines = []
        mut k = $i + 1
        while $k < $j {
            $body_lines = ($body_lines | append ($codec | get $k))
            $k = $k + 1
        }
        let raised = (get-all $body_lines 'return (?<f>[A-Z_][A-Z_0-9]*)~;' f | uniq)
        mut documented = []
        for l in ((doc-of $codec $i) | default []) {
            let s = ($l | str trim)
            if ($s | str starts-with '@return?') {
                let head = (($s | str substring 8..) | split row ':' | first)
                $documented = ($documented ++ (get-all [$head] '(?<f>[A-Z_][A-Z_0-9]*)' f))
            }
        }
        let docd = $documented
        let undocumented = ($raised | where {|f| not ($f in $docd) } | sort)
        if not ($undocumented | is-empty) {
            $problems = ($problems | append $"($line | str trim): raises (py-list $undocumented), doc omits it")
        }
    }

    # doc-comment format: one doc form, one annotation form, quoted descriptions
    for fname in $FILES {
        let lines = ((open --raw ($ROOT | path join $fname)) | lines)
        for it in ($lines | enumerate) {
            let s = ($it.item | str trim)
            let n = ($it.index + 1)
            if ($s | str starts-with '//!') {
                $problems = ($problems | append $"($fname):($n): '//!' is a plain comment, not a doc comment")
            }
            if ($s | str contains '<summary>') or ($s | str contains '</summary>') or ($s | str contains '<param name=') or ($s | str starts-with '<return>') {
                $problems = ($problems | append $"($fname):($n): XML-style tag inside a C3 doc comment")
            }
            if ($s | str starts-with '@') and ($s | str contains (': ' + "\u{60}")) {
                $problems = ($problems | append $"($fname):($n): annotation description uses backticks, expected \"...\"")
            }
        }
    }

    print $"codec functions documented: ($doc_count)"
    # a literal '(' inside $"..." would open an interpolation, so the parens are
    # concatenated rather than typed into the format string
    let lp = "\u{28}"
    let rp = "\u{29}"
    let joined = ($union_ok | sort | str join ', ')
    print ("unions with integer arms guarded: " + ($or_codec | into string) + " " + $lp + $joined + $rp)
    $problems
}

def audit-since [meta: record, structures: record, pascal_map: record]: nothing -> list {
    mut problems = []
    mut annotations = 0
    mut tags = 0
    mut by_c3 = {}
    for s in $meta.structures { $by_c3 = ($by_c3 | insert (pascal ($s | get name)) $s) }
    for e in $meta.enumerations { $by_c3 = ($by_c3 | insert (pascal ($e | get name)) $e) }
    for a in $meta.typeAliases { $by_c3 = ($by_c3 | insert (pascal ($a | get name)) $a) }

    for fname in $FILES {
        let lines = ((open --raw ($ROOT | path join $fname)) | lines)
        for it in ($lines | enumerate) {
            let s = ($it.item | str trim)
            let n = ($it.index + 1)
            # an odd number of backticks in a literal breaks the tokenizer, so the
            # delimiter is built from its code point
            let bt = "\u{60}"
            let quoted = ($bt + '@since[^' + $bt + ']*' + $bt)
            if ($s | str contains '@since') and (not ($s | str starts-with '@since')) and (not ($s =~ $quoted)) {
                $problems = ($problems | append $"($fname):($n): '@since' inside prose: (py-str (cut $s 60))")
            }
            if ($s | str starts-with '@since') {
                $annotations = $annotations + 1
                if not ($s =~ '^@since "[0-9]+\.[0-9]+(?:\.[0-9]+)?"$') {
                    $problems = ($problems | append $"($fname):($n): (py-str $s) is not '@since \"<version>\"'")
                }
            }
            if ($s | str starts-with '@Since(') {
                $problems = ($problems | append $"($fname):($n): @Since tag inside a doc block: (py-str (cut $s 50))")
            }
            if ($s | str starts-with 'alias ') and ($s | str contains '@Since(') {
                $problems = ($problems | append $"($fname):($n): alias carries a tag: (py-str (cut $s 50))")
            }
        }

        for it in ($lines | enumerate) {
            if not ($it.item =~ '^(struct|enum|constset|alias) ') { continue }
            let rows = ($it.item | parse -r $DECL4_RE)
            if ($rows | is-empty) { continue }
            let m = ($rows | first)
            let kind = $m.kind
            let c3name = $m.name
            let n = ($it.index + 1)
            let tag = ($m | get --optional tag)
            let entry = (($by_c3 | get --optional $c3name) | default {})
            let want = (since-version ($entry | get --optional since))
            if $tag != null {
                $tags = $tags + 1
                if $kind == 'alias' {
                    $problems = ($problems | append $"($fname):($n): ($c3name): an alias cannot carry a tag")
                } else if $want == null {
                    # a literal '(' would start an interpolation inside $"..." — build
                    # the parens from variables so the tag text survives verbatim
                    let lp = "\u{28}"
                    let rp = "\u{29}"
                    $problems = ($problems | append $"($fname):($n): ($c3name) carries @Since($lp)\"($tag)\"($rp) but the metaModel does not version it")
                } else if $tag != $want {
                    $problems = ($problems | append $"($fname):($n): ($c3name): tag ($tag) != metaModel ($want)")
                }
            } else if ($want != null) and ($kind != 'alias') {
                $problems = ($problems | append $"($fname):($n): ($c3name) has since ($want) but no @Since tag")
            }
            if $want == null { continue }
            mut doc = (doc-above $lines $it.index)
            if $doc == null and $kind == 'struct' {
                # an untagged union is emitted as `enum XKind[2]` + `struct X`, so the
                # documentation block sits above the discriminant enum
                let lo = ([($it.index - 60) 0] | math max)
                mut back = -1
                mut k = $it.index - 1
                while $k >= $lo {
                    if (($lines | get $k) =~ ('^enum ' + $c3name + 'Kind\d* : char')) { $back = $k; break }
                    $k = $k - 1
                }
                if $back >= 0 { $doc = (doc-above $lines $back) }
            }
            if $doc == null {
                $problems = ($problems | append $"($fname):($n): ($c3name) has since ($want) but no doc block")
            } else if ($doc | where {|l| ($l | str trim) == $'@since "($want)"' } | is-empty) {
                $problems = ($problems | append $"($fname):($n): ($c3name): missing '@since \"($want)\"'")
            }
        }

        # free text after the first annotation inside a doc block
        mut i = 0
        let total = ($lines | length)
        while $i < $total {
            if ((($lines | get $i) | str trim) != '<*') { $i = $i + 1; continue }
            mut j = $i + 1
            mut seen = false
            while ($j < $total) and ((($lines | get $j) | str trim) != '*>') {
                let s = ((($lines | get $j)) | str trim)
                if ($s | str starts-with '@') {
                    $seen = true
                } else if (not ($s | is-empty)) and $seen {
                    $problems = ($problems | append $"($fname):($j + 1): free text after an annotation: (py-str (cut $s 50))")
                }
                $j = $j + 1
            }
            $i = $j + 1
        }
    }

    # both codec functions of a versioned struct carry the same annotation
    let codec = ((open --raw ($ROOT | path join 'src' 'lsp_codec.c3')) | lines)
    mut codec_docs = 0
    for it in ($codec | enumerate) {
        let sig = (codec-sig $it.item)
        if $sig == null { continue }
        let c3name = (if $sig.dir == 'enc' { $sig.name } else { pascal $sig.name })
        let key = ($pascal_map | get --optional $c3name)
        let want = (if $key == null { null } else { since-version (($structures | get $key) | get --optional since) })
        if $want == null { continue }
        $codec_docs = $codec_docs + 1
        let doc = ((doc-above $codec $it.index) | default [])
        if ($doc | where {|l| ($l | str trim) == $'@since "($want)"' } | is-empty) {
            $problems = ($problems | append $"src/lsp_codec.c3:($it.index + 1): ($c3name) codec missing '@since \"($want)\"'")
        }
    }

    let member_lines = ((open --raw ($ROOT | path join 'src' 'lsp_types.c3')) | lines)
    let member_tags = ($member_lines | where {|l| not ($l | parse -r $MEMBER_TAGGED_RE | is-empty) } | length)
    let lp = "\u{28}"
    let rp = "\u{29}"
    let rest = ($tags | into string) + " declaration tags, " + ($member_tags | into string) + " member tags, " + ($codec_docs | into string) + " codec docs on versioned structs"
    print ("@since annotations: " + ($annotations | into string) + " " + $lp + $rest + $rp)
    $problems
}

# Collect the integer enumerations referenced from a metaModel type tree.
def walk-types [t: any, ints: record, used: list]: nothing -> list {
    let d = ($t | describe)
    if ($d | str starts-with 'record') {
        mut u = $used
        if (($t | get --optional kind) == 'reference') {
            let n = ($t | get --optional name)
            if ($n != null) and ($n in ($ints | columns)) { $u = ($u | append $n) }
        }
        for c in ($t | columns) {
            $u = (walk-types ($t | get $c) $ints $u)
        }
        $u
    } else if ($d | str starts-with 'list') {
        mut u = $used
        for x in $t { $u = (walk-types $x $ints $u) }
        $u
    } else {
        $used
    }
}

def audit-enums [meta: record, src: list, codec_text: string]: nothing -> record {
    mut problems = []
    mut ints = {}
    mut open_enums = []
    for e in $meta.enumerations {
        let n = ($e | get name)
        if ((($e | get type) | get --optional name) != 'string') {
            $ints = ($ints | insert $n (($e | get values) | each {|v| $v | get value }))
        }
        if (($e | get --optional supportsCustomValues) | default false) {
            $open_enums = ($open_enums | append $n)
        }
    }

    mut used = []
    for s in $meta.structures {
        for p in (($s | get --optional properties) | default []) {
            $used = (walk-types ($p | get type) $ints $used)
        }
    }
    for m in ($meta.requests | append $meta.notifications) {
        $used = (walk-types (($m | get --optional params) | default []) $ints $used)
        $used = (walk-types (($m | get --optional result) | default {}) $ints $used)
        $used = (walk-types (($m | get --optional errorData) | default {}) $ints $used)
    }

    mut boolfn = {}
    for it in ($src | enumerate | where {|it| $it.item | str starts-with 'fn bool ' }) {
        $boolfn = (rec-put $boolfn $it.item $it.index)
    }

    mut sites_checked = 0
    for name in ($ints | columns) {
        let values = ($ints | get $name)
        let helper = (snake $name) + '_is_declared'
        let sig = 'fn bool ' + $helper + '(long v) @inline'
        let li = ($boolfn | get --optional $sig)
        mut expr = ''
        mut has_expr = false
        if ($li != null) and (($src | get ($li + 1)) == '{') and (($src | get ($li + 2)) =~ '^\treturn .*;') {
            $expr = (($src | get ($li + 2)) | parse -r '^\treturn (?<e>.*?);$' | first | get e)
            $has_expr = true
        }
        let sites = (count-re $codec_text ('\b' + $helper + '\('))
        if $name in $open_enums {
            if $has_expr or ($sites > 0) {
                $problems = ($problems | append $"($name): open set is range-checked (it must accept unknown values)")
            }
            continue
        }
        if ($name in $used) and (not $has_expr) {
            $problems = ($problems | append $"($name): closed set has no membership test")
            continue
        }
        if not $has_expr { continue }
        let got = ($expr | parse -r 'v == (?<n>-?\d+)' | get n | each {|x| $x | into int } | sort)
        if $got != ($values | sort) {
            $problems = ($problems | append $"($name): membership test (py-list $got) != declared (py-list ($values | sort))")
        }
        if ($name in $used) and ($sites == 0) {
            $problems = ($problems | append $"($name): membership test exists but no decoder calls it")
        }
        $sites_checked = $sites_checked + $sites
    }
    let all_ints = $ints
    let open_int = ($open_enums | where {|n| $n in ($all_ints | columns) } | length)
    {problems: $problems, sites_checked: $sites_checked, open_int: $open_int}
}

def audit-envelopes [types_text: string, rpc_text: string]: nothing -> list {
    mut problems = []
    mut stray = 0
    let types_lines = ($types_text | lines)
    for name in $ENVELOPE_NAMES {
        let re = ('^\s*(?:struct|enum|alias|constset) ' + $name + '\b')
        if not ($types_lines | where {|l| $l =~ $re } | is-empty) {
            $problems = ($problems | append $"src/lsp_types.c3: defines ($name), which belongs to the base protocol")
            $stray = $stray + 1
        }
    }
    if ($types_text | str contains '"jsonrpc"') {
        $problems = ($problems | append 'src/lsp_types.c3: mentions "jsonrpc"; the base protocol is not part of the metaModel')
        $stray = $stray + 1
    }

    # (required writes, forbidden writes); the two forbidden lists together are
    # the "exactly one of result and error" rule
    let rules = [
        {name: 'response_message', needs: ['set("jsonrpc"' 'set("result"'], forbids: ['set("error"']}
        {name: 'error_message', needs: ['set("jsonrpc"' 'set("error"'], forbids: ['set("result"']}
        {name: 'notification_message', needs: ['set("jsonrpc"' 'set("method"'], forbids: ['set("id"' 'write_to(']}
        {name: 'request_message', needs: ['set("jsonrpc"' 'set("method"' 'write_to('], forbids: []}
    ]
    mut builders = 0
    for rule in $rules {
        let body = (c3-function-body $rpc_text $rule.name)
        if $body == null {
            $problems = ($problems | append $"src/lsp_rpc.c3: missing builder ($rule.name)")
            continue
        }
        $builders = $builders + 1
        for n in $rule.needs {
            if not ($body | str contains $n) {
                $problems = ($problems | append $"($rule.name): does not write (py-str $n)")
            }
        }
        for n in $rule.forbids {
            if ($body | str contains $n) {
                $problems = ($problems | append $"($rule.name): must not write (py-str $n)")
            }
        }
    }

    let write_to = (c3-function-body $rpc_text 'write_to')
    if $write_to == null {
        $problems = ($problems | append 'RequestId.write_to: missing')
    } else {
        for tag in [INTEGER STRING UNKNOWN] {
            if not ($write_to | str contains $'case ($tag):') {
                $problems = ($problems | append $"RequestId.write_to: tag ($tag) is not written")
            }
        }
        if (count-re $write_to 'set\("id"') != 3 {
            $problems = ($problems | append 'RequestId.write_to: each of the three tags must write an "id" member')
        }
    }

    let read_id = (c3-function-body $rpc_text 'read_id')
    if $read_id == null {
        $problems = ($problems | append 'read_id: missing')
    } else {
        for n in ['is_int()' 'is_string()' 'is_null()' 'return BAD_ID~;'] {
            if not ($read_id | str contains $n) {
                $problems = ($problems | append $"read_id: ($n) missing from the tag test")
            }
        }
    }

    print $"envelope builders checked: ($builders); envelope types in generated code: ($stray)"
    $problems
}

# ------------------------------------------------------------------- driver

def main [metaModel?: string] {
    let meta_path = (if ($metaModel | is-empty) { $ROOT | path join 'tools' 'metaModel.json' } else { $metaModel })
    let meta = ((open --raw $meta_path) | from json)
    let src = (((open --raw ($ROOT | path join 'src' 'lsp_types.c3'))) | lines)
    let src_text = ($src | str join (char newline))
    let codec = (((open --raw ($ROOT | path join 'src' 'lsp_codec.c3'))) | lines)
    let codec_text = ($codec | str join (char newline))
    let rpc_text = ((open --raw ($ROOT | path join 'src' 'lsp_rpc.c3')))

    let decls = (index-declarations $src)
    mut structures = {}
    for s in $meta.structures { $structures = ($structures | insert ($s | get name) $s) }
    # PascalCase C3 name -> metaModel name. Building it once replaces ~800k `pascal`
    # calls (every codec function used to rescan all 387 structure names).
    mut pascal_map = {}
    for s in ($structures | columns) {
        let p = (pascal $s)
        if not ($p in ($pascal_map | columns)) { $pascal_map = ($pascal_map | insert $p $s) }
    }

    mut problems = []
    mut checked = 0
    mut keyed = 0
    let codec_keys = (read-codec-keys $codec)
    # Every top-level declaration body, cut out in a single pass. `$src | skip a |
    # take b` copies the whole list on every call, which cost ~1.5 s for 387 structs.
    let decl_order = ($decls | transpose name d | sort-by {|r| $r.d.start })
    let decl_starts = ($decl_order | get d | get start)
    let decl_names = ($decl_order | get name)
    let dcount = ($decl_starts | length)
    mut bodies = {}
    mut cur = ''
    mut buf = []
    mut oi = 0
    for it in ($src | enumerate) {
        if ($oi < $dcount) and ($it.index == ($decl_starts | get $oi)) {
            if $cur != '' { $bodies = (rec-put $bodies $cur $buf) }
            $cur = ($decl_names | get $oi)
            $buf = []
            $oi = $oi + 1
            continue
        }
        if $cur == '' { continue }
        if $it.item == '}' {
            # a column-0 brace closes the declaration, exactly as index-declarations
            # records `end`
            $bodies = (rec-put $bodies $cur $buf)
            $cur = ''
            $buf = []
            continue
        }
        $buf = ($buf | append $it.item)
    }
    # flattened properties per structure, filled as the structure pass goes and reused
    # by the codec-docs pass (props-of is a pure function of the metaModel)
    mut props_cache = {}
    mut body_flags = {}

    for s in $meta.structures {
        let name = ($s | get name)
        let c3 = (pascal $name)
        if not ($c3 in ($decls | columns)) {
            $problems = ($problems | append $"missing declaration for ($name) -> ($c3)")
            continue
        }
        let decl = ($decls | get $c3)
        if $decl.kind != 'struct' {
            $problems = ($problems | append $"($c3): is ($decl.kind), expected struct")
            continue
        }
        $checked = $checked + 1

        mut actual = {}
        mut prose = {}
        mut pending = []
        # the two union-arm facts the codec-docs pass needs, read off the same slice
        mut kind_hdr = false
        mut int_arm = false
        let body = (($bodies | get --optional $c3) | default [])
        for line in $body {
            if ($line | str contains 'Kind kind;') { $kind_hdr = true }
            if (not $int_arm) and ($line =~ '^\t(u?long|uint|long)\s') { $int_arm = true }
            let rows = (if ($line | str starts-with "\t") { $line | parse -r $MEMBER_RE } else { [] })
            if not ($rows | is-empty) {
                let m = ($rows | first)
                if $m.name != '_reserved' {
                    $actual = (rec-put $actual $m.name {
                        wrapped: ($m.ty | str starts-with 'Field{')
                        key: ($m | get --optional key)
                        since: ($m | get --optional tag)
                    })
                    $prose = (rec-put $prose $m.name $pending)
                }
                $pending = []
                continue
            }
            let s2 = ($line | str trim)
            if ($s2 | str starts-with '//') {
                $pending = ($pending | append $s2)
            } else if not ($s2 | is-empty) {
                $pending = []
            }
        }

        $body_flags = (rec-put $body_flags $c3 {kind_hdr: $kind_hdr, int_arm: $int_arm})
        mut expected = {}
        mut allowed = {}
        let flat = (props-of $name $structures)
        $props_cache = (rec-put $props_cache $name $flat.props)
        $problems = ($problems ++ $flat.problems)
        for pair in $flat.props {
            let f = (c3-field-name $pair.name)
            let prop = $pair.prop
            let want = (since-version ($prop | get --optional since))
            let optional = (($prop | get --optional optional) | default false)
            $expected = (rec-put $expected $f {
                wrapped: ($optional == true)
                name: ($prop | get name)
                want: $want
            })
            let mentioned = (mentioned-versions ($prop | get --optional documentation))
            $allowed = (rec-put $allowed $f (if $want == null { $mentioned } else { $mentioned | append $want | uniq }))
        }

        let act = $actual
        let exp = $expected
        let missing = ($exp | columns | where {|f| not ($f in ($act | columns)) } | sort)
        let extra = ($act | columns | where {|f| not ($f in ($exp | columns)) } | sort)
        if (not ($missing | is-empty)) or (not ($extra | is-empty)) {
            $problems = ($problems | append $"($c3): missing=(py-list $missing) extra=(py-list $extra)")
            continue
        }

        for f in ($expected | columns) {
            let exp = ($expected | get $f)
            let act = ($actual | get $f)
            if $act.wrapped != $exp.wrapped {
                let a = (if $exp.wrapped { 'Field{}' } else { 'plain' })
                let b = (if $act.wrapped { 'Field{}' } else { 'plain' })
                $problems = ($problems | append $"($c3).($f): want ($a), got ($b)")
            }
            if $act.since != $exp.want {
                $problems = ($problems | append $"($c3).($f): member tag (py-val $act.since) != metaModel since (py-val $exp.want)")
            }
            let claims = ((($prose | get --optional $f) | default []) | where {|c| $c =~ '^// Since \d' })
            if ($exp.want != null) and ($claims | where {|c| $c | str starts-with $'// Since ($exp.want)' } | is-empty) {
                $problems = ($problems | append $"($c3).($f): no '// Since ($exp.want)' prose line")
            }
            for c in $claims {
                let ver = (($c | parse -r '^// Since (?<v>\d+\.\d+(?:\.\d+)?)' | first) | get v)
                if not ($ver in ($allowed | get $f)) {
                    $problems = ($problems | append $"($c3).($f): prose claims version ($ver), which the metaModel never names")
                }
            }
            if $act.key == null {
                $problems = ($problems | append $"($c3).($f): no @Json wire key")
            } else if $act.key != $exp.name {
                $problems = ($problems | append $"($c3).($f): wire key (py-str $act.key) != metaModel (py-str $exp.name)")
            } else {
                $keyed = $keyed + 1
            }
        }

        let act2 = $actual
        let keys = ($act2 | columns | where {|f| (($act2 | get $f).key) != null } | each {|f| ($act2 | get $f).key })
        if ($keys | length) != ($keys | uniq | length) {
            $problems = ($problems | append $"($c3): duplicate @Json wire key")
        }
        let wrote = (($codec_keys | get --optional $c3) | default [])
        if ($wrote != $keys) or (($wrote | sort) != ($keys | sort)) {
            $problems = ($problems | append $"($c3): codec keys (py-list $wrote) != annotated keys (py-list $keys)")
        }
    }

    let enums = ($meta.enumerations | length)
    for e in $meta.enumerations {
        let name = ($e | get name)
        if ((($e | get type) | get --optional name) == 'string') {
            let start = ($src | enumerate | where {|it| $it.item | str starts-with $'alias (pascal $name) = String;' } | get index | first)
            if $start == null {
                $problems = ($problems | append $"missing string enum ($name)")
                continue
            }
            mut region = []
            for line in ($src | skip ($start + 1)) {
                if ($line | str starts-with '<*') or ($line | str starts-with 'struct ') or ($line | str starts-with 'alias ') or ($line | str starts-with 'enum ') or ($line | str starts-with 'constset ') {
                    break
                }
                $region = ($region | append $line)
            }
            let got = (get-all $region '^const String [A-Z_0-9]+ = "(?<v>.*)";$' v | sort)
            let want = (($e | get values) | each {|v| $v | get value } | sort)
            if $got != $want {
                $problems = ($problems | append $"($name): constants (py-list $got) != values (py-list $want)")
            }
            continue
        }
        let c3 = (pascal $name)
        if not ($c3 in ($decls | columns)) {
            $problems = ($problems | append $"missing enumeration ($name)")
            continue
        }
        let decl = ($decls | get $c3)
        if $decl.kind != 'constset' {
            $problems = ($problems | append $"($name): expected constset, got ($decl.kind)")
            continue
        }
        let body = ($src | skip $decl.start | take ($decl.end - $decl.start + 1))
        for v in ($e | get values) {
            let mem = (const-name ($v | get name))
            let val = ($v | get value)
            if ($body | where {|l| $l =~ $'^\t($mem) = ($val)\b' } | is-empty) {
                $problems = ($problems | append $"($name): member ($mem) = ($val) missing")
            }
        }
    }

    let requests = ($meta.requests | each {|r| $r | get method } | uniq)
    let notifications = ($meta.notifications | each {|n| $n | get method } | uniq)
    let table = (get-all $src 'case "(?<m>[^"]+)"' m | uniq)
    let all_methods = ($requests | append $notifications | uniq)
    for m in ($all_methods | where {|x| $x not-in $table } | sort) {
        $problems = ($problems | append $"method table missing ($m)")
    }
    for m in ($table | where {|x| $x not-in $all_methods } | sort) {
        $problems = ($problems | append $"method table extra ($m)")
    }

    $problems = ($problems ++ (audit-codec-docs $structures $src $codec $decls $props_cache $pascal_map $body_flags))
    $problems = ($problems ++ (audit-since $meta $structures $pascal_map))
    let en = (audit-enums $meta $src $codec_text)
    $problems = ($problems ++ $en.problems)
    $problems = ($problems ++ (audit-envelopes $src_text $rpc_text))

    print $"structures checked: ($checked)/($structures | columns | length)"
    print $"@Json wire keys: ($keyed) members, ($codec_keys | columns | length) codecs cross-checked"
    print $"enumerations checked: ($enums)"
    print $"closed enum decode sites range-checked: ($en.sites_checked); open integer sets left open: ($en.open_int)"
    print $"methods: ($requests | length) requests + ($notifications | length) notifications = ($all_methods | length), table arms ($table | length)"
    print $"problems: ($problems | length)"
    if not ($problems | is-empty) {
        for p in ($problems | first 40) {
            print $"  - ($p)"
        }
        exit 1
    }
}
