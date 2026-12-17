"""Test the dispatch split on whole programs and summarize both panels."""
import csv
import math
from pathlib import Path
import random
from statistics import median
import sys

from GCDScaling import inputs, measure


def batch(name, bits, seed):
    if name == "gcd":
        return inputs(bits, seed, 2)
    rng = random.Random(f"{name}-{bits}-{seed}")
    n = 8 if name == "product" else 32
    size = (600 if bits == 256 else 150) * (2 if name == "product" else 1)
    rows = [[(1 << (bits-1)) | rng.getrandbits(bits-1) for _ in range(n)] for _ in range(size)]
    result = {"sum": sum, "product": math.prod, "mixed": lambda xs: sum(x*x for x in xs)}[name]
    raw = "".join("[" + ",".join(map(str, row)) + "]\n" for row in rows).encode()
    expected = "".join(f"{result(row)}\n" for row in rows).encode()
    return rows, raw, expected


def run(root, discard, workspace):
    print("round,position,engine,program,bits,ns,records")
    cases = [(name, path, bits) for bits in (256, 1024) for name, path in [
        ("sum", "examples/sumlist.surface"), ("product", "experiments/DivisionProduct.surface"),
        ("mixed", "experiments/DivisionMixed.surface"), ("gcd", "examples/gcd.surface")]]
    if discard:
        cases = [(name, "experiments/DivisionDiscard.surface", bits)
                 for name, _, bits in cases if name in ("sum", "mixed")]
    names = ["base", "rotate", "work" if workspace else "split"]
    for offset, seed in [(0, 7), (6, 8)]:
        for name, path, bits in cases:
            rows, raw, expected = batch(name, bits, seed)
            if discard:
                expected = b"0\n" * len(rows)
            for i in range(6):
                for j in range(3):
                    engine = names[(i+j) % 3]
                    cmd = [root / engine / "check", "stream", path, "--backend", "arena"]
                    elapsed = measure(root, cmd, raw, expected)
                    print(offset+i, j, engine, name, bits, elapsed, len(rows), sep=",", flush=True)
        cases.reverse()
        names.reverse()


def summarize():
    data = list(csv.DictReader(sys.stdin))
    names = list(dict.fromkeys(row["engine"] for row in data))
    count = 6 if "bytes" in data[0] else 12
    print("program,bits,engine,median_ns,median_bytes,delta_pct,faster_rounds")
    for name, bits in dict.fromkeys((r["program"], r["bits"]) for r in data):
        for engine in names:
            rows = [r for r in data if (r["program"], r["bits"], r["engine"]) == (name,bits,engine)]
            if [int(r["round"]) for r in rows] != list(range(count)):
                raise ValueError("incomplete panel")
            times = [int(r["ns"])/int(r.get("records", 1)) for r in rows]
            size = median(int(r["bytes"]) for r in rows) if "bytes" in rows[0] else ""
            if engine in ("base", "plain"):
                base = times
            print(name, bits, engine, round(median(times), 1), size,
                  round(100*(median(times)/median(base)-1), 2),
                  sum(x < y for x, y in zip(times, base)), sep=",")


if __name__ == "__main__":
    if sys.argv[1] == "--summary":
        summarize()
    else:
        run(Path(sys.argv[1]), "--discard" in sys.argv, "--workspace" in sys.argv)
