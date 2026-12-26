"""Check constructor-only edits against replay and an independent tree model."""

from ast import literal_eval
import os
from pathlib import Path
from random import Random
import re
from statistics import median
import subprocess
from tempfile import TemporaryDirectory
from time import perf_counter_ns


def build(folder):
    cli = os.getenv("TELOMARE", "telomare")
    opts = (["--compiler", os.environ["COMPILER"]] if "COMPILER" in os.environ
            else ["--store", folder / "store"])
    here = Path(__file__).parent
    (folder / "StreamFold.tel").write_bytes((here / "StreamFold.tel").read_bytes())
    source = (here / "OrderedTree.tel").read_text()
    call = "summary s i"
    assert source.count(call) == 1
    plans = [("Summary", call), ("Replay", "replay 0 score change s i"),
             ("Cached", "cached s i"),
             ("Snapshot", "let next = fst (cached s i) in (next,snapshot next)")]
    for name, plan in plans:
        path = folder / (name + ".tel")
        path.write_text(source.replace(call, plan))
        subprocess.run([cli, "build", path, *opts, "-o", folder], check=True)
        if name == "Cached":
            subprocess.run([cli, "compile", path, *opts, "--emit", "native-time",
                            "-o", folder / "Cached.time"], check=True)
        yield folder / name


def score(tree):
    # n encodes n successive right links with zero left children.
    if isinstance(tree, int):
        return tree
    left, right = tree
    return 1 + 2 * score(left) + score(right)


def apply(tree, command):
    if len(command) != 2:
        return tree
    op, payload = command
    if op == 0:
        return payload
    if op == 1:
        return payload, tree
    if op == 2:
        return tree, payload
    if op == 3:
        return tree, tree
    return tree


def run(path, suffix, state, data, *opts):
    return subprocess.run([path.with_suffix(suffix), "--state", str(state), *opts],
                          input=data, capture_output=True, text=True, check=True)


def check(path, state, commands, expected, *opts):
    data = "".join(f"{command}\n" for command in commands)
    step = run(path, ".step", state, data, "--parallel-stats", *opts)
    cost = run(path, ".cost", state, data)
    actual = list(map(int, step.stdout.splitlines()))
    debits = list(map(int, re.findall(r" debits=(\d+)", step.stderr)))
    predicted = [literal_eval(line)[0] for line in cost.stdout.splitlines()]
    assert actual == expected, (path.name, actual, expected)
    assert len(debits) == len(commands) and predicted == debits, (predicted, debits)
    return sum(debits)


def canonical(value):
    # The printer flattens right spines and folds (0,n) into n+1.
    if isinstance(value, int):
        return value
    fields = list(value)
    tail = 0 if isinstance(value, list) else canonical(fields.pop())
    for head in reversed(fields):
        x = canonical(head)
        tail = tail + 1 if x == 0 and isinstance(tail, int) else (x, tail)
    return tail


def verify(summary, replay, cached, snapshot):
    rng = Random(73)
    commands = [[1, 2], [2, 2], [3, 0], [], [2], [0, 1, 2], [(1, 1), 0], [9, 0]]
    for _ in range(12):
        commands.append([0, (2, 3)])
        commands.extend([rng.randrange(1, 5), (rng.randrange(4), rng.randrange(4))]
                        for _ in range(8))
    expected, raw = [], []
    tree = 0
    for i, cmd in enumerate(commands):
        if i == 3:
            checkpoint = tree
        tree = apply(tree, cmd)
        expected.append(score(tree))
        raw.append(canonical(tree))
    data = "".join(f"{cmd}\n" for cmd in commands)
    saved = run(snapshot, ".step", 0, data).stdout.splitlines()
    assert [canonical(literal_eval(line)) for line in saved] == raw
    # Restart from the emitted tree alone. No score crosses the boundary.
    for path, state in [(summary, score(checkpoint)), (replay, saved[2]),
                        (cached, f"[{saved[2]}]")]:
        total = check(path, 0, commands, expected)
        check(path, state, commands[3:], expected[3:])
        print(path.name, len(commands), "records,", total, "debits")
    # Replaying the final tree would require 2**90 - 1 visits to pairs.
    wide = [(3**n - 1) // 2 for n in range(1, 91)]
    check(summary, 0, [[3, 0]] * len(wide), wide, "--instructions", "1")
    # Start warm. The full forecast must handle all 90 shared levels.
    check(cached, "[0,0]", [[3, 0]] * len(wide), wide, "--instructions", "1")
    repeated = "[3,0]\n" * len(wide)
    ticks = run(cached, ".time", "[0,0]", repeated)
    assert ticks.stdout.splitlines() == ["1"] * len(wide)
    check_reserve(cached, wide, 115)
    # At greater widths the parent must reuse the children's scratch cells.
    check_reserve(cached, [(3**n - 1) // 2 for n in range(1, 1025)], 1164)
    # Refuse the injected tree, then observe both components of the old state.
    for path in (cached, snapshot):
        failed = subprocess.run([path.with_suffix(".step"), "--state", "[0,0]",
                                 "--instructions", "1"], input="[3,0]\n[1,8]\n0\n",
                                capture_output=True, text=True)
        assert failed.returncode and "line 2 (InstructionLimit)" in failed.stderr
        assert failed.stdout == "1\n1\n", failed
    check(summary, wide[-1], [[], [2, 0], [0, 2]], [wide[-1], 3**90, 2])


def check_reserve(cached, wide, limit):
    repeated = "[3,0]\n" * len(wide)
    stream = run(cached, ".cost", "[0,0]", repeated, "--stream-reserve")
    reports = [literal_eval(line) for line in stream.stdout.splitlines()]

    # At depth k > 0 the tree has k-1 ordinary pairs plus two cache
    # wrappers. The warm seed [0,0] compresses to an immediate numeral.
    def limbs(n):
        return (n.bit_length() + 63) // 64 if n >= 2**63 else 0

    assert len(reports) == len(wide)
    for k, (row, old) in enumerate(zip(reports, [0] + wide[:-1])):
        payload = k + 1 + limbs(old) if k else 0
        size = 2**k + 1 + old
        # Three boundary pairs, one input pair and the step's fresh work.
        assert row[2] == payload + limbs(size) + 4 + row[3], (k, row)
    cells = max(row[2] for row in reports)
    assert cells == limit, (cells, limit)
    bounded = run(cached, ".step", "[0,0]", repeated, "--cells", str(cells),
                  "--instructions", "1")
    assert list(map(int, bounded.stdout.splitlines())) == wide


def measure(paths, n):
    data = "[1,2]\n" * n
    expected = "".join(f"{5*i}\n" for i in range(1, n + 1))
    samples = {p: [] for p in paths}
    for trial in range(8):
        for path in paths if trial % 2 == 0 else reversed(paths):
            start = perf_counter_ns()
            output = run(path, ".step", 0, data).stdout
            elapsed = perf_counter_ns() - start
            assert output == expected
            if trial:
                samples[path].append(elapsed / 1e6)
    for path in paths:
        print(path.name, n, "records,", round(median(samples[path]), 3), "ms")


if __name__ == "__main__":
    with TemporaryDirectory() as work:
        paths = list(build(Path(work)))
        verify(*paths)
        for n in (128, 512):
            measure(paths[:3], n)
