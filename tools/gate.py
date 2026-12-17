"""The release gate for a headless checkout: Python tools, one process each.

The local gate is tools/gate.nu - same steps, same order, the Nu tools. Keep the
two step lists in sync by hand; they are nine lines, not a framework.

Usage:
    python tools/gate.py [--c3c PATH]
"""

import argparse
import os
import subprocess
import sys
import time

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
PY = sys.executable


def exe_of(folder, name):
    base = os.path.join(ROOT, folder, name)
    for cand in (base + ".exe", base):
        if os.path.exists(cand):
            return cand
    return base


def run(name, argv):
    print(f"  {name:<22} ", end="", flush=True)
    start = time.time()
    p = subprocess.run(argv, cwd=ROOT, capture_output=True, text=True)
    took = int(round((time.time() - start) * 1000))
    ok = p.returncode == 0
    print(f"ok   {took} ms" if ok else f"FAIL ({took} ms)")
    return {"ok": ok, "name": name, "took": took, "stdout": p.stdout, "stderr": p.stderr}


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--c3c", default="c3c")
    args = ap.parse_args()
    c3c = args.c3c
    print(f"root {ROOT}")
    print(f"c3c  {c3c}")

    def build_then_run(label, target, exe):
        built = run(f"{label} (build)", [c3c, "build", target])
        if not built["ok"]:
            built["name"] = label
            return built
        return run(label, [exe])

    results = [
        run("audit", [PY, "tools/audit.py"]),
        run("build static-lib", [c3c, "build", "lsp-types"]),
        run("build source-lib", [c3c, "build", "c3_lsp_types"]),
        run("check package", [PY, "tools/check_package.py"]),
        run("c3c test", [c3c, "test"]),
        build_then_run("example demo", "example", exe_of("out", "example")),
        build_then_run("uri-demo", "uri-demo", exe_of("out", "uri-demo")),
        run("contracts", [PY, "tools/verify_contracts.py", "--c3c", c3c]),
        run("docgen", [c3c, "docgen"]),
    ]

    bad = [r for r in results if not r["ok"]]
    total = sum(r["took"] for r in results)
    print(f"steps: {len(results)}  failed: {len(bad)}  total: {total} ms")
    for r in bad:
        print(f"--- {r['name']} ---")
        print((r["stdout"] or "").strip()[:2000])
        if r["stderr"].strip():
            print(r["stderr"].strip()[:2000])
    return 0 if not bad else 1


if __name__ == "__main__":
    sys.exit(main())
