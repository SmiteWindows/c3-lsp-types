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
        # Two primitives, mirrored exactly in bench_nu.nu so the numbers are
        # comparable: occurrence counts (str.count / split row) and anchored
        # regex match counts (re.findall / parse -r).
        return {
            "structs": len(re.findall(r"(?m)^struct ", types_text)),
            "json_keys": types_text.count('@Json("'),
            "since_tags": types_text.count("@Since("),
            "codec_fn": len(re.findall(r"(?m)^fn ", codec_text)),
            "decoded": codec_text.count("decode_"),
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