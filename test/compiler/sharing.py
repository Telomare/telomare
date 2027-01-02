#!/usr/bin/env python3
"""Compile random programs with and without shared expansions and compare them.

usage: test/compiler/sharing.py [--count N] [--start SEED] [--limit RATIO] [--jobs N]

Run it from the root of the repository. It needs the accepted compiler that
self-host/native.sh describes. Both versions must print the same and need the
same number of cells. All three forecasts must give the exact number of debits.

Sharing may only add calls. Programs are listed if their debits, or those on
the longest path of a parallel run, grow by more than RATIO and by at least
200 because of it. The calls alone can do that in a loop with little work.
A larger factor means that the code is no longer as good as before.

A run or forecast without a result has failed, unless it reaches a limit in both
versions. Those are inconclusive, and the last line counts them.
"""
import argparse, os, random, re, shutil, subprocess, sys, tempfile
from concurrent.futures import ThreadPoolExecutor

INPUTS = ["0", "3", "8", "40", "[7]", "[[1,2],[3,[4,5]],6]", "[300,[200]]"]
FORECASTS = ["native-time", "native-cost", "native-span"]

# Loops that the optimizer can remove, fuse or reuse in some contexts.
LIBRARY = """\
odd (PackFix []) = 1
odd (PackFix (x:xs)) = odd x + 2*odd (PackFix xs) + 1
node x y = PackFix [x,y]
pre x (PackFix xs) = PackFix (x:xs)
deep 0 t = t
deep k t = deep (k-1) (pre t (PackFix []))
len [] = 0
len (x:xs) = 1 + len xs
sum [] = 0
sum (x:xs) = x + sum xs
add k [] = []
add k (x:xs) = (x+k) : add k xs
upto 0 = []
upto k = k : upto (k-1)
cat [] ys = ys
cat (x:xs) ys = x : cat xs ys
keep k [] = []
keep k (x:xs) = if x < k then keep k xs else x : keep k xs
both [] = (0,[])
both (x:xs) = case both xs of (a,ys) -> (a+x,(x+1):ys)
cnt 0 x = x
cnt k x = cnt (k-1) (x+1)
poly k a [] = a
poly k a (x:xs) = poly k (a*k%97+x) xs
pick p b = if fst p then b else snd p
"""

