#!/usr/bin/env nu
# Prove the generated contracts are compiled in and actually fire.
#
# NuShell port of tools/verify_contracts.py. `c3c test` cannot assert on a panic:
# a contract violation aborts the process, so this harness builds two throwaway
# programs against src/ and inspects their exit codes instead:
#
#   * legal   - encode a Position with line == 2^31-1, expect "legal ok" and 0;
#   * illegal - encode a Position with line == 3e9, expect a non-zero exit and a
#               "@require ... violated" message.
#
# Nu has no subprocess-with-captured-output builtin, so it uses `complete`, which
# is exactly the record shape this needs: stdout, stderr, exit_code. The Python
# version relies on `cwd=workdir`; Nu's `cd` is session-wide, so the output path
# is passed absolute instead - same effect, no cwd juggling.
#
# Usage:  nu tools/verify_contracts.nu [--c3c PATH]

const LEGAL = 'module contract_legal;

import lsp_types;
import std::collections::object;
import std::io;

fn void main()
{
	Position p = { .line = 2147483647, .character = 0 };
	Object* encoded = p.to_object(tmem);
	if (encoded.is_map()) io::printn("legal ok");
}'

const ILLEGAL = 'module contract_illegal;

import lsp_types;
import std::collections::object;
import std::io;

fn void main()
{
	Position p = { .line = 3000000000, .character = 0 };
	io::printn("encoding an out-of-range position");
	Object* encoded = p.to_object(tmem);
	io::printn("contract did not fire");
}'

# Python keeps the last 3000 characters of a failed build log; Nu's string
# ranges are index based, so the window is computed by hand.
def tail-3000 [s: string] {
    let len = ($s | str length)
    if $len <= 3000 { return $s }
    $s | str substring ($len - 3000)..
}

def find-c3c [explicit: any] {
    if $explicit != null { return $explicit }
    let from_env = ($env | get --optional C3C)
    if $from_env != null { return $from_env }
    let found = (which c3c | get --optional 0 | get --optional path)
    if $found != null { return $found }
    print "c3c not found: pass --c3c PATH or set C3C"
    exit 1
}

def run-case [c3c: string, src: list, workdir: string, name: string, source: string] {
    let path = ($workdir | path join $"($name).c3")
    # c3c appends the platform suffix unconditionally: `-o legal.exe` writes
    # legal.exe.exe. Pass the bare stem and add the suffix once, here.
    let stem = ($workdir | path join $name)
    let exe = $"($stem).exe"
    $source | save --force $path

    let build = (do { ^$c3c compile ...$src $path -o $stem } | complete)
    if $build.exit_code != 0 {
        print (tail-3000 $build.stdout)
        print (tail-3000 $build.stderr)
        print $"($name): compile failed"
        exit 1
    }
    if not ($exe | path exists) {
        print $"($name): compile reported success but ($exe) is missing"
        exit 1
    }
    do { ^$exe } | complete
}

def main [--c3c: string] {
    let root = ($env.CURRENT_FILE | path dirname | path dirname)
    let c3c = (find-c3c $c3c)
    let src = [($root | path join "src" "lsp_types.c3") ($root | path join "src" "lsp_codec.c3")]

    let workdir = ($env.TEMP | path join $"lsp-contract-(random int 100000..999999)")
    mkdir $workdir

    mut failures = []
    let legal = (run-case $c3c $src $workdir "legal" $LEGAL)
    if $legal.exit_code != 0 or (not ($legal.stdout | str contains "legal ok")) {
        $failures = ($failures | append $"legal case exited ($legal.exit_code): ($legal.stdout | str trim)")
    }

    let illegal = (run-case $c3c $src $workdir "illegal" $ILLEGAL)
    let combined = (($illegal.stdout + $illegal.stderr) | str lowercase)
    if $illegal.exit_code == 0 {
        $failures = ($failures | append "illegal case exited 0: the @require contract did not fire")
    } else if not ($combined | str contains "violated") {
        $failures = ($failures | append $"illegal case exited ($illegal.exit_code) without a contract message")
    } else if ($illegal.stdout | str lowercase | str contains "contract did not fire") {
        $failures = ($failures | append "illegal case reached the end of main")
    }

    rm --recursive --force $workdir

    if not ($failures | is-empty) {
        for f in $failures { print $"FAIL: ($f)" }
        exit 1
    }
    print "contracts verified: 2^31-1 encodes, 3e9 aborts on the @require"
}