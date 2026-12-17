#!/usr/bin/env nu
# Check that what we ship as a C3 library is what we say we ship.
#
# NuShell port of tools/check_package.py. Same four checks, same output:
#
#   * project.json: the source-lib target must use `sources-override`, not
#     `sources` (c3c appends a target's `sources` to the global list without
#     de-duplicating, which leaks test/** into the archive);
#   * manifest.json at the repo root: the descriptor that makes the checkout
#     usable as an unpacked library;
#   * the archive: entry set, duplicates, no test/examples/tools/out;
#   * the archive's own manifest.json vs the root one.
#
# Nu has no zip reader, so the archive is inspected through bsdtar (the `tar`
# shipped with Windows 10+ reads zip). Run after `c3c build c3_lsp_types`.
#
# Usage:  nu tools/check_package.nu [--c3l PATH]

const LIB_TARGET = "c3_lsp_types"
const EXPECTED_SOURCES = ["src/**"]
const REQUIRED_ENTRIES = ["manifest.json" "LICENSE" "README.md"]

# Render a value the way Python's repr does, so both tools print the same text.
def pyrepr [v: any] {
    let kind = ($v | describe)
    if $kind == "string" {
        $"'($v)'"
    } else if $kind == "nothing" {
        "None"
    } else if ($kind | str starts-with "list") {
        "[" + ($v | each {|x| pyrepr $x } | str join ", ") + "]"
    } else {
        $v | into string
    }
}

def has-key [rec: record, key: string] {
    ($rec | columns | any {|c| $c == $key })
}

def check-project [root: string, problems: list] {
    let path = ($root | path join "project.json")
    let project = (open --raw $path | from json)
    let targets = ($project | get --optional targets | default {})
    let target = ($targets | get --optional $LIB_TARGET)

    mut out = $problems
    if $target == null {
        $out = ($out | append $"project.json: no target named '($LIB_TARGET)'")
    } else {
        let ty = ($target | get --optional type)
        if $ty != "source-lib" {
            $out = ($out | append $"project.json: ($LIB_TARGET) type is (pyrepr $ty), expected 'source-lib'")
        }
        if (has-key $target "sources") {
            $out = ($out | append $"project.json: ($LIB_TARGET) uses 'sources'; c3c appends it to the global sources, so test/** would be packaged. Use 'sources-override' instead.")
        }
        let override = ($target | get --optional sources-override)
        if $override != $EXPECTED_SOURCES {
            $out = ($out | append $"project.json: ($LIB_TARGET) sources-override is (pyrepr $override), expected (pyrepr $EXPECTED_SOURCES)")
        }
    }
    if ($project | get --optional version) == null {
        $out = ($out | append "project.json: no version")
    }
    {project: $project, problems: $out}
}

def check-root-manifest [root: string, project: record, problems: list] {
    let path = ($root | path join "manifest.json")
    mut out = $problems
    if not ($path | path exists) {
        $out = ($out | append "manifest.json: missing; the checkout cannot be used as an unpacked library")
        return {manifest: null, problems: $out}
    }
    let manifest = (open --raw $path | from json)
    if ($manifest | get --optional provides) != $LIB_TARGET {
        $out = ($out | append $"manifest.json: provides is (pyrepr ($manifest | get --optional provides)), expected '($LIB_TARGET)'")
    }
    if ($manifest | get --optional version) != ($project | get --optional version) {
        $out = ($out | append $"manifest.json: version (pyrepr ($manifest | get --optional version)) != project.json (pyrepr ($project | get --optional version))")
    }
    if ($manifest | get --optional authors) != ($project | get --optional authors) {
        $out = ($out | append "manifest.json: authors differ from project.json")
    }
    if ($manifest | get --optional sources) != $EXPECTED_SOURCES {
        $out = ($out | append $"manifest.json: sources is (pyrepr ($manifest | get --optional sources)), expected (pyrepr $EXPECTED_SOURCES)")
    }
    if (has-key $manifest "targets") {
        $out = ($out | append "manifest.json: 'targets' present; a pure-source library should work on every platform")
    }
    {manifest: $manifest, problems: $out}
}

