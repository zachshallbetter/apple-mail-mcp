#!/usr/bin/env python3
"""Deterministic mutation smoke test: 5 truncations + 5 random byte overwrites per corpus file
(seed 8). Counts crashes (non-zero exit) and hangs (>30 s) only; does not score output.

usage: fuzz_corpus.py <harness-binary> <mf|inhouse> <summary.json>
"""
import glob, json, os, random, subprocess, sys, tempfile

HERE = os.path.dirname(os.path.abspath(__file__))


def main():
    binary, cand, out = sys.argv[1:4]
    rng = random.Random(8)
    runs = crashes = hangs = 0
    examples = []
    with tempfile.TemporaryDirectory() as td:
        for src in sorted(p for p in glob.glob(os.path.join(HERE, "corpus", "*")) if not p.endswith(".expected.json")):
            data = open(src, "rb").read(); ext = os.path.splitext(src)[1]
            muts = [data[:rng.randrange(1, len(data))] for _ in range(5)]
            for _ in range(5):
                b = bytearray(data)
                for _ in range(max(1, len(b) // 50)): b[rng.randrange(len(b))] = rng.randrange(256)
                muts.append(bytes(b))
            for n, m in enumerate(muts):
                f = os.path.join(td, f"m{ext}"); open(f, "wb").write(m); runs += 1
                try:
                    p = subprocess.run([binary, cand, f], capture_output=True, timeout=30)
                    if p.returncode != 0:
                        crashes += 1
                        if len(examples) < 5: examples.append(f"{os.path.basename(src)} mutation {n}: exit {p.returncode}")
                except subprocess.TimeoutExpired:
                    hangs += 1
                    if len(examples) < 5: examples.append(f"{os.path.basename(src)} mutation {n}: hang")
    json.dump({"candidate": cand, "runs": runs, "crashes": crashes, "hangs": hangs, "examples": examples}, open(out, "w"), indent=1)
    print(cand, "runs", runs, "crashes", crashes, "hangs", hangs, examples)


if __name__ == "__main__":
    main()
