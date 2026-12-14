# Reusing child descriptions in straight-line predictors

**Share computed node counts first. Use a joint survey for projected
boundary pairs and guard speculative tail reuse for subtraction.**
On a 32-element list the guarded predictor took 4,764 instructions to
predict a one-link cut, down from 12,316 with [Exact](SurveyStudy.md).
The [older Compact translation](SurveyStudy.csv) took 5,349 there.
The new version retains the ability to handle compressed numeric suffixes
of size 2¹²⁸. This is an experimental generator. Production defaults
and the step boundary are unchanged.

## Which change helped?

[Dispatch counts](ChildStudy.csv) measure execution of the predictor.
The last two columns show warmed [arena CPU time](ChildTiming.csv)
in microseconds per invocation.

| Case | Exact | Bound | Separate | Joint | Guarded | Exact µs | Guarded µs |
|---|---:|---:|---:|---:|---:|---:|---:|
| Dense list, cut one | 12,316 | 9,711 | 6,312 | 4,759 | 4,764 | 154.6 | 62.7 |
| Same list, cut seven | 11,626 | 9,045 | 11,577 | 10,012 | 9,068 | 145.8 | 115.9 |
| Same list, cut zero | 7,221 | 7,217 | 6,303 | 4,738 | 3,791 | 94.7 | 54.2 |
| Both projections | 14,893 | 12,290 | 6,258 | 4,702 | 4,702 | 181.3 | 61.9 |
| Projections plus arithmetic | 37,442 | 29,635 | 6,506 | 4,954 | 4,954 | 476.6 | 66.1 |
| Four successive tails | 66,869 | 26,381 | 22,970 | 21,419 | 21,419 | 824.5 | 277.2 |
| Two 2¹²⁸-scale children | 11,209 | 11,058 | 6,302 | 6,332 | 6,332 | 688.2 | 383.9 |

* **Exact** reproduces the previous translation. A computed subtree
  node count occurs in the test for a numeral and in the survey input.
* **Bound** binds that count once before the test. This alone removed
  40,488 dispatches on four successive tails. A count expression can
  contain earlier counts, so duplicating it compounds down a path.
* **Separate** counts the split, surveys each child and derives the
  parent from them. It retains both child descriptions for later uses.
* **Joint** discovers both children in a single traversal. It uses one
  shared count of undiscovered nodes, with a side tag on each pending
  spine and independent prefix and storage totals. Only left node count
  needs accumulating. Right count follows by subtracting the root link
  and left count from the exact parent count. If both spine lengths
  already account for all child nodes, both children are numerals.
  A compressed parent gets its own limb count because decrementing a
  numeral can change its width.
* **Guarded** uses Joint when the block projects a seed or applies an
  intrinsic directly to it. When only subtraction of one boundary value
  from another calls for a split, it tests the subtrahend's spine length
  first. Only length one prepares the tail. A zero cut reuses the parent
  in the cached path. Other cuts fall back to a shared count and survey.
  Division alone does not trigger a speculative split. Conflicting
  demands for a seed select the full joint survey.

The [generator](BlockPrediction.hs) tracks state and input origins
before physical slot reuse. Constructed pairs already retain their
children. Only the first split of each selected boundary value is cached.
A missing entry is zero, distinct from the pair of zero counts for an
empty tail. All metadata comes from ordinary core operations on a valid
annotated boundary.

## Space and code size

On repeated use, Guarded reduced the tape from 5,232 to 2,322 instructions
and fresh allocation from 8,766 to 1,223 cells. For subtraction the
guard adds code. The dense case grew from 1,652 to 2,065 tape instructions
while fresh allocation fell from 2,983 to 1,177 cells. For the seven-link
cut, Guarded was within 23 dispatches of Bound. Bound has the smaller
tape at 1,565 instructions.

[High-water measurements](ChildSpace.csv) include the loaded input
and collect before every dispatch allocation. They measure peak occupied
arena cells under that policy. They exclude host memory and scratch banks.
Timing runs use collection on exhaustion instead.

| Case | Input | Exact | Bound | Separate | Joint | Guarded |
|---|---:|---:|---:|---:|---:|---:|
| Dense list, cut one | 35 | 52 | 52 | 52 | 60 | 59 |
| Projections plus arithmetic | 35 | 68 | 67 | 52 | 60 | 60 |
| Two dense children | 68 | 90 | 90 | 86 | 99 | 99 |
| Wide children | 17 | 64 | 64 | 61 | 75 | 75 |

Separate remains useful when peak occupancy matters. Joint keeps both
sides' traversal state live. Guarded also costs more than Bound on the
small mixed drop case (851 versus 828 dispatches). Timing differences
of a few microseconds deserve little weight in these fixed-order runs.

## Checks and follow-up

The [driver](ChildStudy.hs) compared the serialized joint helper against
independent counts on all 2,056 trees through eight nodes and 1,024 wide
cases. The four new translations passed 7,688 serialized block comparisons
across two window configurations. The 90 benchmark rows check answers,
allocation and bank bounds, exact instruction limits and refusal one
instruction below. Every space run checks its answer under forced
collection. The [block study](BlockStudy.md) describes the five-batch
timing protocol. Reported arena time includes setup, loading and decoding.

The [tail projection study](TailStudy.md) follows consecutive projections
and measures the cost of keeping intermediate suffixes live. It tests
when the predictor can avoid a separate traversal for each suffix.

~~~sh
sh experiments/run-child-study.sh > /tmp/child.csv
diff -u experiments/ChildStudy.csv /tmp/child.csv
sh experiments/run-child-study.sh space > /tmp/space.csv
diff -u experiments/ChildSpace.csv /tmp/space.csv
sh experiments/run-child-study.sh timing > /tmp/child-timing.csv
~~~
