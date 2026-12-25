"""Compare persistent interval summaries with a full ordered reduction."""

from ast import literal_eval
import os
from pathlib import Path
from random import Random
import re
from statistics import median
import subprocess
from tempfile import TemporaryDirectory


def build(folder):
    cli = os.getenv("TELOMARE")
    if not cli:
        subprocess.run(["cabal", "build", "exe:telomare"], check=True)
        cli = subprocess.check_output(["cabal", "list-bin", "exe:telomare"], text=True).strip()
    options = (["--compiler", os.environ["COMPILER"]] if "COMPILER" in os.environ
               else ["--store", folder / "store"])
    here = Path(__file__).parent
    (folder / "SegmentFold.tel").write_bytes((here / "SegmentFold.tel").read_bytes())
    source = (here / "EditFold.tel").read_text()
    for name, plan in [("Cached", "incremental"), ("Plain", "recompute")]:
        path = folder / (name + ".tel")
        path.write_text(source.replace("incremental affine", plan + " affine"))
        subprocess.run([cli, "build", path, *options, "-o", folder], check=True)
        obj = path.with_suffix(".o")
        subprocess.run([cli, "compile", path, *options, "--emit", "obj", "--name", "nl_main",
                        "-o", obj], check=True)
        runtime = here.parents[1] / "runtime" / "c"
        subprocess.run([os.getenv("CC", "cc"), "-std=c99", "-O2", "-pthread", "-I", runtime,
                        obj, runtime / "newlang_arena.c", here / "edit_fold.c",
                        "-o", path.with_suffix(".time")], check=True)
        yield folder / name


# Independent reference. Apply the functions in key order to 0 and 1.
def answer(values):
    zero, one = 0, 1
    for key in sorted(values):
        a, b = values[key]
        zero, one = a * zero + b, a * one + b
    # Telomare prints the pair (0,n) as the numeral n+1.
    return f"({one-zero}, {zero})" if one != zero else str(zero + 1)


def checkpoint(values, cached):
    def tree(start, width):
        if width == 1:
            if start not in values:
                return "0", (1, 0)
            a, b = values[start]
            return f"(({a},{b}),0)", (a, b)
        half = width // 2
        left, (a, b) = tree(start, half)
        right, (c, d) = tree(start + half, width - half)
        if left == right == "0":
            return "0", (1, 0)
        pair = f"({left},{right})"
        if cached:
            pair = f"(({a*c},{b*c+d}),{pair})"
        return pair, (a*c, b*c+d)
    return tree(0, 1024)[0]


def run(path, kind, state, data, *options, success=True):
    proc = subprocess.run([path.with_suffix(kind), "--state", state, "--jobs", "1",
                           "--cells", "1000000", *options],
                          input=data, text=True, capture_output=True)
    if (proc.returncode == 0) != success:
        raise RuntimeError(proc)
    return proc.stdout.splitlines(), proc.stderr


def verify(path, values, edits):
    state = checkpoint(values, path.name == "Cached")
    expected = []
    for edit in edits:
        if len(edit) in (1, 3) and all(isinstance(x, int) for x in edit) and edit[0] < 1024:
            if len(edit) == 1:
                values.pop(edit[0], None)
            else:
                values[edit[0]] = edit[1:]
        expected.append(answer(values))
    data = "".join(f"{edit}\n" for edit in edits)
    actual, stats = run(path, ".step", state, data, "--parallel-stats")
    costs, _ = run(path, ".cost", state, data)
    debits = [int(x) for x in re.findall(r" debits=(\d+)", stats)]
    forecasts = [literal_eval(line)[0] for line in costs]
    if actual != expected or debits != forecasts or len(debits) != len(edits):
        raise RuntimeError((path.name, actual, expected, debits, forecasts))


def check(path):
    rng = Random(42)
    edits = [[1023, 1, 4], [0, 0, 7], [512, 2, 3], [0], [0], [1023], [512],
             [], [1024, 3, 5], [[1], 1, 9], [2, 3], [1, 2**65, 3], [1]]
    for _ in range(100):
        key = rng.randrange(32)
        edits.append([key] if rng.randrange(4) == 0 else [key, rng.randrange(3), rng.randrange(50)])
    verify(path, {}, edits)
    initial = {0: (1, 4), 512: (0, 5), 1023: (1, 9)}
    verify(path, initial.copy(), [[], [512], [0, 2, 3], [1023], [0], []])
    state = checkpoint(initial, path.name == "Cached")
    data = "[512,1,10]\n0\n"
    rows, _ = run(path, ".cost", state, data)
    cost = literal_eval(rows[0])[0]
    for delta in (0, -1):
        output, err = run(path, ".step", state, data, "--instructions", str(cost+delta),
                          success=delta == 0)
        if output != (["(1, 23)"] * 2 if delta == 0 else [answer(initial)]):
            raise RuntimeError((path, delta, output, err))
        if delta and "InstructionLimit" not in err:
            raise RuntimeError(err)


def compare(paths, size):
    values = {i: (1, i+1) for i in range(size)}
    states = {p: checkpoint(values, p.name == "Cached") for p in paths}
    edits = [[i % size, 1, i+2] for i in range(1024)]
    data = "".join(f"{edit}\n" for edit in edits)
    expected = []
    for i, a, b in edits:
        values[i] = (a, b)
        expected.append(answer(values))
    times = {p: [] for p in paths}
    for trial in range(8):
        for p in paths:
            proc = subprocess.run([p.with_suffix(".time"), states[p]], input=data, text=True,
                                  capture_output=True, check=True)
            if proc.stdout.splitlines() != expected:
                raise RuntimeError((p, size, trial))
            if trial:
                times[p].append(tuple(map(int, proc.stderr.split())))
        paths = paths[::-1]
    for p in paths:
        costs, _ = run(p, ".cost", states[p], "[0,1,2]\n0\n")
        dispatch, stream, cells = map(median, zip(*times[p]))
        print(size, p.name, "edit", costs[0], "query", costs[1], "retained", cells,
              "us/edit (dispatch, stream)", round(dispatch / len(edits) / 1000, 2),
              round(stream / len(edits) / 1000, 2))


if __name__ == "__main__":
    with TemporaryDirectory() as tmp:
        programs = list(build(Path(tmp)))
        for program in programs:
            check(program)
        for n in (1, 16, 256, 1024):
            compare(programs, n)
