"""Compare division rotation against the integrated buffered CLI."""
import csv
from math import gcd
from pathlib import Path
from statistics import median
import sys

from DivisionPath import batch
from GCDScaling import measure
from Reader import inputs
from WideStreams import pairs


def workload(name, seed):
    if name in ("small", "exact", "skew"):
        rows = list(pairs(name, seed)) * (2 if name == "small" else 4)
        raw = "".join(f"({a},{b})\n" for a,b in rows).encode()
        expected = "".join(f"{gcd(a,b)}\n" for a,b in rows).encode()
        return "examples/gcd.surface", raw, expected
    if name in ("product", "mixed"):
        _,raw,expected = batch(name,1024,seed)
        return f"experiments/Division{name.title()}.surface",raw,expected
    if name in ("gcd128","gcd512"):
        _,raw,expected = batch("gcd",int(name[3:]),seed)
        return "examples/gcd.surface",raw,expected
    return inputs("gcd1024" if name == "tight" else name,seed)


def run(root):
    print("case,layout,seed,round,position,engine,records,ns")
    default = ["small","gcd128","gcd256","gcd512","gcd1024","tight","exact","skew",
               "sum256","sum1024","product","mixed","counter","discard"]
    controls = ["gcd1024","sum1024","mixed","exact"]
    for i in range(8):
        seed = 13 + i//4
        for name in default[::1 if i%2 == 0 else -1]:
            path,raw,expected = workload(name,seed)
            flags = ["--cells","256"] if name == "tight" else []
            offsets = [0,16,32,48] if name in controls else []
            for layout in ["default",*offsets[i%4:],*offsets[:i%4]]:
                for j,engine in enumerate(("base","rotate") if i%2 == 0 else ("rotate","base")):
                    binary = (root/engine/"newlang" if layout=="default" else
                              root/f"{engine}Lib{layout}"/"check")
                    elapsed = measure(root,[binary,"stream",path,"--backend","arena",*flags],raw,expected)
                    print(name,layout,seed,i,j,engine,expected.count(b"\n"),elapsed,sep=",",flush=True)


def summarize():
    rows = list(csv.DictReader(sys.stdin))
    print("case,layout,base_us,rotate_us,saving_pct,wins")
    for name,layout in dict.fromkeys((r["case"],r["layout"]) for r in rows):
        def series(engine):
            group = [r for r in rows if (r["case"],r["layout"],r["engine"]) == (name,layout,engine)]
            if [int(r["round"]) for r in group] != list(range(8)):
                raise ValueError((name,layout,engine))
            return [int(r["ns"])/int(r["records"])/1000 for r in group]
        a,b = map(series,("base","rotate"))
        print(name,layout,round(median(a),3),round(median(b),3),
              round(100*(1-median(b)/median(a)),2),sum(x<y for x,y in zip(b,a)),sep=",")


if __name__ == "__main__":
    if sys.argv[1] == "--summary":
        summarize()
    else:
        run(Path(sys.argv[1]))
