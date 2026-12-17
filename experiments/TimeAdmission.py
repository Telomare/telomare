"""Run from the repository root with python3 experiments/TimeAdmission.py."""

import re
import statistics
import subprocess


def run(binary, name, limit, inputs, full):
    args = [binary, "stream", f"examples/surface/{name}.surface",
            "--backend", "interpreter", "--model", "digits",
            "--max-time", str(limit), "--measure"]
    if full:
        args.append("--cost")
    result = subprocess.run(args, input="".join(f"{v}\n" for v in inputs),
                            capture_output=True, text=True, check=True)
    log = result.stderr
    setup = int(re.search(r"predictor setup: (\d+)", log)[1])
    times = list(map(int, re.findall(r"selection: (\d+)", log)))
    decisions = []
    for line in log.splitlines():
        hit = re.match(r"proof-opt: certified time (<=|>=) (\d+), skipped prediction", line)
        report = re.match(r"proof-opt: 0 \(time (\d+),", line)
        if hit:
            decisions.append((hit[1], int(hit[2]), hit[1] == "<="))
        elif report:
            decisions.append(("report", int(report[1]), "kept original" in line))
    assert len(times) == len(decisions) == len(inputs), log
    return result.stdout, decisions, times, setup


def compare(binary, name, limit, inputs):
    output, decisions, times, setup = run(binary, name, limit, inputs, False)
    expected, reports, baseline, prep = run(binary, name, limit, inputs, True)
    assert output == expected
    admits, rejects, misses = [], [], []
    for i, ((path, bound, accepted), (oracle, cost, allowed)) in enumerate(zip(decisions, reports)):
        assert oracle == "report" and accepted == allowed == (cost <= limit), (name, i)
        if path == "<=":
            assert cost <= bound <= limit, (name, i, cost, bound)
            admits.append(times[i])
        elif path == ">=":
            assert limit < bound <= cost, (name, i, cost, bound)
            rejects.append(times[i])
        else:
            assert bound == cost
            misses.append(times[i])
    rejected = sum(not accepted for _, _, accepted in decisions)
    # The first miss may include lazy predictor preparation. Keep it in
    # the totals even when the median hides this one-off cost.
    def micros(samples):
        return f"{statistics.median(samples)/1000:.2f}" if samples else "-"

    print(name, limit, len(admits), len(rejects), len(misses), rejected,
          micros(admits), micros(rejects), micros(misses), micros(baseline),
          f"{(setup + sum(times))/1e6:.2f}", f"{(prep + sum(baseline))/1e6:.2f}")


if __name__ == "__main__":
    binary = subprocess.check_output(["cabal", "list-bin", "exe:newlang"], text=True).strip()
    print("program cap upper lower predictions rejected upper_us lower_us prediction_us control_us total_ms control_ms")
    compare(binary, "Length", 168272, [256] * 21)
    compare(binary, "Length", 45254, [256] * 21)
    compare(binary, "Length", 26934, [256] * 21)
    compare(binary, "Length", 10000, [0, 1, "[1,2,3]", 16, 32, 64, 128, 256] * 5)
    compare(binary, "DualCount", 2272, [0, 1, 64, 2, 0, 0] * 5)
    compare(binary, "Window", 23, [1, 2, 16384, 3, 0] * 10)