# Types are n for a number, m for a small one, l for a list of numbers, t for
# any tree and p for a pair of a number and a list.
class Program:
    def __init__(self, seed):
        self.r = random.Random(seed)
        self.functions = []
        self.lines = []

    def define(self, name, result, arguments, *lines):
        self.lines += lines
        self.functions.append((name, result, arguments))

    def pad(self):
        """Enough additions to make a call worthwhile, or not quite."""
        r = self.r
        return "".join(f"+{r.randrange(1, 3)}" for _ in range(r.choice([3, 12, 25, 25, 40])))

    def leaf(self, t):
        return {"n": str(self.r.randrange(6)), "l": self.r.choice(["[]", "[1,2]", "[3]"]),
                "t": "(PackFix [])", "p": "(1,[2])"}[t]

    def condition(self, env, d):
        g = lambda t: self.expr(env, t, d-1)
        return self.r.choice([
            lambda: f"{g('n')} < {g('n')}", lambda: f"{g('n')} == {g('n')}",
            lambda: f"same {g('t')} {g('t')}", lambda: f"len {g('l')} < {g('n')}",
            lambda: f"len {g('l')} == len {g('l')}"])()

    def expr(self, env, t, d):
        r = self.r
        if t == "m":
            return f"({self.expr(env, 'n', d)} % 4)"
        names = [x for x, u in env if u == t]
        if d <= 0 or (names and r.random() < .22):
            return r.choice(names) if names else self.leaf(t)
        g = lambda u: self.expr(env, u, d-1)
        known = [f for f in self.functions if f[1] == t]
        if known and r.random() < .35:
            name, _, arguments = r.choice(known)
            return f"({name} {' '.join(map(g, arguments))})"
        if r.random() < .12:
            return f"(if {self.condition(env, d-1)} then {g(t)} else {g(t)})"
        if r.random() < .14:
            u, x = r.choice("nltp"), f"v{len(env)}"
            return f"(let {x} = {g(u)} in {self.expr(env + [(x, u)], t, d-1)})"
        def twice(f):
            x = g("l")
            return f(x)
        trees = lambda: f"({r.choice(['walk', 'walk', 'skew', 'odd'])} {g('t')})"
        lists = lambda: f"({r.choice(['len', 'sum'])} {g('l')})"
        plus = lambda: f"({g('n')} + {g('n')})"
        return r.choice({
            "n": [trees]*5 + [lists]*2 + [plus,
                  lambda: f"(poly {r.randrange(2, 5)} 1 {g('l')})",
                  lambda: f"(cnt ({g('n')} % 9) {g('n')})", lambda: f"(fst {g('p')})",
                  lambda: f"({g('n')} * {g('n')} % 11)",
                  lambda: twice(lambda x: f"(len {x} + sum {x})")],
            "l": [lambda: f"(add {g('n')} {g('l')})", lambda: f"(upto ({g('n')} % 30))",
                  lambda: f"(cat {g('l')} {g('l')})", lambda: f"(keep {g('n')} {g('l')})",
                  lambda: f"({g('n')} : {g('l')})", lambda: f"(snd {g('p')})"],
            "t": [lambda: f"(node {g('t')} {g('t')})", lambda: f"(pre {g('t')} {g('t')})",
                  lambda: f"(deep ({g('n')} % 7) {g('t')})",
                  lambda: f"(let t{d} = {g('t')} in node t{d} t{d})"],
            "p": [lambda: f"(both {g('l')})", lambda: f"({g('n')},{g('l')})"]}[t])()

    def helper(self, i):
        """A small function that may look large, or need an argument, until it is simplified."""
        r, name = self.r, f"h{i}"
        big = "*".join(r.choice("ab") for _ in range(r.randrange(3, 30)))
        small = r.choice(["a+b", f"b+{r.randrange(1, 4)}", "2*a+b", "(if a < 5 then a else b)",
                          "(if b == 0 then a else b+1)", "(if a < b then b else a)"])
        if r.random() < .2: small = f"(assert (\\z -> z >= 0) {small})"
        body = r.choice([
            f"fst ({small},{big})", f"(case ({small},({big},a*b)) of (u,(v,w)) -> u)",
            small + self.pad(), f"(let z = ({small},a) in if fst z < 0 then {big} else {small})",
            small + "+a*b"*r.randrange(1, 20), f"pick (True,a) b{self.pad()}", f"pick (a < b,a) b{self.pad()}"])
        self.define(name, "n", "nn", f"{name} a b = {body}")
        return name

    def loop(self, i, h):
        """A loop that the optimizer may only recognize with its helper in place."""
        g, k = f"g{i}", self.r.randrange(5)
        middle = self.r.choice([f"{h} x a", f"(if a < 5 then {g} (k-1) (x%9) else {h} a x)",
                                f"cnt (x%5) a", f"(if {h} k a < 20 then cnt 9 x else a)"])
        last = self.r.choice(["a", "a+y%7", "a+z%7", f"{h} a k%50"])
        self.define(g, *self.r.choice([
            ("n", "l", f"{g} [] = {k}", f"{g} (x:xs) = {h} x ({g} xs)"),
            ("n", "nl", f"{g} a [] = a", f"{g} a (x:xs) = {g} ({h} x a%99) xs"),
            ("l", "l", f"{g} [] = []", f"{g} (x:xs) = ({h} x {k}) : {g} xs"),
            ("n", "t", f"{g} (PackFix []) = 0", f"{g} (PackFix (x:xs)) = {h} ({g} x) ({g} (PackFix xs))"),
            ("l", "nl", f"{g} a [] = []", f"{g} a (x:xs) = if {h} x a < 20 then x : {g} a xs else {g} a xs"),
            ("n", "nl", f"{g} a [] = a", f"{g} a (x:xs) = if {h} x a % 5 == 1 then x else {g} a xs"),
            ("n", "mn", f"{g} 0 a = a", f"{g} k a = {g} (k-1) ({h} k a%99)"),
            ("l", "mn", f"{g} 0 a = []", f"{g} k a = {h} k a : {g} (k-1) a"),
            ("n", "l", f"{g}p [] = (0,{k})",
             f"{g}p (x:xs) = case {g}p xs of (a,b) -> ({h} x a%99,{h} b x%99)", f"{g} xs = fst ({g}p xs)"),
            # Code between recursive calls must not keep them apart.
            ("n", "mn", f"{g} 0 a = a",
             f"{g} k a = let x = {g} (k-1) a in let y = {h} k a in let z = {g} (k-1) (a+1) in (x+y+z)%99"),
            ("n", "mn", f"{g} 0 a = a",
             f"{g} k a = let x = {g} (k-1) a in let y = {middle} in let z = {g} (k-1) (a+1) in "
             f"let w = {g} (k-1) ({last}) in (x+y+z+w)%99")]))

    def function(self, i):
        r, name, t = self.r, f"f{i}", self.r.choice("nnnnlltp")
        types = "".join(r.choice("nltt") for _ in range(r.randrange(1, 4)))
        env = [(f"p{j}", u) for j, u in enumerate(types)]
        names = " ".join(x for x, _ in env)
        def body(d):
            x = self.expr(env, t, d)
            work = lambda: self.expr(env, "n", 2) + self.pad()
            if t == "n": return x + self.pad()
            if t == "l": return f"({work()}) : {x}"
            if t == "p": return f"({work()},snd {x})"
            return f"(if {work()} < 50 then {x} else {self.expr(env, 't', 2)})"
        if r.random() < .8:
            self.define(name, t, types, f"{name} {names} = {body(4)}")
        else:
            rest = self.expr(env + [("q", t), ("k", "n")], t, 3)
            self.define(name, t, "m" + types, f"{name} 0 {names} = {body(2)}",
                        f"{name} k {names} = let q = {name} (k-1) {names} in {rest}")

    def source(self):
        r = self.r
        skew = r.choice(["2*skew x + skew (PackFix xs)", "skew x + 3*skew (PackFix xs)",
                         "skew (PackFix xs)", "skew x", "fst (skew x,skew x) + skew (PackFix xs)"])
        self.lines = [f"walk (PackFix []) = 0\nwalk (PackFix (x:xs)) = {r.randrange(1, 4)} + walk x + walk (PackFix xs)",
                      f"skew (PackFix []) = 0\nskew (PackFix (x:xs)) = 1 + {skew}", LIBRARY]
        helpers = [self.helper(i) for i in range(r.randrange(1, 4))]
        for i in range(r.randrange(1, 5)): self.loop(i, r.choice(helpers))
        for i in range(r.randrange(2, 6)): self.function(i)
        env = [("n", "n"), ("s", "n"), ("i", "t"), ("j", "t")]
        body = " + ".join(self.expr(env, "n", 4) for _ in range(r.randrange(2, 5)))
        if r.random() < .3:
            body = f"assert (\\_ -> {self.expr(env, 'n', 3)} >= 0) ({body})"
        return "\n".join(self.lines + [f"step ((s,n),(j,i)) = (n,{body})", ""])

