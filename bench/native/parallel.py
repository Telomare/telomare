"""Compare warmed native streams on one, two and four workers."""

import os
from pathlib import Path
from statistics import median
import subprocess
from tempfile import TemporaryDirectory
from time import perf_counter_ns


def measure(exe, value, answer, jobs, cells):
    command = [exe, "--state", "7", "--cells", str(cells), "--jobs", str(jobs)]
    # Record scheduling separately. A steal depends on when a worker wakes.
    check = subprocess.run(command + ["--parallel-stats"], input=value,
                           capture_output=True, check=True)
    assert check.stdout == answer, check
    print(f"{exe.name:8} {jobs}  {check.stderr.decode().strip()}")
    return subprocess.Popen(command, stdin=subprocess.PIPE, stdout=subprocess.PIPE)


def compare(exe, text, expected, cells=1000000):
    value = (text + "\n").encode()
    answer = (str(expected) + "\n").encode()
    workers = [1, 2, 4]
    streams = {}
    times = {n: [] for n in workers}
    try:
        for n in workers:
            streams[n] = measure(exe, value, answer, n, cells)
        for r in range(18):
            for n in workers:
                proc = streams[n]
                start = perf_counter_ns()
                proc.stdin.write(value)
                proc.stdin.flush()
                line = proc.stdout.readline()
                elapsed = perf_counter_ns() - start
                if line != answer:
                    raise RuntimeError((exe, n, line, answer))
                if r >= 3:
                    times[n].append(elapsed)
            workers = workers[1:] + workers[:1]
    finally:
        for proc in streams.values():
            proc.stdin.close()
            proc.stdout.close()
            if proc.wait():
                raise RuntimeError(proc.args)
    print("median ms", *(f"{median(t)/1e6:.3f}" for t in times.values()))


def main():
    cli = os.getenv("TELOMARE")
    if not cli:
        subprocess.run(["cabal", "build", "exe:telomare"], check=True)
        cli = subprocess.check_output(["cabal", "list-bin", "exe:telomare"], text=True).strip()
    compiler = ["--compiler", os.environ["COMPILER"]] if "COMPILER" in os.environ else []
    balanced = "0"
    for _ in range(14):
        balanced = f"({balanced},{balanced})"
    with TemporaryDirectory() as tmp:
        for name in ("SelectedTree", "Fib", "FibBatches", "MapCalls"):
            exe = Path(tmp) / name
            subprocess.run([cli, "compile", f"bench/native/{name}.tel",
                            *compiler, "-o", exe], check=True)
            if name == "SelectedTree":
                compare(exe, balanced, 16383)
                compare(exe, "16383", 16383)
            elif name == "Fib":
                compare(exe, "25", 75025)
            elif name == "FibBatches":
                compare(exe, "48", 48 * 2 * 2584, cells=110000)
            else:
                compare(exe, "100000", list(range(100001, 100009)))


if __name__ == "__main__":
    main()
