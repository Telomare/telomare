# Skipping compressed suffixes with exact node counts

**Use Exact for further experiments on arbitrary trees.** It handles
nested numerals as large as 2¹²⁸ in the tested blocks. On a projection
of 1,024 it cut arena dispatch from 31,489 to 800 instructions. It also
more than doubled dispatch on a dense list. The next opportunity is to
reuse the descriptions it computes for children.

## Measurements

The [driver](SurveyStudy.hs) compares three portable core translations
of the same straight-line step. Compact is the [previous baseline](BlockStudy.md).
Fair changes how the predictor describes the initial state and input.
Exact also maintains exact node counts after projections, saturated
subtraction and division with remainder. All use the same scheduled
root maps and accounting rule. The boundary and core language are unchanged.

| Case | Compact dispatch | Fair dispatch | Exact dispatch | Compact arena µs | Exact arena µs |
|---|---:|---:|---:|---:|---:|
| Numeric suffix 1,024 | 31,641 | 953 | 970 | 352 | 21 |
| Nonzero head at link 128 | 747,409 | 375,809 | 22,686 | 8,238 | 269 |
| Nested heads | 47,214 | 1,194 | 1,211 | 525 | 24 |
| Sibling spines | 93,773 | 32,482 | 2,251 | 1,041 | 38 |
| First projection | 31,489 | 16,147 | 800 | 356 | 18 |
| Dense list of 32 ones | 5,349 | 6,018 | 12,316 | 75 | 154 |

The suffix, late head, nested, sibling and dense cases all subtract
one link and pair the result with the state. Their predictor tape grew
from 1,207 instructions to 1,370 for Fair and 1,652 for Exact. On the
1,024 suffix, Exact reduced actual fresh allocation from 6,461 cells
to 326 and avoided a collection. For the dense list, allocation rose
from 1,484 to 2,983 cells.

The [counts](SurveyStudy.csv) and [timings](SurveyTiming.csv) use the
previous study's protocol. Dispatch excludes loading. Arena times include
setup, loading and decoding, with 4,096 cells and eight-word banks.
They are warmed medians of five batches in fixed order. The timings
are indicative. On the 2¹²⁸ projection and subtraction tests, Exact took
7,871 and 8,218 instructions respectively. Only Exact ran these two
cases because the older paths can inspect a logical link at a time.
The intrinsic interpreter was faster than the arena on both wide cases.
This study changes no production defaults.

## Why the shortcut is safe

For a valid boundary, the exact node count is the sum of the lengths
of all right spines, starting a new spine at each nonzero head. The
[generated survey](BlockPrediction.hs) computes the root length by
multiplying by one. It subtracts this length from the node count and
then subtracts each newly discovered head's length once. The difference
counts nodes on undiscovered spines. It cannot reach zero while a
nonzero head remains undiscovered.

Two stacks exchange roles each round. Each active spine gets one link
per round, so a huge numeral cannot hold up inspection of a sibling.
Zero heads accumulate in a deferred run. A later nonzero head commits
that run and the current link as ordinary pairs. When the difference
reaches zero, the run and remaining suffix form a single numeral.
Counting its limbs together preserves carries across word boundaries.
Only links committed on the original spine contribute to its ordinary
prefix. Each visit consumes at least one logical node, so the original
node count suffices as loop fuel. A nonzero head late in a spine can
still require visiting every link before it.

Fair loses this advantage when a projection has only a loose upper
bound on subtree size. Exact uses a second traversal to count nodes
retained by a cut of k links. It starts with the surviving root length.
Heads before the cut and all their descendants are excluded. Each
other discovered spine contributes its full length. Once the difference
is zero the retained count is complete. Cuts beyond the ordinary prefix
need just the remaining length. A first projection takes the original
count minus the root link and the tail count, with subtraction saturated
at zero. Pairing and addition already preserve exact counts by adding
one link or the number of prepended links respectively.

## Checks and next experiment

The driver compared the printed and reparsed survey on both engines
with independent storage and prefix calculations for all 2,056 trees
through eight nodes and 1,024 mixed wide cases. It checked six cuts per
tree against the node count after subtraction, including cuts past the
end. Both modes also passed 3,844 serialized block comparisons combined.
The 45 benchmark rows check the original and generated dispatch limits,
bank width and allocation bounds. These tests assume correct boundary
annotations and do not establish physical host resource bounds.

The [child reuse study](ChildStudy.md) now compares sharing the node
count, surveying each child separately and collecting both descriptions
during one traversal. It also checks peak arena occupancy and cuts that
cannot use the cached tail.

~~~sh
sh experiments/run-survey-study.sh > /tmp/survey.csv
diff -u experiments/SurveyStudy.csv /tmp/survey.csv
sh experiments/run-survey-study.sh timing > /tmp/survey-timing.csv
sh experiments/run-block-study.sh > /tmp/blocks.csv
diff -u experiments/BlockStudy.csv /tmp/blocks.csv
~~~
