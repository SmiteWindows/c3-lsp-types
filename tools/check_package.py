"""Check that what we ship as a C3 library is what we say we ship.

The compiler writes `manifest.json` into every `.c3l` itself, and it silently
ignores a hand-written `manifest.json` in the project directory. Two things can
therefore rot without anybody noticing:

  * the package can start shipping files nobody asked for (a global `sources`
    entry such as `test/**` leaks into the archive, and the target glob shows up
    twice in the manifest), and
  * the two descriptors - the repo-root `manifest.json` used when the checkout is
    consumed as an unpacked library, and the generated one inside the archive -
    can drift apart in name or version.

This script pins all of it down. Run it after `c3c build c3_lsp_types`.

Usage:
    python tools/check_package.py [--c3l PATH]
"""

import argparse
import glob
import json
import os
import sys
import zipfile

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
LIB_TARGET = "c3_lsp_types"
EXPECTED_SOURCES = ["src/**"]
REQUIRED_ENTRIES = ["manifest.json", "LICENSE", "README.md"]


def load_json(path):
    with open(path, encoding="utf-8") as f:
        return json.load(f)


def check_project(problems):
    path = os.path.join(ROOT, "project.json")
    project = load_json(path)
    target = project.get("targets", {}).get(LIB_TARGET)
    if target is None:
        problems.append(f"project.json: no target named {LIB_TARGET!r}")
    else:
        if target.get("type") != "source-lib":
            problems.append(f"project.json: {LIB_TARGET} type is {target.get('type')!r}, expected 'source-lib'")
        if "sources" in target:
            problems.append(
                f"project.json: {LIB_TARGET} uses 'sources'; c3c appends it to the global sources, "
                "so test/** would be packaged. Use 'sources-override' instead."
            )
        if target.get("sources-override") != EXPECTED_SOURCES:
            problems.append(
                f"project.json: {LIB_TARGET} sources-override is {target.get('sources-override')!r}, "
                f"expected {EXPECTED_SOURCES!r}"
            )
    if not project.get("version"):
        problems.append("project.json: no version")
    return project


def check_root_manifest(project, problems):
    path = os.path.join(ROOT, "manifest.json")
    if not os.path.exists(path):
        problems.append("manifest.json: missing; the checkout cannot be used as an unpacked library")
        return None
    manifest = load_json(path)
    if manifest.get("provides") != LIB_TARGET:
        problems.append(f"manifest.json: provides is {manifest.get('provides')!r}, expected {LIB_TARGET!r}")
    if manifest.get("version") != project.get("version"):
        problems.append(
            f"manifest.json: version {manifest.get('version')!r} != project.json {project.get('version')!r}"
        )
    if manifest.get("authors") != project.get("authors"):
        problems.append("manifest.json: authors differ from project.json")
    if manifest.get("sources") != EXPECTED_SOURCES:
        problems.append(f"manifest.json: sources is {manifest.get('sources')!r}, expected {EXPECTED_SOURCES!r}")
    if "targets" in manifest:
        problems.append("manifest.json: 'targets' present; a pure-source library should work on every platform")
    return manifest


def check_archive(c3l, project, manifest, problems):
    if not os.path.exists(c3l):
        problems.append(f"{os.path.relpath(c3l, ROOT)}: missing, run 'c3c build {LIB_TARGET}' first")
        return
    with zipfile.ZipFile(c3l) as z:
        names = [info.filename for info in z.infolist()]
        duplicates = sorted({n for n in names if names.count(n) > 1})
        if duplicates:
            problems.append(f"archive: duplicate entries {duplicates}")

        for required in REQUIRED_ENTRIES:
            if required not in names:
                problems.append(f"archive: {required} is not packaged")

        strays = [n for n in names if n.startswith(("test/", "examples/", "tools/", "out/"))]
        if strays:
            problems.append(f"archive: unexpected entries {strays}")

        packaged_c3 = sorted(n for n in names if n.endswith(".c3"))
        on_disk = sorted(
            "src/" + os.path.basename(p) for p in glob.glob(os.path.join(ROOT, "src", "*.c3"))
        )
        if packaged_c3 != on_disk:
            problems.append(f"archive: sources {packaged_c3} != on-disk sources {on_disk}")

        embedded = json.loads(z.read("manifest.json").decode("utf-8"))

    for key in ("provides", "version", "authors"):
        if embedded.get(key) != manifest.get(key):
            problems.append(f"archive manifest: {key} {embedded.get(key)!r} != manifest.json {manifest.get(key)!r}")
    sources = embedded.get("sources")
    if sources != EXPECTED_SOURCES:
        problems.append(f"archive manifest: sources is {sources!r}, expected {EXPECTED_SOURCES!r}")
    if isinstance(sources, list) and len(sources) != len(set(sources)):
        problems.append(f"archive manifest: sources has duplicates {sources!r}")
    if embedded.get("langrev") != manifest.get("langrev"):
        problems.append(f"archive manifest: langrev {embedded.get('langrev')!r} != manifest.json {manifest.get('langrev')!r}")

    print(f"archive: {len(names)} entries ({', '.join(sorted(names))})")
    print(f"archive manifest: provides={embedded.get('provides')} version={embedded.get('version')} sources={sources}")


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--c3l", default=os.path.join(ROOT, "out", f"{LIB_TARGET}.c3l"), help="path to the built .c3l")
    args = ap.parse_args()

    problems = []
    project = check_project(problems)
    manifest = check_root_manifest(project, problems)
    if manifest is not None:
        print(
            "manifest.json: provides={} version={} langrev={} sources={}".format(
                manifest.get("provides"), manifest.get("version"), manifest.get("langrev"), manifest.get("sources")
            )
        )
        check_archive(args.c3l, project, manifest, problems)

    if problems:
        for p in problems:
            print("FAIL:", p)
        print(f"problems: {len(problems)}")
        return 1
    print("problems: 0")
    return 0


if __name__ == "__main__":
    sys.exit(main())