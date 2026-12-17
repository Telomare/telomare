"""Compare the arena and digits interpreter on the integrated CLI."""
import sys
from pathlib import Path

from BufferedRotation import workload
from GCDScaling import measure

root = Path(sys.argv[1])
exe = sys.argv[2]
print("program,records,round,engine,elapsed_ns")
cases = ["small", "gcd128", "gcd256", "gcd512", "gcd1024", "exact",
         "sum256", "sum1024", "mixed", "product", "discard"]
for seed in (15, 16):
    for name in cases:
        path, raw, expected = workload(name, seed)
        for i in range(4):
            for engine in (["arena", "digits"] if i % 2 == 0 else ["digits", "arena"]):
                opts = ["--backend", "arena"] if engine == "arena" else ["--backend", "interpreter", "--model", "digits"]
                elapsed = measure(root, [exe, "stream", path, *opts], raw, expected)
                print(name, raw.count(b"\n"), (seed-15)*4+i, engine, elapsed, sep=",", flush=True)
    cases.reverse()
