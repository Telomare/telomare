"""Compare stream delivery modes in one executable per backend and layout."""
import csv
import os
from pathlib import Path
import re
from statistics import median
import subprocess
import sys

from DivisionPath import batch
from GCDScaling import measure


def inputs(label,seed):
    if label == "counter":
        n = 25000
        return "examples/counter.surface", b"1\n"*n, "".join(f"{i}\n" for i in range(1,n+1)).encode()
    if label == "utf8":
        return "experiments/DivisionDiscard.surface", ('"' + "é中🍐"*220 + '"\r\n').encode()*750, b"0\n"*750
    name = "gcd" if label.startswith("gcd") else "sum"
    bits = 256 if label.endswith("256") else 1024
    rows,raw,expected = batch(name,bits,seed)
    if label == "discard":
        return "experiments/DivisionDiscard.surface",raw,b"0\n"*len(rows)
    return ("examples/gcd.surface" if name == "gcd" else "examples/sumlist.surface"),raw,expected


def time_readers(root,layouts,standalone):
    print("program,backend,layout,round,position,reader,records,bytes,ns")
    labels = ["sum1024","gcd1024"] if layouts else ["discard","sum256","sum1024","gcd256","gcd1024","counter","utf8"]
    for i in range(6):
        modes = ["char","chunk"] if standalone else ["char","chunk","memory"]
        if i >= 3:
            modes.reverse()
        j = (i%3)%len(modes)
        for label in labels[::1 if i%2 == 0 else -1]:
            path,raw,expected = inputs(label,11+i//3)
            for layout in ([0,16,32,48] if layouts else ["default"]):
                for backend in (["base","rotate"] if i%2==0 else ["rotate","base"]):
                    if standalone and backend == "rotate":
                        continue
                    folder = backend+"Reader"
                    binary = root / (folder+f"Lib{layout}") / "check" if layouts else root / folder / "newlang"
                    for k,mode in enumerate(modes[j:]+modes[:j]):
                        if standalone:
                            binary = root / ("readerOriginal" if mode == "char" else "readerBuffered") / "newlang"
                        os.environ["ARENA_READER"] = mode
                        elapsed = measure(root,[binary,"stream",path,"--backend","arena"],raw,expected)
                        print(label,backend,layout,i,k,mode,expected.count(b"\n"),len(raw),elapsed,sep=",",flush=True)


def summarize():
    rows = list(csv.DictReader(sys.stdin))
    print("program,backend,layout,char_us,chunk_us,memory_us,chunk_saving_pct,chunk_wins")
    def key(r):
        return r["program"],r["backend"],r["layout"]
    for group in dict.fromkeys(map(key,rows)):
        def series(mode):
            batch_rows = [r for r in rows if key(r)==group and r["reader"]==mode]
            if [int(r["round"]) for r in batch_rows] != list(range(6)):
                raise ValueError(group)
            return [int(r["ns"])/int(r["records"])/1000 for r in batch_rows]
        orig,chunk = map(series,("char","chunk"))
        mem = round(median(series("memory")),3) if any(r["reader"]=="memory" for r in rows) else ""
        print(*group,*(round(median(t),3) for t in (orig,chunk)),mem,
              round(100*(1-median(chunk)/median(orig)),2),sum(x<y for x,y in zip(chunk,orig)),sep=",")


def residency(root):
    print("reader,input_bytes,allocated_bytes,max_residency_bytes")
    for mode in ("char","chunk","memory"):
        for size in (1,8,32):
            # Many records, each safely within the byte and cell limits.
            raw = (b"["+b" "*8188+b"1]\n")*(128*size)
            src = root/"in"
            src.write_bytes(raw)
            with src.open("rb") as inp:
                p = subprocess.run([root/"baseReader/newlang","stream","experiments/DivisionDiscard.surface",
                                    "--backend","arena","+RTS","-s"],env=dict(os.environ,ARENA_READER=mode),
                                   stdin=inp,capture_output=True,check=True)
            if p.stdout != b"0\n"*(128*size):
                raise ValueError(mode)
            def number(label):
                return int(re.search(rb"([\d,]+) bytes "+label,p.stderr)[1].replace(b",",b""))
            print(mode,len(raw),number(b"allocated"),number(b"maximum residency"),sep=",")


def rejected(root):
    print("reader,rejected_mib,allocated_bytes,max_residency_bytes")
    for size in (1,8,32):
        src = root/"in"
        with src.open("wb") as stream:
            stream.write(b"1\n")
            for _ in range(size):
                stream.write(b"9"*(1<<20))
            stream.write(b"\r\n2\n")
        for name in ("Original","Buffered"):
            with src.open("rb") as inp:
                p = subprocess.run([root/("reader"+name)/"newlang","stream","examples/counter.surface",
                                    "--backend","arena","--input-bytes","4","+RTS","-s"],
                                   stdin=inp,capture_output=True,timeout=15)
            if (p.returncode != 1 or p.stdout != b"1\n3\n" or
                    p.stderr.splitlines()[0] != b"arena refused line 2 (InputLimit)"):
                raise ValueError((name,size,p.stdout,p.stderr))
            def number(label):
                return int(re.search(rb"([\d,]+) bytes "+label,p.stderr)[1].replace(b",",b""))
            print(name,size,number(b"allocated"),number(b"maximum residency"),sep=",")


if __name__ == "__main__":
    if sys.argv[1] == "--summary":
        summarize()
    elif "--residency" in sys.argv:
        residency(Path(sys.argv[1]))
    elif "--rejected" in sys.argv:
        rejected(Path(sys.argv[1]))
    else:
        time_readers(Path(sys.argv[1]),"--layouts" in sys.argv,"--standalone" in sys.argv)
