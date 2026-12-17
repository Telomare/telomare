"""Time checked sessions with both predictors in one Cabal executable."""
import os
from pathlib import Path
from statistics import median
import subprocess
import sys
from time import perf_counter_ns

root = Path(sys.argv[1])
cases = [
    ("counter", "examples/counter.surface", "1", 40000),
    ("gcd", "examples/gcd.surface", "(55,34)", 20000),
    ("sum", "examples/sumlist.surface", "[1,2,3,4,5,6,7,8]", 10000),
    ("reverse", "test/cases/ok_local_rev.surface", str(list(range(1, 65))), 2000),
    ("fib", "test/cases/ok_fib.surface", "7", 2000),
]
flags = ["--checked", "--max-work", "1000000", "--max-space", "1048576",
         "--array-bytes", "16777216"]


def run(src, variant, options):
    env = dict(os.environ, CHARGE=variant)
    with (root / "in").open("rb") as source, (root / "out").open("wb") as dest:
        start = perf_counter_ns()
        subprocess.run([root / "both", "stream", src, *options], stdin=source,
                       stdout=dest, stderr=subprocess.PIPE, env=env, check=True)
        elapsed = (perf_counter_ns() - start) / 1e6
    return elapsed, (root / "out").read_bytes()


print("program,records,base_ms,fast_ms,paired_change_pct,wins")
for name, src, value, count in cases:
    (root / "in").write_text((value + "\n") * count)
    expected = run(src, "base", [])[1]
    assert expected.count(b"\n") == count
    times = {"base": [], "fast": []}
    for i in range(-1, 10):
        for variant in (list(times) if i % 2 == 0 else list(reversed(times))):
            elapsed, out = run(src, variant, flags)
            assert out == expected
            if i >= 0:
                times[variant].append(elapsed)
    a, b = times.values()
    change = median(y / x - 1 for x, y in zip(a, b))
    print(name, count, round(median(a), 2), round(median(b), 2), round(100 * change, 1),
          sum(y < x for x, y in zip(a, b)), sep=",", flush=True)
