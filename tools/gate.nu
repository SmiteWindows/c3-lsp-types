#!/usr/bin/env nu
# gate.nu — the release gate for a local checkout: Nu tools, one process each.
#
# The remote gate is tools/gate.py: same steps, same order, the Python tools. A
# change is only releasable when both agree, so the step list here and there has to
# be kept in sync by hand - it is nine lines, not a framework.
#
# Usage: nu tools/gate.nu [--c3c PATH]

let ROOT = (($env.CURRENT_FILE | path dirname) | path dirname)
cd $ROOT

def exe-of [name: string]: nothing -> string {
    let base = ('out' | path join $name)
    let win = ($base + '.exe')
    if ($win | path exists) { return $win }
    if ($base | path exists) { return $base }
    $base
}

def run-step [name: string, body: closure]: nothing -> record {
    print -n $"  ($name | fill -w 22) "
    let t0 = (date now)
    let r = (do $body)
    let took = ((((date now) - $t0) / 1ms) | math round | into int)
    let ok = (($r | get --optional exit_code) == 0)
    print (if $ok { $"ok   ($took) ms" } else { $"FAIL ($took) ms" })
    {
        ok: $ok
        name: $name
        took: $took
        stdout: (($r | get --optional stdout) | default '')
        stderr: (($r | get --optional stderr) | default '')
    }
}

def build-then-run [label: string, target: string, exe: string, c3c: string]: nothing -> record {
    let built = (run-step ($label + ' (build)') { ^$c3c build $target | complete })
    if not $built.ok { return ($built | update name $label) }
    let ran = (run-step $label { ^$exe | complete })
    $ran
}

def main [--c3c: path]: nothing -> nothing {
    let c3c = (if $c3c == null { 'c3c' } else { $c3c })
    print $"root ($ROOT)"
    print $"c3c  ($c3c)"

    mut results = []
    $results = ($results | append (run-step 'audit' { ^nu tools/audit.nu | complete }))
    $results = ($results | append (run-step 'build static-lib' { ^$c3c build lsp-types | complete }))
    $results = ($results | append (run-step 'build source-lib' { ^$c3c build c3_lsp_types | complete }))
    $results = ($results | append (run-step 'check package' { ^nu tools/check_package.nu | complete }))
    $results = ($results | append (run-step 'c3c test' { ^$c3c test | complete }))
    $results = ($results | append (build-then-run 'example demo' 'example' (exe-of 'example') $c3c))
    $results = ($results | append (build-then-run 'uri-demo' 'uri-demo' (exe-of 'uri-demo') $c3c))
    $results = ($results | append (run-step 'contracts' { ^nu tools/verify_contracts.nu --c3c $c3c | complete }))
    $results = ($results | append (run-step 'docgen' { ^$c3c docgen | complete }))

    let bad = ($results | where {|r| not $r.ok })
    print $"steps: ($results | length)  failed: ($bad | length)  total: ($results | get took | math sum) ms"
    for r in $bad {
        print $"--- ($r.name) ---"
        let out = ($r.stdout | str trim)
        if not ($out | is-empty) { print ($out | str substring 0..<([($out | str length) 2000] | math min)) }
        let err = ($r.stderr | str trim)
        if not ($err | is-empty) { print $err }
    }
    if ($bad | is-empty) { exit 0 } else { exit 1 }
}

