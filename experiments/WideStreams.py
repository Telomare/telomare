"""Time varied Euclidean chains. Called by run-wide-gcd.sh streams."""
import csv
import math
import os
from pathlib import Path
import random
import subprocess
import sys
import time

SIZES = dict(bits128=3200, bits256=1300, bits512=520, bits1024=200,
             mixed=1200, skew=4500, exact=4200, ones=900, twos=1200, small=8000)
if os.getenv("WIDE_REPEAT") == "1":
    SIZES = {k: 2 * v for k, v in SIZES.items()}
    SEEDS = (3, 4)
else:
    SEEDS = (1, 2)
ENGINES = ["base", "numeric", "guard", "unit", "digits"]


def pairs(name, seed):
    rng = random.Random(f"{name}-{seed}")

    def number(width):
        return (1 << (width - 1)) | rng.getrandbits(width - 1)

    for _ in range(SIZES[name]):
        if name.startswith("bits"):
            width = int(name[4:])
            yield number(width), number(width)
        elif name == "small":
            yield number(60), number(60)
        elif name == "mixed":
            yield number(rng.randint(32, 768)), number(rng.randint(32, 768))
        elif name == "skew":
            yield number(512), number(32)
        elif name == "exact":
            b = number(128)
            yield b * number(128), b
        else:
            # Grow backwards from a varied common factor, controlling each quotient.
            q = {"ones": 1, "twos": 2}[name]
            a, b = number(16), 0
            for _ in range(rng.randint(160, 240)):
                a, b = q * a + b, a
            yield a, b


def coverage(rows):
    positive = hits = 0
    for a, b in rows:
        while b and max(a, b) >= 1 << 63:
            if a >= b:
                positive += 1
                shift = ((a.bit_length() - 1) // 32) * 32
                if (a >> shift) < 2 * (b >> shift):
                    if a >= 2 * b:
                        raise ValueError("incorrect quotient")
                    hits += 1
            a, b = b, a % b
    return positive, hits


def run(root):
    commands = {}
    for engine in ENGINES:
        digits = engine == "digits"
        binary = root / ("base" if digits else engine) / "check"
        flags = ["--backend", "interpreter", "--model", "digits"] if digits else ["--backend", "arena"]
        commands[engine] = [binary, "stream", "examples/gcd.surface", *flags]
    out = csv.writer(sys.stdout, lineterminator="\n")
    out.writerow(["stream", "records", "seed", "wide_positive", "certified",
                  "round", "position", "engine", "elapsed_ns"])
    # Reverse both stream and engine order in the second block.
    for seed in SEEDS:
        step = 1 if seed == SEEDS[0] else -1
        order = ENGINES[::step]
        for name in list(SIZES)[::step]:
            rows = list(pairs(name, seed))
            wide, hits = coverage(rows)
            expected = "".join(f"{math.gcd(a,b)}\n" for a, b in rows).encode()
            path = root / "input"
            path.write_text("".join(f"({a},{b})\n" for a, b in rows))
            for i in range(len(order)):
                for pos, engine in enumerate(order[i:] + order[:i]):
                    with path.open("rb") as src, (root / "output").open("wb") as dst:
                        start = time.perf_counter_ns()
                        subprocess.run(commands[engine], stdin=src, stdout=dst, check=True)
                        elapsed = time.perf_counter_ns() - start
                    if (root / "output").read_bytes() != expected:
                        raise ValueError((name, seed, engine, "wrong GCD output"))
                    out.writerow([name, len(rows), seed, wide, hits, i, pos, engine, elapsed])
                sys.stdout.flush()


def summarize(src):
    from statistics import median
    rows = list(csv.DictReader(src))
    if len(rows) != len(SIZES) * 2 * len(ENGINES)**2:
        raise ValueError("incomplete run")
    seeds = sorted({r["seed"] for r in rows})
    if len(seeds) != 2:
        raise ValueError("expected two seeds")
    out = csv.writer(sys.stdout, lineterminator="\n")
    out.writerow(["stream", "hit_pct", *(e + "_ms" for e in ENGINES),
                  "unit_saving_pct", "unit_wins", "unit_vs_numeric_wins",
                  "first_saving_pct", "second_saving_pct"])
    for name in SIZES:
        times = {e: [] for e in ENGINES}
        hits = wide = 0
        for seed in seeds:
            block = [r for r in rows if r["stream"] == name and r["seed"] == seed]
            hits += int(block[0]["certified"])
            wide += int(block[0]["wide_positive"])
            for engine in ENGINES:
                samples = sorted((int(r["round"]), int(r["position"]), int(r["elapsed_ns"]))
                                 for r in block if r["engine"] == engine)
                for col in (0, 1):
                    if sorted(s[col] for s in samples) != list(range(len(ENGINES))):
                        raise ValueError((name, seed, engine, "invalid rotation"))
                times[engine].extend(s[2] for s in samples)

        def wins(other):
            return sum(u < b for u, b in zip(times["unit"], times[other]))

        def saving(part):
            return round(100 * (1 - median(times["unit"][part]) / median(times["base"][part])), 2)

        out.writerow([name, round(100 * hits / wide, 2) if wide else "",
                      *(round(median(times[e]) / 1e6, 3) for e in ENGINES),
                      saving(slice(None)), wins("base"), wins("numeric"),
                      saving(slice(5)), saving(slice(5, None))])


if __name__ == "__main__":
    if sys.argv[1] == "--summary":
        summarize(sys.stdin)
    else:
        run(Path(sys.argv[1]))
