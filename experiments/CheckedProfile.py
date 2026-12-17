"""Separate CLI process measurements from GHC cost-centre attribution."""
import csv
import json
import re
import subprocess
import sys
from collections import defaultdict
from pathlib import Path
from decimal import Decimal

root = Path(sys.argv[1])
cases = {"counter": "1", "gcd": "(55,34)", "sumlist": "[1,2,3,4,5,6,7,8]"}
variants = ["ordinary", "checked", "pair"]
limits = ["--checked", "--max-work", "1000000", "--max-space", "1048576",
          "--array-bytes", "16777216"]
stats = root / "stats"


def run(program, variant, source, output, rts=()):
    binary = {"ordinary": "current", "checked": "current"}.get(variant, variant)
    args = [root / binary, "stream", f"examples/{program}.surface", "--backend", "arena"]
    if variant != "ordinary":
        args.extend(limits)
    with source.open("rb") as data, output.open("wb") as dest:
        subprocess.run(args + list(rts), stdin=data, stdout=dest, check=True)


def centres(file, rows, program, count):
    profile = json.loads(file.read_text())
    labels = {item["id"]: item["module"].removeprefix("Backend.Arena.") + "." + item["label"]
              for item in profile["cost_centres"]}
    wanted = {"Checked.prepare", "Planner.staging", "Core.Build.optE", "Core.Build.count",
              "Core.Build.subst", "Checked.initialize", "Prediction.loadBoundary",
              "Prediction.predict", "Prediction.dispatch", "Prediction.measure",
              "Prediction.charge", "Prediction.spend", "Prediction.vm", "Prediction.primitive",
              "Machine.dispatchWith", "GC.GC", "PROFILING.OVERHEAD_of"}
    totals = defaultdict(lambda: [0, 0, 0, 0, 0])

    def visit(node, active):
        label = labels[node["id"]]
        if label in wanted:
            active = active | {label}
            totals[label][0] += node["entries"]
            totals[label][1] += node["ticks"]
            totals[label][2] += node["alloc"]
        # Charge a sample only once per ancestor label, even under recursion.
        for key in active:
            totals[key][3] += node["ticks"]
            totals[key][4] += node["alloc"]
        for child in node["children"]:
            visit(child, active)

    visit(profile["profile"], set())
    for key, values in sorted(totals.items()):
        rows.writerow([program, count, profile["total_ticks"], key, *values])


with (root / "CheckedProfile.csv").open("w") as raw, (root / "CheckedCentres.csv").open("w") as detail:
    times = csv.writer(raw, lineterminator="\n")
    rows = csv.writer(detail, lineterminator="\n")
    times.writerow(["program", "records", "variant", "allocated_bytes",
                    *(f"rts_wall_us_{i}" for i in range(1, 10))])
    rows.writerow(["program", "records", "total_ticks", "centre", "entries", "self_ticks",
                   "self_bytes", "inclusive_ticks", "inclusive_bytes"])
    for program, record in cases.items():
        for count in [0, 1, 20000]:
            source = root / "input"
            source.write_text((record + "\n") * count)
            outputs = {v: root / (v + ".txt") for v in variants}
            rts = ["+RTS", "-t" + str(stats), "--machine-readable"]
            allocated = {}
            elapsed = defaultdict(list)
            for v in variants:
                run(program, v, source, outputs[v], rts)
                allocated[v] = int(re.search(r'"bytes allocated", "(\d+)"', stats.read_text())[1])
            expected = outputs["ordinary"].read_bytes()
            assert expected.count(b"\n") == count
            for i in range(9):
                j = i % len(variants)
                for v in variants[j:] + variants[:j]:
                    run(program, v, source, outputs[v], rts)
                    seconds = re.search(r'"total_wall_seconds", "([0-9.]+)"', stats.read_text())[1]
                    elapsed[v].append(int(Decimal(seconds) * 1000000))
                    if outputs[v].read_bytes() != expected:
                        raise ValueError((program, count, v, i))
            for v in variants:
                times.writerow([program, count, v, allocated[v], *elapsed[v]])
            raw.flush()
            if count != 1:
                prefix = root / "sample"
                run(program, "profcli", source, root / "profile.txt",
                    ["+RTS", "-pj", "-V0.0001", "-po" + str(prefix)])
                if (root / "profile.txt").read_bytes() != expected:
                    raise ValueError((program, count, "profcli"))
                centres(prefix.with_suffix(".prof"), rows, program, count)
                detail.flush()
