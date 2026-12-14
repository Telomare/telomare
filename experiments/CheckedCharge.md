# Checked instruction accounting

The [candidate](CheckedCharge.patch) follows the [prediction profile](CheckedProfile.md).
It computes work once as instructions + fresh cells + extra work. A plain
instruction increments only the instruction count. Each iteration spends
one unit of nonnegative Int fuel before dispatch, and each successful
instruction charges exactly once, including halt. The count therefore fits
in Int even at maximum fuel. All other totals and the final sum remain
arbitrary precision. Scratch use, fuel consumption and admission stay unchanged.

The candidate reproduced [all 9,942 checked records](CheckedStudy.csv)
byte for byte. The [timing driver](CheckedCharge.py) compares every output
with ordinary execution. Each workload has one warmup and ten alternating
pairs on CPU 3. Elapsed time includes process startup and file I/O.

| Case | Checked baseline ms | Candidate ms | Median paired change |
|---|---:|---:|---:|
| Counter | 69.05 | 67.03 | −2.9% |
| GCD | 114.76 | 95.71 | −16.6% |
| Sum | 117.80 | 93.26 | −20.8% |
| Reverse | 109.25 | 96.18 | −11.7% |
| Fibonacci | 108.96 | 82.84 | −24.0% |

The [shared executable](CheckedCharge.csv) selects a predictor once per
session. The candidate won all 50 pairs. In separate Cabal executables,
checked counter took 3.5% longer and ordinary counter took 4.7% longer.
Ordinary GCD also took 2.4% longer. Ordinary execution skips prediction,
so these measurements suggest sensitivity to binary layout. Repeat the
[layout check](CheckedRegression.md) before integrating the candidate.

## Reproduction

Run from the repository root with Python 3 and Cabal. The selector changes
only the temporary project. Run the correctness check before adding it.

~~~sh
set -eu
d=$(mktemp -d)
mkdir "$d/project"
cp -R app src arena lib newlang.cabal "$d/project/"
patch -p1 -d "$d/project/arena" < experiments/CheckedCharge.patch
sed "s|-iarena|-i$d/project/arena|" experiments/run-checked-study.sh > "$d/check.sh"
bash "$d/check.sh" check > "$d/study"
cmp "$d/study" experiments/CheckedStudy.csv
python3 experiments/ChargeSelector.py "$d/project"
(cd "$d/project" && cabal build --offline exe:newlang &&
  cp "$(cabal list-bin --offline exe:newlang)" "$d/both")
taskset -c 3 python3 experiments/CheckedCharge.py "$d"
~~~
