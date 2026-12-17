#!/usr/bin/env nu
# Nu half of the Nu-vs-Python measurement. Mirror of tools/bench_py.py:
#
#   A  scan 1.7 MB / 54k lines of generated C3 by shape (audit's core loop)
#   B  build a 60k-line document by joining per-member fragments (generate's core)
#   C  walk the 435 KB metaModel and count nodes (both tools' input side)
#
# The first version of this file scored the way a Python programmer writes Nu -
# `lines | where {|l| ...}` per pattern - and came out 10-20x slower than Python.
# The nushell skill set (nushell-core / nushell-data) points at the native
# primitives instead, and the gap mostly disappears:
#
#   * substring counting -> `split row` (native, one pass) instead of a closure
#     per line: 65 ms -> 2 ms for the @Json count;
#   * line-anchored counting -> `parse -r '(?m)^...'` (native regex) instead of
#     `where` + `str starts-with`: 52 ms -> 12 ms;
#   * the emit loop -> `par-each` instead of `each`: 568 ms -> 178 ms.
#
# Usage:  nu tools/bench_nu.nu [--root PATH]

def ms [f: closure] {
    let start = (date now)
    let value = (do $f)
    let elapsed = (((date now) - $start) | into int) / 1000000
    {ms: $elapsed, value: $value}
}

# Occurrences of a literal separator: split and count the gaps. `split row`
# keeps the empty tail, so n separators yield n+1 pieces.
def count-literal [text: string, needle: string] {
    ($text | split row $needle | length) - 1
}

# Lines matching an anchored regex: `parse -r` runs the regex engine in Rust.
def count-lines [text: string, pattern: string] {
    $text | parse -r $pattern | length
}

def main [--root: string] {
    let root = if $root == null { $env.CURRENT_FILE | path dirname | path dirname } else { $root }
    let types = ($root | path join "src" "lsp_types.c3")
    let codec = ($root | path join "src" "lsp_codec.c3")
    let meta = ($root | path join "tools" "metaModel.json")

    let types_text = (open --raw $types)
    let codec_text = (open --raw $codec)

    let a = (ms {||
        {
            structs: (count-lines $types_text '(?m)^struct ')
            json_keys: (count-literal $types_text '@Json("')
            since_tags: (count-literal $types_text '@Since(')
            codec_fn: (count-lines $codec_text '(?m)^fn ')
            decoded: (count-literal $codec_text 'decode_')
        }
    })

    let b = (ms {||
        1..60000
        | par-each {|i| '  @Json("key_' + ($i | into string) + '") member_' + ($i | into string) + ': Option<Field<String>>;' }
        | str join (char nl)
        | str length
    })

    let c = (ms {||
        let m = (open --raw $meta | from json)
        {
            structures: ($m.structures | length)
            properties: ($m.structures | each {|s| ($s | get --optional properties | default []) | length } | math sum)
            enumerations: ($m.enumerations | length)
            requests: ($m.requests | length)
        }
    })

    print $"A scan 54k lines:      ($a.ms | math round) ms  ($a.value | to json -r)"
    print $"B build 60k lines:     ($b.ms | math round) ms  ($b.value) chars"
    print $"C walk metaModel.json: ($c.ms | math round) ms  ($c.value | to json -r)"
}