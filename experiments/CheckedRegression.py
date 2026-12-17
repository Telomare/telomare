"""Compare the final-pair shortcut with address-matched and single-binary controls."""
import csv
import os
import random
import re
import resource
import subprocess
import time
import sys
from decimal import Decimal
from pathlib import Path

root = Path(sys.argv[1])
fixtures = {"counter": "1", "gcd": "(55,34)", "sumlist": "[1,2,3,4,5,6,7,8]"}
rng = random.Random(336)
args = ["--backend", "arena", "--checked", "--max-work", "1000000", "--max-space",
        "1048576", "--array-bytes", "16777216"]
stats = root / "stats"
dest = root / "output"


def measure(binary, mode, program, source):
    cmd = [root / binary, "stream", f"examples/{program}.surface", *args]
    # Cabal executables have RTS flags disabled. Measure complete child
    # processes for this panel without changing the package build flags.
    if binary.endswith("Cabal"):
        with source.open("rb") as stdin, dest.open("wb") as stdout:
            before = resource.getrusage(resource.RUSAGE_CHILDREN)
            start = time.perf_counter_ns()
            subprocess.run(cmd, stdin=stdin, stdout=stdout, check=True)
            wall = (time.perf_counter_ns() - start) // 1000
            after = resource.getrusage(resource.RUSAGE_CHILDREN)
            cpu = after.ru_utime - before.ru_utime + after.ru_stime - before.ru_stime
            return round(cpu * 1000000), wall, ""
    cmd += ["+RTS", "-t" + str(stats), "--machine-readable"]
    with source.open("rb") as stdin, dest.open("wb") as stdout:
        subprocess.run(cmd, stdin=stdin, stdout=stdout, check=True,
                       env=dict(os.environ, CHECKED_PLAN=mode))
    data = dict(re.findall(r'\("([^"]+)", "([^"]+)"\)', stats.read_text()))
    cpu, wall = [int(Decimal(data[f"total_{key}_seconds"]) * 1000000)
                 for key in ("cpu", "wall")]
    return cpu, wall, int(data["allocated_bytes"])


def panel(name, records, jobs, rounds):
    # Each group is adjacent in time. Rotate first position and shuffle groups.
    for i in range(rounds + 1):
        rng.shuffle(jobs)
        for program, offset, variants in jobs:
            key = f"{program}-{records}"
            source = root / (key + ".in")
            expected = root / (key + ".expected")
            if not source.exists():
                source.write_text((fixtures[program] + "\n") * records)
                measure("base", "base", program, source)
                output = dest.read_bytes()
                if output.count(b"\n") != records:
                    raise ValueError(key)
                expected.write_bytes(output)
            j = i % len(variants)
            for pos, v in enumerate(variants[j:] + variants[:j]):
                binary = "both" if name == "same" else v + str(offset)
                mode = "pair" if v == "pair" else "base"
                sample = measure(binary, mode, program, source)
                if dest.read_bytes() != expected.read_bytes():
                    raise ValueError((key, binary, mode))
                if i:
                    writer.writerow([name, program, records, offset, i, pos, v, *sample])
        stream.flush()


with (root / "CheckedRegression.csv").open("w") as stream:
    writer = csv.writer(stream, lineterminator="\n")
    writer.writerow(["panel", "program", "records", "offset", "round", "position",
                     "variant", "cpu_us", "wall_us", "allocated_bytes"])
    streams = ["counter", "gcd"]
    panel("original", 20000, [(p, "", ["base", "pair"]) for p in streams], 12)
    panel("layout", 20000, [(p, n, ["base", "aligned", "pair"])
                             for p in streams for n in (0, 16, 32, 48)], 9)
    panel("same", 0, [(p, "", ["base", "pair"]) for p in fixtures], 12)
    panel("same", 100000, [(p, "", ["base", "pair"]) for p in streams], 12)
    rng.seed(337)
    panel("cabal", 100000, [(p, "Cabal", ["base", "pair"]) for p in streams], 12)
    panel("cabal", 0, [("sumlist", "Cabal", ["base", "pair"])], 12)
