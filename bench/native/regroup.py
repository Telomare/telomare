"""Compare source schedules for the same ordered reduction."""

from ast import literal_eval
from contextlib import ExitStack
import os
from pathlib import Path
import re
from statistics import median
import subprocess
from tempfile import TemporaryDirectory
from time import perf_counter_ns


def build(directory):
    cli = os.getenv("TELOMARE")
    if not cli:
        subprocess.run(["cabal", "build", "exe:telomare"], check=True)
        cli = subprocess.check_output(["cabal", "list-bin", "exe:telomare"], text=True).strip()
    source = Path(__file__).with_name("Regroup.tel").read_text()
    prefix, automatic = source.rsplit("  in ", 1)
    variants = {
        "Direct": "  in (s,foldMapWith listOps affine f xs)\n",
        "Automatic": "  in " + automatic,
        "Mapped": "  in (s,fold affine (map f xs))\n",
        "Prefix": """      left = map f [1,2,3,4]
      right = mapFold affine f [5,6,7,8]
  in (s,foldr (combine affine) right left)
""",
        "Split": """      half a b c d = mapFold affine f [a,b,c,d]
  in (s,combine affine (half 1 2 3 4) (half 5 6 7 8))
""",
    }
    for name, body in variants.items():
        path = directory / (name + ".tel")
        path.write_text(prefix + body)
        options = [path, "--store", directory / "store"]
        subprocess.run([cli, "build", *options, "-o", directory], check=True)
        subprocess.run([cli, "compile", *options, "--emit", "native-span",
                        "-o", directory / (name + ".span")], check=True)
    return [directory / name for name in variants]


def answer(base, n):
    value = 0
    for digit in range(1, 9):
        value = value * base + digit + n
    return f"({base**8}, {value})\n".encode()


def check(path, base, n, jobs, budget):
    args = ["--state", str(base), "--jobs", str(jobs)]
    data = f"{n}\n".encode()

    def forecast(ext):
        return literal_eval(subprocess.check_output(
            [path.with_suffix(ext), *args], input=data).decode())

    cost = forecast(".cost")
    span = forecast(".span")
    command = [path.with_suffix(".step"), *args, "--instructions", str(budget)]
    run = subprocess.run(command + ["--parallel-stats"], input=data,
                         capture_output=True, check=True)
    stats = dict(re.findall(rb"(\w+)=(\d+)", run.stderr))
    if run.stdout != answer(base, n) or int(stats[b"debits"]) != cost[0] or span[0] != cost[0]:
        raise RuntimeError((path, cost, span, run))
    print(path.name, "cost", cost, "span", span[1], "depth", span[3],
          "sample retries", int(stats[b"retries"]))
    return command, (cost, span)


def schedules(paths, base, n, jobs, budget):
    runs = {path: check(path, base, n, jobs, budget) for path in paths}
    forecasts = {path.name: report for path, (_, report) in runs.items()}
    if forecasts["Automatic"] != forecasts["Split"] or forecasts["Automatic"] == forecasts["Direct"]:
        raise RuntimeError(("expected the explicit split schedule", forecasts))
    return {path: command for path, (command, _) in runs.items()}


def sample(commands, paths, n):
    data = f"{n}\n".encode()
    expected = answer(10, n)
    times = {path: [] for path in paths}
    with ExitStack() as stack:
        streams = {}
        for path, command in commands.items():
            streams[path] = stack.enter_context(subprocess.Popen(
                command, stdin=subprocess.PIPE, stdout=subprocess.PIPE))
        for turn in range(18):
            for path in paths:
                proc = streams[path]
                start = perf_counter_ns()
                proc.stdin.write(data)
                proc.stdin.flush()
                line = proc.stdout.readline()
                elapsed = perf_counter_ns() - start
                if line != expected:
                    raise RuntimeError((path, line))
                if turn >= 3:
                    times[path].append(elapsed)
            paths = paths[1:] + paths[:1]
    return {path: median(samples) / 1e6 for path, samples in times.items()}


def compare(paths, jobs, budget):
    n = 100000
    print("jobs", jobs, "budget", budget)
    commands = schedules(paths, 10, n, jobs, budget)
    trials = [sample(commands, paths, n) for _ in range(9)]
    for path in paths:
        times = [trial[path] for trial in trials]
        print(f"{path.name} median ms {median(times):.3f} ({min(times):.3f}–{max(times):.3f})")


if __name__ == "__main__":
    with TemporaryDirectory() as tmp:
        programs = build(Path(tmp))
        for base in (10, 10**10):
            print("base", base, "zero iterations")
            schedules(programs, base, 0, 4, 2000000)
        compare(programs, 1, 2000000)
        compare(programs, 4, 2000000)
        compare(programs, 4, 16000000)
