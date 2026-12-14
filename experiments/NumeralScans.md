# Skipping numeral scans in the digits predictor

`Core.Eval.preparePredictor` specializes `spineInfo` when the host prepares
a digits predictor. It matches once per predictor and reuses the ordinary
evaluator for subtrees with no matches. Generated core terms, report
metadata and step cost rules are unchanged.

## Why the shortcut works

The core helper walks every logical right-spine node, recording the position
of the last nonzero head. With canonical `Core.Value` values, walk each
ordinary pair once until reaching `N n`. Let p count the pairs visited.
The result is

    (p + n, (p, p + digits(n)))

When p is positive the last ordinary pair has a numeral as its tail. Its
head must be nonzero because `pairV` would otherwise have compressed it.
All remaining heads are zero. Thus the last nonzero position is exactly p,
including the case p = 0 where the original helper never changes its
initial position. This also covers zero, a mixed spine, and ordinary pairs
with leading zero heads. Construct the result with `pairV` to preserve
compression. This reasoning assumes canonical inputs throughout.

The loop now walks p pairs. It skips all n logical nodes of the terminal
numeral. Integer operations still cost work, including computing digits.
A long ordinary list still requires a traversal.

## Alternatives

* A portable check compares the exact logical node count with the spine
  length computed by `add(0,v)`. Equality proves every head has size zero
  and therefore v is a numeral. The host supplies counts for state and
  input. Arbitrary projected arguments generally lack exact counts.
  For example, the total count of a pair and the lengths of its two
  fields cannot distinguish which field has a hidden nonzero head when
  there is excess size. A portable implementation would need to propagate
  evidence and retain a fallback. The experiment checks this predicate
  independently on all 863 values.
* A general backend intrinsic would also speed up matching code in user
  steps. That choice needs a published cost rule and a corresponding
  prediction rule for steps containing the operation (§§7.6–7.8).
* Specializing only predictor evaluation works on intermediate results too.
  The ordinary core definition remains the portable fallback. This relies
  on §14.3 leaving work spent on prediction unrestricted. Running a cost
  term as a measured step must still use the ordinary step plan.

## Evidence

Run `sh experiments/run-numeral-scans.sh` from the repository root in the
GHC environment. The script builds the experiment in a temporary
directory. The matcher compares compiled instruction sequences for the
original and simplified definitions, including calls embedded in larger
compositions. It keeps the original path on a miss.

* 863 values agreed with both helper definitions. They include zero,
  digit thresholds, mixed trees and long zero prefixes.
* 20,712 full report comparisons passed across six operations, two schemas,
  raw and simplified terms and the same 863 left operands with right operand
  3. Each report executed two spine calls and one initial reserve call.
* The workload table in the script uses serialized and reloaded predictors.
  It compares full results before attributing work to recognized calls.
* With left operand 2^128 and right operand 3, all six optimized reports
  matched measured step time and allocation and covered measured peak
  storage. Running the original linear scan on this input was impractical.

The table shows batch CPU milliseconds from a local run of the integrated
evaluator with GHC -O1. The separate tracer attributes work to both helpers.
The harness warms each path and forces the reported numerals. Timings
exclude compilation and use the allocation schema.

| Workload | Inputs | Stock | Prepared |
| --- | ---: | ---: | ---: |
| GCD (8–57, 35) | 50 | 23.402 | 19.443 |
| GCD (16384–16395, 35) | 12 | 75.743 | 4.656 |
| Add (16384–16395, 3) | 12 | 68.907 | 0.133 |
| Less-than on lists of 2048–2059 ones against 3 | 12 | 33.263 | 0.462 |

For GCD (16384,35), recognized calls account for 3,804,604 of 3,901,606
original modeled work units. For (12,18) the fraction is only 12,369 of
86,837. These counts describe the original predictor. The replacement
also costs work, and no native price or general speed guarantee follows.

## Integration considerations

The first prototype routed all operations through a tracing evaluator.
It slowed down small GCD batches substantially. The measured version
prepares a plan and delegates unchanged subtrees. The production matcher
checks the entire compiled helper, including its continuation. A changed
definition or a different optimizer can cause a missed match, affecting
performance. Regression tests exercise both schemas after serialization,
including a mixed spine with a 2^128 terminal numeral. They also check a
term with the same first instruction and a different continuation.
