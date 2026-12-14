# Initial storage from the existing step boundary

## Implementation

Both models use the compressed size of the unshared boundary tree as the
initial reserve. The logical boundary size supplies arithmetic widths and
traversal fuel. The calculation is defined in core and specialized during
prediction. This preserves the existing boundary, schema and model units.

## What the predictor can know

For a canonical value, define C by its compressed representation.

    C(0)                  = 0
    C(positive numeral n) = digits(n)
    C(ordinary pair a b)  = 1 + C(a) + C(b)

Apply C to the **whole** boundary x = ((|s|,|i|),(s,i)). Constructing
the size pair or the data pair can itself compress a zero spine.
For example, with zero state and input numeral n, both subpairs become
numeral n+1. The reserve is 1 + 2 digits(n+1).

Every reachable cell has at least one occurrence when the input graph is
unfolded. Counting each occurrence at its compressed cost therefore covers
every permitted initial graph (§6.4). A graph with a separate cell for
each occurrence attains C. This makes C the smallest safe bound on initial
storage from the logical value alone under the current representation rules.

Compute L = 3 + 2 (|s| + |i|) as before. C can be much smaller than the
length of a logical spine. In particular substituting C for L in
`initialWidth` could underprice later numeral allocations. The compiler
uses L for that purpose and computes the final space report as

    C(x) + min(P,A)

The experiment reconstructs the old space bound by subtracting C(x) from
the new bound and adding L. The compiler uses P and A directly.
The resulting bound still reserves all inherited storage throughout the
step, even when its peak and the fresh peak occur at different times.

## Core construction and alternatives

The compiler uses `Core.CostProgram.initialSpace` on (L,x). It visits
nonempty occurrences in depth-first order, adding one per ordinary pair
and the digit count of each terminal numeral. The native helper in
`Core.Eval` observes the same traversal fuel, including for a short budget.
Only the full traversal is used for production reports.

The experiment independently checks an alternative based on savings.
The worklist in `InitialSpace.hs` starts with the entire boundary and
reserve L. Ordinary pairs already cost one unit. Each distinct occurrence
of a maximal numeral suffix n saves n − digits(n) units. The core helper
`spineInfo` gives logical length p+n, ordinary pair count p and compressed
spine weight p+digits(n). Subtracting the last from the first gives the
saving without inspecting a representation tag.

* A nonzero head proves an ordinary pair. Visit both nonempty children.
* On a zero head, apply the saving and visit only the remaining ordinary
  prefix, keeping its remaining length on the worklist. The tail numeral
  has been accounted for. Each nonempty head is a separate subtree.
* Each transition consumes at least one logical node. L transitions
  suffice. Every saving is applied once, and unvisited parts are still
  charged at their logical sizes. Early termination at any smaller
  iteration count remains sound. A transition may scan a long spine,
  so a transition limit alone gives no fixed time guarantee.

Two cheaper policies were tested. Discounting only the known size numerals
gives 3 + |s| + |i| + digits(|s|) + digits(|i|). It misses compression
inside the data. A 16-transition limit handles all three GCD inputs but
leaves about 3.20 × 10^40 units for a list of 100 copies of 2^128, where
the full reserve is 13,137. The choice of 16 was experimental.

## Results

The prepared digits predictor was simplified, printed, reloaded and
evaluated. The test confirmed that the changed GCD report preserves time
and that its new space bound covers the measured step.

| GCD input | Old space bound | C(x) | Fresh bound | New space bound | Measured peak |
| --- | ---: | ---: | ---: | ---: | ---: |
| (12,18) | 95 | 18 | 30 | 48 | 27 |
| (1000,35) | 2,117 | 30 | 42 | 72 | 37 |
| (2^128,35) | ≈6.81 × 10^38 | 267 | 393 | 660 | 273 |

The unshared oracle is the measured reference peak of identity. The
machine loads each occurrence separately. The core and native reserves
agreed with it on 4,225 exhaustive pairs of trees up to five nodes each
and 25 combinations of larger cases. These include long zero prefixes,
mixed spines, nested duplication, and very large compressed numerals.
The ordinary core evaluator with intrinsics disabled also passed 81 small
cases. The test checked that increasing the worklist budget never raised
the reserve on 105 inputs. These are finite checks.

## Cost of prediction

Median batch CPU milliseconds from three local runs with GHC -O1.
The first three columns of timings use the prepared digits evaluator.
The last calls the standalone native function directly. The executable
also prints a production column for the prepared compiler helper. The benchmark
excludes boundary construction, compilation and the remainder of prediction.

| Input | Batch | Size numerals only | 16 transitions | Full core | Native C |
| --- | ---: | ---: | ---: | ---: | ---: |
| Small GCD pairs | 100 | 0.121 | 0.170 | 0.156 | 0.011 |
| Pairs near (2^128,35) | 100 | 1.951 | 0.387 | 0.380 | 0.222 |
| Lists of about 1,024 ones | 12 | 0.024 | 0.076 | 5.992 | 0.104 |
| About 1,024 leading zero heads | 12 | 0.234 | 0.109 | 2.693 | 0.090 |
| Ten rounds of duplication | 12 | 0.026 | 0.058 | 6.428 | 0.223 |

A native traversal visits compressed occurrences, using a stack and digit
counts. It can still visit exponentially many occurrences relative to the
size of a heavily shared graph. The current host also traverses occurrences
for `nodeCount`. A host with cached sizes could incur substantial additional
work. No general efficiency bound is claimed.

The host specializes the entire reserve helper for both models.
A portable fallback may traverse a numeral logically. A preliminary
size-only variant projected a single field of `spineInfo`, allowing the
simplifier to remove its recognizable form. The final size-only control
uses threshold doubling. Tests exercise large serialized reports for both
models and both schemas.

## What extra information would buy

The sharing test builds eight levels of `<id,id>` over 31. With zero state
the boundary has a compressed 14-unit size pair, two ordinary enclosing
pairs, eight shared pairs and one 5-unit numeral. The machine peaks at
29 units while constructing this graph. Loading the identical logical
boundary with distinct occurrences uses 1,551 units. The program sees
the same values and exact sizes in both cases.

Option B could supply a trusted graph-aware upper bound to the predictor.
Separate state and input footprints can still double-count shared cells
across the two roots. A whole-boundary union bound can capture those
savings. Option C could specify who computes and validates that bound and
how it relates to a backend's representation. A backend initialization
rule with only the same logical input cannot distinguish these graphs
without additional information or a stronger representation invariant.
Neither extension is needed to resolve the numeral discrepancy.

## Reproduce

From the repository root in the GHC environment, run

```sh
out=$(mktemp -d)
ghc -O1 -Wall -Werror -Wno-name-shadowing -Wno-unused-do-bind -Wno-x-partial \
    -isrc -outputdir "$out" experiments/InitialSpace.hs -o "$out/check"
timeout 30 "$out/check"
```
