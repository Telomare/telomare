"""Measure consecutive wide division reuse and check every hit."""
from ast import literal_eval
from math import gcd
from pathlib import Path
import re
import subprocess
import sys

from FuelBatch import run, summarize
from GCDScaling import WIDTHS, measure
from WideStreams import pairs


def opportunities(a, b):
    total = possible = 0
    ready = False
    while min(a, b) >= 1 << 63:
        total += 1
        possible += ready
        ready = a >= b
        a, b = b, a % b
    return total, possible


def coverage(root):
    print("stream,cells,records,eligible,possible,hits,hit_pct")
    for name in [*(f"bits{w}" for w in WIDTHS), "mixed", "skew", "exact", "small"]:
        rows = list(pairs(name, 3))
        raw = "".join(f"({a},{b})\n" for a, b in rows).encode()
        expected = "".join(f"{gcd(a,b)}\n" for a, b in rows).encode()
        limits = [opportunities(*row) for row in rows]
        for cells in (65536, 256):
            previous = None
            for engine in ("rotate", "copy"):
                cmd = [root / engine / "probe/check", "stream", "examples/gcd.surface",
                       "--backend", "arena", "--cells", str(cells)]
                proc = subprocess.run(cmd, input=raw, capture_output=True)
                if proc.returncode or proc.stdout != expected:
                    raise ValueError((cmd, proc.stderr[-300:]))
                counts = [literal_eval(line) for line in proc.stderr.decode().splitlines()]
                for (e, h), (n, p) in zip(counts, limits, strict=True):
                    if e != n or not 0 <= h <= p:
                        raise ValueError((name, cells, e, h, n, p))
                if previous is not None and counts != previous:
                    raise ValueError("different hit counts")
                previous = counts
            eligible, hits = map(sum, zip(*counts))
            print(name, cells, len(rows), eligible, sum(p for _, p in limits), hits,
                  round(100*hits/eligible, 2) if eligible else "", sep=",", flush=True)


def allocated(root):
    print("stream,records,base_bytes,cold_bytes,copy_bytes,rotate_bytes")
    for name in ["small", *(f"bits{w}" for w in WIDTHS), "exact", "skew"]:
        rows = list(pairs(name, 3))
        raw = "".join(f"({a},{b})\n" for a, b in rows).encode()
        expected = "".join(f"{gcd(a,b)}\n" for a, b in rows).encode()
        costs = []
        for engine in ("base", "cold", "copy", "rotate"):
            cmd = [root / engine / "check", "stream", "examples/gcd.surface",
                   "--backend", "arena", "+RTS", "-s"]
            proc = subprocess.run(cmd, input=raw, capture_output=True, check=True)
            match = re.search(rb"([\d,]+) bytes allocated in the heap", proc.stderr)
            if proc.stdout != expected or not match:
                raise ValueError(cmd)
            costs.append(round(int(match[1].replace(b",", b"")) / len(rows)))
        print(name, len(rows), *costs, sep=",")


def exact(root):
    print("width,records,seed,round,position,engine,elapsed_ns")
    engines = ["base", "cold", "rotate"]
    for seed in (3, 4):
        rows = list(pairs("exact", seed)) * 4
        raw = "".join(f"({a},{b})\n" for a, b in rows).encode()
        expected = "".join(f"{b}\n" for _, b in rows).encode()
        for i in range(6):
            j = i % 3
            for pos, engine in enumerate(engines[j:] + engines[:j]):
                cmd = [root / engine / "check", "stream", "examples/gcd.surface", "--backend", "arena"]
                print(256, len(rows), seed, i, pos, engine, measure(root, cmd, raw, expected), sep=",")
        engines.reverse()


if __name__ == "__main__":
    candidates = ("cold" if "--cold" in sys.argv else "copy", "rotate")
    if "--summary" in sys.argv:
        summarize(candidates)
    elif "--coverage" in sys.argv:
        coverage(Path(sys.argv[1]))
    elif "--allocated" in sys.argv:
        allocated(Path(sys.argv[1]))
    elif "--exact" in sys.argv:
        exact(Path(sys.argv[1]))
    else:
        run(Path(sys.argv[1]), "--repeat" in sys.argv, candidates, "--sums" in sys.argv)