def call(*command, text="", env=None):
    try:
        return subprocess.run(command, input=text, capture_output=True, text=True, timeout=60, env=env)
    except subprocess.TimeoutExpired:
        return subprocess.CompletedProcess(command, 99, "", "timeout")

def checked(*command, env=None):
    result = call(*command, env=env)
    if result.returncode: sys.exit(result.stderr[-2000:])
    return result.stdout.strip()

def without_sharing(work, telomare, root):
    """Build the same compiler with every expansion left in place."""
    copy = os.path.join(work, "self-host")
    shutil.copytree(os.path.join(root, "self-host"), copy)
    path = os.path.join(copy, "Expansions.tel")
    text, count = re.subn(r"(?m)^(worth pace \(.*\) inputs =)$", r"\1 False &&", open(path).read())
    if count != 1: sys.exit("cannot find the sharing rule in Expansions.tel")
    open(path, "w").write(text)
    base = os.path.join(os.environ.get("TELOMARE_NATIVE", os.path.join(root, ".telomare/native")), "base")
    checked(telomare, "compile", os.path.join(copy, "BuildMain.tel"), "--compiler", base, "-o", work + "/plain")
    return work + "/plain"

def status(result):
    """ok, the limit that stopped a run, or failed."""
    if result.returncode == 0: return "ok"
    found = re.search(r"arena refused line 1 \((Exhausted|ScratchExhausted|InstructionLimit|StackExhausted|OutOfMemory)\)", result.stderr)
    return found.group(1) if found else "timeout" if result.returncode == 99 else "failed"

