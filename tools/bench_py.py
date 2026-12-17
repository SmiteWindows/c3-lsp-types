"""Nu vs Python on the three primitives audit.py / generate.py are built from.

Mirror of tools/bench_nu.nu with the same three phases, so the numbers can be
compared directly:

  A  scan 1.7 MB / 54k lines of generated C3 by shape (audit's core loop)
  B  build a 60k-line document by joining per-member fragments (generate's core)
  C  walk the 435 KB metaModel and count nodes (both tools' input side)

Usage:  python tools/bench_py.py [--root PATH]
"""

import argparse
import json
import os
import re
import time

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))


def ms(fn):
    start = time.perf_counter()
    value = fn()
    return (time.perf_counter() - start) * 1000.0, value


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--root", default=ROOT)
    args = ap.parse_args()

    types = os.path.join(args.root, "src", "lsp_types.c3")
    codec = os.path.join(args.root, "src", "lsp_codec.c3")
    meta = os.path.join(args.root, "tools", "metaModel.json")

    types_text = open(types, encoding="utf-8").read()
    codec_text = open(codec, encoding="utf-8").read()

    def scan():
        t = types_text.splitlines()
        c = codec_text.splitlines()
        return {
            "structs": sum(1 for l in t if l.startswith("struct ")),
            "json_keys": sum(1 for l in t if '@Json("' in l),
            "since_tags": sum(1 for l in t if "@Since(" in l),
            "codec_fn": sum(1 for l in c if l.startswith("fn ")),
            "decoded": sum(1 for l in c if "decode_" in l),
        }

    def build():
        return len(
            "\n".join(
                f'  @json("key_{i}") member_{i}: Option<Field<String>>;' for i in range(1, 60001)
            )
        )

    def walk():
        m = json.load(open(meta, encoding="utf-8"))
        return {
            "structures": len(m["structures"]),
            "properties": sum(len(s.get("properties", [])) for s in m["structures"]),
            "enumerations": len(m["enumerations"]),
            "requests": len(m["requests"]),
        }

    a_ms, a = ms(scan)
    b_ms, b = ms(build)
    c_ms, c = ms(walk)

    print(f"A scan 54k lines:      {a_ms:.0f} ms  {json.dumps(a)}")
    print(f"B build 60k lines:     {b_ms:.0f} ms  {b} chars")
    print(f"C walk metaModel.json: {c_ms:.0f} ms  {json.dumps(c)}")


if __name__ == "__main__":
    main()