def check-archive [root: string, c3l: string, manifest: record, problems: list] {
    mut out = $problems
    if not ($c3l | path exists) {
        $out = ($out | append $"($c3l | path relative-to $root): missing, run 'c3c build ($LIB_TARGET)' first")
        return {problems: $out}
    }

    let names = (^tar -tf $c3l | lines | where {|l| ($l | str trim) != "" } | each {|l| $l | str trim })
    let duplicates = ($names | uniq -d | sort)
    if not ($duplicates | is-empty) {
        $out = ($out | append $"archive: duplicate entries (pyrepr $duplicates)")
    }
    for required in $REQUIRED_ENTRIES {
        if not ($names | any {|n| $n == $required }) {
            $out = ($out | append $"archive: ($required) is not packaged")
        }
    }
    let strays = ($names | where {|n| ["test/" "examples/" "tools/" "out/"] | any {|p| $n | str starts-with $p } } | sort)
    if not ($strays | is-empty) {
        $out = ($out | append $"archive: unexpected entries (pyrepr $strays)")
    }
    let packaged = ($names | where {|n| $n | str ends-with ".c3" } | sort)
    let on_disk = (ls ($root | path join "src") | where {|e| $e.name | str ends-with ".c3" } | get name | each {|p| "src/" + ($p | path basename) } | sort)
    if $packaged != $on_disk {
        $out = ($out | append $"archive: sources (pyrepr $packaged) != on-disk sources (pyrepr $on_disk)")
    }

    let embedded = (^tar -xOf $c3l "manifest.json" | str join (char nl) | from json)
    for key in ["provides" "version" "authors"] {
        if ($embedded | get --optional $key) != ($manifest | get --optional $key) {
            $out = ($out | append $"archive manifest: ($key) (pyrepr ($embedded | get --optional $key)) != manifest.json (pyrepr ($manifest | get --optional $key))")
        }
    }
    let sources = ($embedded | get --optional sources)
    if $sources != $EXPECTED_SOURCES {
        $out = ($out | append $"archive manifest: sources is (pyrepr $sources), expected (pyrepr $EXPECTED_SOURCES)")
    }
    if (($sources | describe) | str starts-with "list") and (($sources | length) != ($sources | uniq | length)) {
        $out = ($out | append $"archive manifest: sources has duplicates (pyrepr $sources)")
    }
    if ($embedded | get --optional langrev) != ($manifest | get --optional langrev) {
        $out = ($out | append $"archive manifest: langrev (pyrepr ($embedded | get --optional langrev)) != manifest.json (pyrepr ($manifest | get --optional langrev))")
    }

    print $"archive: ($names | length) entries \(($names | sort | str join ', '))"
    print $"archive manifest: provides=($embedded | get --optional provides) version=($embedded | get --optional version) sources=(pyrepr $sources)"
    {problems: $out}
}

def main [--c3l: string] {
    let root = ($env.CURRENT_FILE | path dirname | path dirname)
    let archive = if $c3l == null { $root | path join "out" $"($LIB_TARGET).c3l" } else { $c3l }

    let step1 = (check-project $root [])
    let step2 = (check-root-manifest $root $step1.project $step1.problems)
    mut problems = $step2.problems
    if $step2.manifest != null {
        print $"manifest.json: provides=($step2.manifest | get --optional provides) version=($step2.manifest | get --optional version) langrev=($step2.manifest | get --optional langrev) sources=(pyrepr ($step2.manifest | get --optional sources))"
        $problems = (check-archive $root $archive $step2.manifest $problems).problems
    }

    if not ($problems | is-empty) {
        for p in $problems { print $"FAIL: ($p)" }
        print $"problems: ($problems | length)"
        exit 1
    }
    print "problems: 0"
}