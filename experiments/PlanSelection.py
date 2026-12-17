"""Compare plan choices and predictor counts with full per-record selection."""

import argparse
import re
import statistics
import subprocess


def execute(binary, program, limits, inputs, full, command="stream"):
    args = [binary, command, f"examples/surface/{program}.surface",
            "--backend", "interpreter", "--proof-opt", "--model", "digits",
            "--measure"]
    for field, cap in limits.items():
        args.extend([f"--max-{field}", str(cap)])
    if full:
        args.append("--cost")
    result = subprocess.run(args, input="".join(f"{x}\n" for x in inputs),
                            capture_output=True, text=True, check=True)
    setup = int(re.search(r"predictor setup: (\d+)", result.stderr)[1])
    records = re.findall(r"selection: (\d+) ns elapsed, (\d+) plans\nproof-opt: (.+)", result.stderr)
    assert len(records) == len(inputs), result.stderr
    return result.stdout, setup, records


def run(binary, program, limits, inputs, full):
    output, setup, records = execute(binary, program, limits, inputs, full)
    predictions = 0
    choices = []
    elapsed = setup
    for ns, count, trace in records:
        elapsed += int(ns)
        subset = re.search(r"evaluated predictors \[([0-9,]+)\]", trace)
        if subset:
            predictions += len(subset[1].split(","))
        elif "skipped prediction" not in trace:
            predictions += int(count)
        if any(msg in trace for msg in ("no plan fits", "certified time >=", "certified exclusions")):
            choices.append(None)
        elif "kept original" in trace:
            choices.append(0)
        else:
            choices.append(int(re.search(r"chose rewrite (\d+)", trace)[1]))
    return (output, choices), predictions, elapsed / 1e6


def compare(binary, program, inputs, **limits):
    actual, calls, elapsed = run(binary, program, limits, inputs, False)
    control, total, baseline = run(binary, program, limits, inputs, True)
    assert actual == control, (program, actual, control)
    print(program, limits, len(inputs), actual[1].count(None), calls, total,
          f"{elapsed:.2f}", f"{baseline:.2f}")


def compare_stream(previous, binary, program, inputs, **limits):
    # Full reports force all preparation into setup and let us compare
    # every plan's fields, including the candidates that lost.
    samples = {"previous": [], "current": []}
    expected = None
    help_text = subprocess.check_output([previous, "--help"], text=True)
    old_command = "stream" if "newlang stream " in help_text else "run"
    versions = [("previous", previous, old_command), ("current", binary, "stream")]
    for _ in range(5):
        for name, exe, command in versions:
            output, setup, records = execute(exe, program, limits, inputs, True, command)
            reports = output, [(count, trace) for _, count, trace in records]
            if expected is None:
                expected = reports
            assert reports == expected, (name, reports, expected)
            samples[name].append((setup, sum(int(ns) for ns, _, _ in records)))
        versions.reverse()
    print(program, limits, len(inputs), "records, median of five runs (ms)")
    print("version setup total_selection selection_per_record")
    for name, times in samples.items():
        setup, selection = (statistics.median(values) / 1e6 for values in zip(*times))
        print(name, f"{setup:.2f}", f"{selection:.2f}", f"{selection / len(inputs):.3f}")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--previous", help="compare full reports, setup and selection with an older executable")
    args = parser.parse_args()
    binary = subprocess.check_output(["cabal", "list-bin", "exe:newlang"], text=True).strip()
    print("program cap records rejected predictions full_predictions total_ms control_ms")
    relay = [1, 8, 64, "[1,2,3]"] * 5
    projections = [0, 1, 2, 8, 64] * 4
    tradeoffs = ["[]", "[1,2]", 2, 8] * 5
    compare(binary, "Relay", relay, time=10000)
    compare(binary, "Projections", [2, 8, 64, "[(1,2,3),(4,5,6)]"] * 5, time=10000)
    compare(binary, "Projections", projections, time=150)
    compare(binary, "Tradeoffs", tradeoffs, time=800)
    compare(binary, "Relay", relay, space=100, allocation=100)
    compare(binary, "Projections", projections, space=12)
    compare(binary, "Projections", projections, allocation=124)
    compare(binary, "Tradeoffs", tradeoffs, space=71, allocation=395)
    if args.previous:
        compare_stream(args.previous, binary, "Tradeoffs", tradeoffs, space=71, allocation=395)
        compare_stream(args.previous, binary, "Tradeoffs", tradeoffs * 10, space=71, allocation=395)
        compare_stream(args.previous, binary, "Projections", [1, 2, 8, 16] * 50, time=10000)
        compare_stream(args.previous, binary, "Length", [32] * 200, time=10000)
