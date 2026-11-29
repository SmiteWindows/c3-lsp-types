"""Prove the generated contracts are compiled in and actually fire.

`c3c test` cannot assert on a panic: a contract violation aborts the process. So
this harness builds two throwaway programs against `src/` and inspects their exit
codes instead:

  * legal   - encode a Position with line == 2^31-1, expect the process to print
              "legal ok" and exit 0;
  * illegal - encode a Position with line == 3e9, expect a non-zero exit and a
              "@require ... violated" message on stderr.

Usage:
    python tools/verify_contracts.py [--c3c PATH]
"""

import argparse
import os
import shutil
import subprocess
import sys
import tempfile

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
SRC = [os.path.join(ROOT, "src", "lsp_types.c3"), os.path.join(ROOT, "src", "lsp_codec.c3")]

LEGAL = """module contract_legal;

import lsp_types;
import std::collections::object;
import std::io;

fn void main()
{
	Position p = { .line = 2147483647, .character = 0 };
	Object* encoded = p.to_object(tmem);
	if (encoded.is_map()) io::printn("legal ok");
}
"""

ILLEGAL = """module contract_illegal;

import lsp_types;
import std::collections::object;
import std::io;

fn void main()
{
	Position p = { .line = 3000000000, .character = 0 };
	io::printn("encoding an out-of-range position");
	Object* encoded = p.to_object(tmem);
	io::printn("contract did not fire");
}
"""


def find_c3c(explicit):
    if explicit:
        return explicit
    if os.environ.get("C3C"):
        return os.environ["C3C"]
    found = shutil.which("c3c")
    if found:
        return found
    raise SystemExit("c3c not found: pass --c3c PATH or set C3C")


def run_case(c3c, workdir, name, source):
    path = os.path.join(workdir, f"{name}.c3")
    with open(path, "w", encoding="utf-8") as f:
        f.write(source)
    exe = f"{name}.exe"
    build = subprocess.run(
        [c3c, "compile", *SRC, path, "-o", exe],
        cwd=workdir,
        capture_output=True,
        text=True,
        encoding="utf-8",
        errors="replace",
    )
    if build.returncode != 0:
        print(build.stdout[-3000:])
        print(build.stderr[-3000:])
        raise SystemExit(f"{name}: compile failed")
    run = subprocess.run([os.path.join(workdir, exe)], cwd=workdir, capture_output=True, text=True,
                         encoding="utf-8", errors="replace")
    return run


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--c3c", help="path to c3c (default: $C3C or PATH)")
    args = ap.parse_args()
    c3c = find_c3c(args.c3c)

    workdir = tempfile.mkdtemp(prefix="lsp-contract-")
    failures = []
    try:
        legal = run_case(c3c, workdir, "legal", LEGAL)
        if legal.returncode != 0 or "legal ok" not in legal.stdout:
            failures.append(f"legal case exited {legal.returncode}: {legal.stdout.strip()!r}")

        illegal = run_case(c3c, workdir, "illegal", ILLEGAL)
        combined = (illegal.stdout + illegal.stderr).lower()
        if illegal.returncode == 0:
            failures.append("illegal case exited 0: the @require contract did not fire")
        elif "violated" not in combined:
            failures.append(f"illegal case exited {illegal.returncode} without a contract message")
        elif "contract did not fire" in illegal.stdout.lower():
            failures.append("illegal case reached the end of main")
    finally:
        shutil.rmtree(workdir, ignore_errors=True)

    if failures:
        for f in failures:
            print("FAIL:", f)
        return 1
    print("contracts verified: 2^31-1 encodes, 3e9 aborts on the @require")
    return 0


if __name__ == "__main__":
    sys.exit(main())