def compare(seed, work, telomare, shared, plain):
    """Return errors, rows (measure, with sharing, without, input) and the number of inconclusive runs."""
    d = os.path.join(work, str(seed))
    os.mkdir(d)
    path = d + "/Random.tel"
    open(path, "w").write(Program(seed).source())
    versions = [("shared", shared), ("plain", plain)]
    for version, compiler in versions:
        for emit in ["exe"] + (FORECASTS if version == "shared" else FORECASTS[1:]):
            built = call(telomare, "compile", path, "--compiler", compiler, "--emit", emit, "-o", f"{d}/{version}-{emit}")
            if built.returncode: return [f"{version} {emit}: {built.stderr[-300:]}"], [], 0
    errors, rows, unknown = [], [], 0
    # A forecast can take more than the run it describes.
    limits = lambda cells, work: ["--state", "2", "--jobs", "1", "--cells", str(cells), "--instructions", str(work)]
    def forecast(version, mode, line):
        result = call(f"{d}/{version}-{mode}", *limits(10**8, 4*10**9), text=line + "\n")
        return status(result), [int(x) for x in re.findall(r"\d+", result.stdout)]
    for line in INPUTS:
        runs = [call(f"{d}/{v}-exe", *limits(2*10**7, 2*10**8), "--parallel-stats", text=line + "\n") for v, _ in versions]
        ends = [status(x) for x in runs]
        if ends != ["ok", "ok"]:
            if "failed" in ends or "ok" in ends: errors.append(f"input {line}: {ends[0]} with sharing, {ends[1]} without")
            else: unknown += 1
            continue
        if runs[0].stdout != runs[1].stdout: errors.append(f"input {line}: different output")
        counts = [int(re.search(r"debits=(\d+)", x.stderr).group(1)) for x in runs]
        rows.append(("debits", *counts, line))
        found = {(v, m): forecast(v, m, line) for v, _ in versions for m in FORECASTS if (v, m) != ("plain", "native-time")}
        for (v, m), (end, values) in found.items():
            expected = counts[v == "plain"]
            if end != "ok":
                # A forecast may reach a limit too, but not because of sharing.
                if end == "failed" or (v == "shared" and found.get(("plain", m), ("ok",))[0] == "ok"):
                    errors.append(f"input {line}: {v} {m} ends with {end}")
                else: unknown += 1
            elif values[0] != expected: errors.append(f"input {line}: {v} {m} gives {values[0]} instead of {expected}")
        if all(end == "ok" for end, _ in found.values()):
            cells = [found[v, "native-cost"][1][2] for v, _ in versions]
            if cells[0] != cells[1]: errors.append(f"input {line}: {cells[0]} instead of {cells[1]} cells")
            rows.append(("longest path", *(found[v, "native-span"][1][1] for v, _ in versions), line))
    if not errors: shutil.rmtree(d)
    return errors, rows, unknown

def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--count", type=int, default=200)
    parser.add_argument("--start", type=int, default=0)
    parser.add_argument("--limit", type=float, default=1.3)
    parser.add_argument("--jobs", type=int, default=8)
    args = parser.parse_args()
    root = os.getcwd()
    telomare = os.environ.get("TELOMARE") or checked("cabal", "list-bin", "exe:telomare")
    shared = os.environ.get("COMPILER") or checked("sh", "self-host/native.sh", env={**os.environ, "TELOMARE": telomare})
    work = tempfile.mkdtemp(prefix="sharing-")
    plain = without_sharing(work, telomare, root)
    seeds = range(args.start, args.start + args.count)
    failed = ran = inconclusive = 0
    with ThreadPoolExecutor(args.jobs) as pool:
        for seed, (errors, rows, unknown) in zip(seeds, pool.map(lambda s: compare(s, work, telomare, shared, plain), seeds)):
            failed += bool(errors)
            ran += sum(row[0] == "debits" for row in rows)
            inconclusive += unknown
            for e in errors: print(f"FAIL {seed} {e}")
            slow = [(a/b, name, a, b, line) for name, a, b, line in rows if a > args.limit*b and a - b >= 200]
            if slow: print("slower %d: %.2f times, %s %d instead of %d for input %s" % (seed, *max(slow)))
    print(f"{args.count - failed} of {args.count} programs passed, {ran} runs, {inconclusive} inconclusive")
    if failed: print(f"failed programs are in {work}")
    else: shutil.rmtree(work)
    sys.exit(bool(failed))

if __name__ == "__main__":
    main()
