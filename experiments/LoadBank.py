"""Compare workspace loaders with the GCD and sum streams used for batching."""
import csv
from pathlib import Path
from statistics import median
import sys
from FuelBatch import run

ENGINES = ("base", "slide", "flip", "strict", "direct")


def summarize():
    rows = list(csv.DictReader(sys.stdin))
    out = csv.writer(sys.stdout, lineterminator="\n")
    out.writerow(["bits", *(e + "_us" for e in ENGINES),
                  *(e + "_saving_pct" for e in ENGINES[1:])])
    for bits in sorted({int(r["width"]) for r in rows}):
        times = []
        for engine in ENGINES:
            block = [r for r in rows if int(r["width"]) == bits and r["engine"] == engine]
            seeds = {r["seed"] for r in block}
            if len(seeds) != 2:
                raise ValueError("missing seed")
            for seed in seeds:
                for field in ("round", "position"):
                    if sorted(int(r[field]) for r in block if r["seed"] == seed) != list(range(5)):
                        raise ValueError("incomplete rotation")
            times.append(median(int(r["elapsed_ns"]) / int(r["records"]) / 1000 for r in block))
        out.writerow([bits, *(round(t, 3) for t in times),
                      *(round(100*(1-t/times[0]), 2) for t in times[1:])])


if __name__ == "__main__":
    if sys.argv[1] == "--summary":
        summarize()
    else:
        run(Path(sys.argv[1]), "--repeat" in sys.argv, ENGINES[1:], "--sums" in sys.argv)
