"""Compare temporary arena builds on numeric workloads."""
import csv
import random
from math import gcd
from pathlib import Path
from statistics import median
import sys
from GCDScaling import WIDTHS, inputs, measure
from WideStreams import pairs


def run(root, repeat=False, candidates=("exact", "bounded"), sums=False):
    out = csv.writer(sys.stdout, lineterminator="\n")
    out.writerow(["width", "records", "seed", "round", "position", "engine", "elapsed_ns"])
    engines = ["base", *candidates]
    counts = {60: 2500, 128: 1200, 256: 700, 512: 350, 1024: 150}
    widths = (60, *WIDTHS) if repeat or sums else WIDTHS
    program = "examples/sumlist.surface" if sums else "examples/gcd.surface"
    for seed in ((5, 6) if repeat else (3, 4)):
        for width in (widths if seed % 2 else reversed(widths)):
            if sums:
                rng = random.Random(f"sum-{width}-{seed}")
                rows = [[(1 << (width-1)) | rng.getrandbits(width-1) for _ in range(32)]
                        for _ in range(counts[width])]
                raw = "".join("[" + ",".join(map(str, row)) + "]\n" for row in rows).encode()
                expected = "".join(f"{sum(row)}\n" for row in rows).encode()
            elif width == 60:
                rows = list(pairs("small", seed)) * 2
                raw = "".join(f"({a},{b})\n" for a, b in rows).encode()
                expected = "".join(f"{gcd(a,b)}\n" for a, b in rows).encode()
            else:
                rows, raw, expected = inputs(width, seed, 2)
            for i in range(6 if len(engines) == 3 else len(engines)):
                offset = i % len(engines)
                for pos, name in enumerate(engines[offset:] + engines[:offset]):
                    cmd = [root / name / "check", "stream", program, "--backend", "arena"]
                    elapsed = measure(root, cmd, raw, expected)
                    out.writerow([width, len(rows), seed, i, pos, name, elapsed])
                sys.stdout.flush()
        engines.reverse()


def summarize(candidates=("exact", "bounded")):
    rows = list(csv.DictReader(sys.stdin))
    first, second = candidates
    print(f"bits,base_us,{first}_us,{second}_us,{first}_saving_pct,{second}_saving_pct,{first}_wins,{second}_wins")
    seeds = sorted({int(r["seed"]) for r in rows})
    for width in sorted({int(r["width"]) for r in rows}):
        def series(engine):
            times = {(int(r["seed"]), int(r["round"])): int(r["elapsed_ns"])/1000/int(r["records"])
                     for r in rows if int(r["width"]) == width and r["engine"] == engine}
            return [times[s, i] for s in seeds for i in range(6)]
        base, left, right = map(series, ("base", *candidates))
        a, b, c = map(median, (base, left, right))
        print(width, *(round(t, 3) for t in (a, b, c)), round(100*(1-b/a), 2),
              round(100*(1-c/a), 2), *(sum(x < y for x, y in zip(values, base))
                                      for values in (left, right)), sep=",")


def control(root):
    from collections import Counter

    def outcomes(name):
        path = root / name / "FuelBatchChecks.results"
        return path.read_text().splitlines()

    def status(line):
        result = line.split(",", 3)[2]
        return result if result.startswith("Left") else "Right"

    changes = Counter()
    for old, new in zip(outcomes("base"), outcomes("capped"), strict=True):
        mode = "unbounded" if ",Nothing," in old else "bounded"
        changes[mode, status(old), status(new), old == new] += 1
    print("dispatch,base,capped,identical,cases")
    for keys, count in sorted(changes.items()):
        print(*keys, count, sep=",")


if __name__ == "__main__":
    variants = ("multi", "long") if "--results" in sys.argv else ("exact", "bounded")
    if "--keep" in sys.argv:
        variants = ("multi", "keep")
    if sys.argv[1] == "--summary":
        summarize(variants)
    elif sys.argv[1] == "--control":
        control(Path(sys.argv[2]))
    else:
        run(Path(sys.argv[1]), "--repeat" in sys.argv, variants, "--sums" in sys.argv)
