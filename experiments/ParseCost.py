"""Time identical discard inputs at controlled Boundary code addresses."""
import csv
from pathlib import Path
from statistics import median
import sys

from DivisionPath import batch
from GCDScaling import measure


def run(root, host):
    panel = "Host" if host else ""
    with (root / f"ParseCost{panel}Offsets.csv").open() as f:
        offsets = list(csv.DictReader(f))
    for v in ("base", "rotate"):
        rows = [r for r in offsets if r["engine"] == v]
        starts = {int(r["host_address" if host else "parse_address"],16) - int(r["offset"]) for r in rows}
        if (len(starts) != 1 or len({r["append_address"] for r in rows}) != 1
                or [r["offset"] for r in rows] != ["0","24","40"]):
            raise ValueError(rows)
    print("round,position,engine,case,tokens,chars,ns,records")
    pad = "Host" if host else "Pad"
    engines = [v + suffix for suffix in ("", pad+"0", pad+"24", pad+"40") for v in ("base", "rotate")]
    for i in range(8):
        rows, raw, _ = batch("sum", 1024, 7 + i % 2)
        small = [[str(x % 10**16 + 10**16).zfill(len(str(x))) for x in xs] for xs in rows]
        zeros = "".join("[" + ",".join(xs) + "]\n" for xs in small).encode()
        sparse = b"".join(b"[" + b" "*(len(line)-3) + b"1]\n" for line in raw.splitlines())
        if len(zeros) != len(raw) or len(sparse) != len(raw):
            raise ValueError("size mismatch")
        compact = b"".join(b"[" + b",".join(str(x).encode() for x in xs) + b"]\n"
                           for xs in [row[:8] for row in rows for _ in range(4)])
        cases = [("wide",raw,32), ("zeros",zeros,32), ("spaces",sparse,1), ("short",compact,8)]
        for label, data, count in cases[::1 if i % 2 == 0 else -1]:
            records = data.count(b"\n")
            for j, engine in enumerate(engines[i:] + engines[:i]):
                cmd = [root / engine / "check", "stream", "experiments/DivisionDiscard.surface", "--backend", "arena"]
                elapsed = measure(root, cmd, data, b"0\n"*records)
                print(i,j,engine,label,count,len(data),elapsed,records,sep=",",flush=True)


def relink(root):
    names = [v + suffix for suffix in ("", "Lib0")
             for v in ("base","rotate","baseStrict","rotateStrict")]
    print("round,position,engine,case,tokens,chars,ns,records")
    for i in range(8):
        rows, raw, expected = batch("sum",1024,9+i%2)
        for j, engine in enumerate(names[i:] + names[:i]):
            cmd = [root / engine / "check","stream","examples/sumlist.surface","--backend","arena"]
            elapsed = measure(root,cmd,raw,expected)
            print(i,j,engine,"sum1024",32,len(raw),elapsed,len(rows),sep=",",flush=True)


def library(root):
    with (root / "ParseCostLibraryOffsets.csv").open() as f:
        rows = list(csv.DictReader(f))
    names = ["base","rotate","baseStrict","rotateStrict"]
    engines = {}
    for v in names:
        group = [r for r in rows if r["engine"] == v]
        if len({(r["host"],r["parse"]) for r in group}) != 1:
            raise ValueError(group)
        for r in group:
            address = int(r["handle"],16) % 64
            engines[v,address] = v + "Lib" + r["offset"]
    print("round,position,engine,case,tokens,chars,ns,records")
    for i in range(8):
        if i == 4:
            names.reverse()
        rows, raw, expected = batch("sum",1024,9+i//4)
        pos = 0
        for k in range(4):
            address = 16*((k+i)%4)
            for j in range(4):
                v = names[(i+j+k)%4]
                engine = engines[v,address]
                cmd = [root / engine / "check","stream","examples/sumlist.surface","--backend","arena"]
                elapsed = measure(root,cmd,raw,expected)
                print(i,pos,engine,"sum1024",32,len(raw),elapsed,len(rows),sep=",",flush=True)
                pos += 1


def programs(root):
    print("round,position,engine,case,tokens,chars,ns,records")
    names = ["base", "baseStrict", "rotate", "rotateStrict"]
    for i in range(8):
        if i == 4:
            names.reverse()
        j = i % 4
        for label, path, tokens in [("sum","examples/sumlist.surface",32),
                                    ("gcd","examples/gcd.surface",2)]:
            for width in (256,1024):
                rows, raw, expected = batch(label, width, 9 + i//4)
                for k, engine in enumerate(names[j:] + names[:j]):
                    cmd = [root / engine / "check", "stream", path, "--backend", "arena"]
                    elapsed = measure(root, cmd, raw, expected)
                    print(i,k,engine,label+str(width),tokens,len(raw),elapsed,len(rows),sep=",",flush=True)


def summary():
    rows = list(csv.DictReader(sys.stdin))
    micro = "bytes" in rows[0]
    print("case,tokens,engine,ns_per_record,bytes_per_record,delta_pct,faster_rounds")
    for case,n in dict.fromkeys((r["case"],r["tokens"]) for r in rows):
        names = list(dict.fromkeys(r["engine"] for r in rows))
        if "base" not in names:
            names.remove("baseLib0")
            names.insert(0, "baseLib0")
        for engine in names:
            group = [r for r in rows if (r["case"],r["tokens"],r["engine"]) == (case,n,engine)]
            if [int(r["round"]) for r in group] != list(range(6 if micro else 8)):
                raise ValueError("incomplete panel")
            times = [int(r["ns"])/int(r.get("records",1)) for r in group]
            size = median(int(r["bytes"]) for r in group) if micro else ""
            if engine == names[0]:
                base = times
            print(case,n,engine,round(median(times),1),size,round(100*(median(times)/median(base)-1),2),
                  sum(a<b for a,b in zip(times,base)),sep=",")


if __name__ == "__main__":
    if sys.argv[1] == "--summary":
        summary()
    elif "--programs" in sys.argv:
        programs(Path(sys.argv[1]))
    elif "--library" in sys.argv:
        library(Path(sys.argv[1]))
    elif "--relink" in sys.argv:
        relink(Path(sys.argv[1]))
    else:
        run(Path(sys.argv[1]), "--host" in sys.argv)
