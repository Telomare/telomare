"""Width profiles and a bounded GCD fuel control for run-gcd-scaling.sh."""
from collections import Counter
import csv
import json
from math import gcd
from pathlib import Path
import subprocess
import sys
import time

from WideStreams import pairs

WIDTHS = (128, 256, 512, 1024)


def inputs(width, seed, copies):
    rows = list(pairs(f"bits{width}", seed)) * copies
    raw = "".join(f"({a},{b})\n" for a, b in rows).encode()
    expected = "".join(f"{gcd(a,b)}\n" for a, b in rows).encode()
    return rows, raw, expected


def measure(root, cmd, raw, expected):
    src, dst = root / "in", root / "out"
    src.write_bytes(raw)
    with src.open("rb") as inp, dst.open("wb") as out:
        start = time.perf_counter_ns()
        subprocess.run(cmd, check=True, stdin=inp, stdout=out)
        elapsed = time.perf_counter_ns() - start
    if dst.read_bytes() != expected:
        raise ValueError(f"wrong result from {cmd}")
    return elapsed


def compare(root):
    out = csv.writer(sys.stdout, lineterminator="\n")
    out.writerow(["width", "records", "seed", "round", "position", "engine", "elapsed_ns"])
    engines = ["base", "capped", "digits"]
    for seed in (3, 4):
        for width in (WIDTHS if seed == 3 else reversed(WIDTHS)):
            rows, raw, expected = inputs(width, seed, 2)
            for i in range(6):
                for pos, name in enumerate(engines[i % 3:] + engines[:i % 3]):
                    digits = name == "digits"
                    binary = root / ("base" if digits else name) / "check"
                    flags = ["--backend", "interpreter", "--model", "digits"] if digits else ["--backend", "arena"]
                    cmd = [binary, "stream", "examples/gcd.surface", *flags]
                    elapsed = measure(root, cmd, raw, expected)
                    out.writerow([width, len(rows), seed, i, pos, name, elapsed])
                sys.stdout.flush()
        engines.reverse()


def steps(row):
    a, b = row
    n = 0
    while b:
        a, b = b, a % b
        n += 1
    return n


def phase(stack):
    if "collect" in stack:
        return "collection"
    if "dispatchWith" not in stack:
        return "boundary"
    if "wideTail" in stack:
        return "tail_install" if "installCell" in stack else "tail"
    if "primitive" in stack:
        if "installCell" in stack:
            return "result_install" if "saveBank" in stack else "pair_install"
        for op in ("divide", "loadBank", "saveBank"):
            if op in stack:
                return op
        return "primitive"
    if "installCell" in stack:
        return "other_install"
    return "dispatch"


def classify(data):
    labels = {c["id"]: c["label"] for c in data["cost_centres"]}
    ticks, entries = Counter(), Counter()

    def visit(node, parent):
        name = labels[node["id"]]
        stack = parent + (name,)
        if "record" in stack:
            group = phase(stack)
            ticks[group] += node["ticks"]
            if name in ("installCell", "wideTail", "divide", "loadBank", "saveBank", "compute"):
                entries[group, name] += node["entries"]
        for child in node["children"]:
            visit(child, stack)

    visit(data["profile"], ())
    return ticks, entries


def profile(root):
    out = csv.writer(sys.stdout, lineterminator="\n")
    out.writerow(["bits", "records", "phase", "ticks", "pct_record", "call", "calls_per_record"])
    with (root / "cases").open("w") as cases:
        for width in WIDTHS:
            rows, raw, expected = inputs(width, 3, 1)
            n = len(rows)
            print(width, *sorted(rows, key=steps)[n // 2], file=cases)
            cmd = [root / "app", "stream", "examples/gcd.surface", "--backend", "arena",
                   "+RTS", "-pj", "-i0.0001", f"-po{root / str(width)}", "-RTS"]
            measure(root, cmd, raw, expected)
            data = json.loads((root / f"{width}.prof").read_text())
            ticks, calls = classify(data)
            count = sum(map(steps, rows))
            if calls["dispatch", "compute"] != count:
                raise ValueError("unexpected Euclidean step count")
            for group in sorted(ticks):
                op = dict(tail="wideTail", dispatch="compute").get(group, group)
                if group.endswith("_install"):
                    op = "installCell"
                calls_here = calls[group, op]
                out.writerow([width, n, group, ticks[group], round(100*ticks[group]/sum(ticks.values()), 2),
                              op if calls_here else "", calls_here/n if calls_here else ""])


def summarize(root):
    from statistics import median

    def table(name):
        with (root / name).open() as src:
            return list(csv.DictReader(src))

    profiles = [table(f"GCDScaling{suffix}.csv") for suffix in ("", "Capped")]
    batches = table("GCDFuelCLI.csv")
    with (root / "GCDPrepared.csv").open("w") as dst:
        for variant in ("base", "capped"):
            with (root / f"{variant}.csv").open() as src:
                header = next(src)
                if variant == "base":
                    dst.write("variant," + header)
                for line in src:
                    dst.write(variant + "," + line)

    prepared = table("GCDPrepared.csv")
    with (root / "GCDFuelSummary.csv").open("w") as dst:
        out = csv.writer(dst, lineterminator="\n")
        out.writerow(["bits", "steps_per_record", "fuel_limbs_per_record",
                      "base_us", "capped_us", "digits_us", "saving_pct", "wins"])
        for width in WIDTHS:
            w = str(width)
            calls = [{r["phase"]: float(r["calls_per_record"]) for r in profile
                      if r["bits"] == w and r["calls_per_record"]} for profile in profiles]
            n = calls[0]["dispatch"]
            removed = calls[0]["tail_install"] - calls[1]["tail_install"]
            if (abs(removed - n * (width // 64)) > 1e-6 or
                    abs(calls[0]["tail"] - calls[1]["tail"] - n) > 1e-6 or
                    any(calls[0][op] != calls[1][op] for op in
                        ("dispatch", "loadBank", "saveBank", "divide", "result_install"))):
                raise ValueError(f"unexpected profile counts at {width}")
            base, cap = [r for r in prepared if r["program"] == w]
            rows = sorted(pairs(f"bits{width}", 3), key=steps)
            delta = int(base["dispatch_limbs"]) - int(cap["dispatch_limbs"])
            if (delta != steps(rows[len(rows)//2]) * (width // 64) or
                    any(base[k] != cap[k] for k in ("instructions", "dispatch_pairs"))):
                raise ValueError(f"unexpected prepared counts at {width}")
            samples = []
            for name in ("base", "capped", "digits"):
                block = {(int(r["seed"]), int(r["round"])): int(r["elapsed_ns"])/int(r["records"])/1000
                         for r in batches if r["width"] == w and r["engine"] == name}
                samples.append([block[seed, i] for seed in (3, 4) for i in range(6)])
            a, b, c = map(median, samples)
            wins = sum(y < x for x, y in zip(*samples[:2]))
            out.writerow([width, n, round(removed, 6), round(a, 3), round(b, 3), round(c, 3),
                          round(100*(1-b/a), 2), wins])
    print((root / "GCDFuelSummary.csv").read_text(), end="")


if __name__ == "__main__":
    mode, directory = sys.argv[1:]
    if mode == "compare":
        compare(Path(directory))
    elif mode == "profile":
        profile(Path(directory))
    elif mode == "summarize":
        summarize(Path(directory))
    else:
        raise ValueError(mode)
