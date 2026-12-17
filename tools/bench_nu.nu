#!/usr/bin/env nu
# Nu half of the Nu-vs-Python measurement. Mirror of tools/bench_py.py:
#
#   A  scan 1.7 MB / 54k lines of generated C3 by shape (audit's core loop)
#   B  build a 60k-line document by joining per-member fragments (generate's core)
#   C  walk the 435 KB metaModel and count nodes (both tools' input side)
#
# Usage:  nu tools/bench_nu.nu [--root PATH]

def ms [f: closure] {
    let start = (date now)
    let value = (do $f)
    let elapsed = (((date now) - $start) | into int) / 1000000
    {ms: $elapsed, value: $value}
}

def main [--root: string] {
    let root = if $root == null { $env.CURRENT_FILE | path dirname | path dirname } else { $root }
    let types = ($root | path join "src" "lsp_types.c3")
    let codec = ($root | path join "src" "lsp_codec.c3")
    let meta = ($root | path join "tools" "metaModel.json")

    let types_text = (open --raw $types)
    let codec_text = (open --raw $codec)

    let a = (ms {||
        let t = ($types_text | lines)
        let c = ($codec_text | lines)
        {
            structs: ($t | where {|l| $l | str starts-with "struct " } | length)
            json_keys: ($t | where {|l| $l | str contains '@Json("' } | length)
            since_tags: ($t | where {|l| $l | str contains '@Since(' } | length)
            codec_fn: ($c | where {|l| $l | str starts-with "fn " } | length)
            decoded: ($c | where {|l| $l | str contains "decode_" } | length)
        }
    })

    let b = (ms {||
        1..60000
        | each {|i| '  @Json("key_' + ($i | into string) + '") member_' + ($i | into string) + ': Option<Field<String>>;' }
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

    print $"A scan 54k lines:      ($a.ms) ms  ($a.value | to json -r)"
    print $"B build 60k lines:     ($b.ms) ms  ($b.value) chars"
    print $"C walk metaModel.json: ($c.ms) ms  ($c.value | to json -r)"
}