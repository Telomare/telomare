# Collective storage under the digits model

## Implementation

The reference and digits models share the field groups and fixed-point
proof search in `Core.Demand`. The digits predictor uses **Recurrent**.
It analyzes the selected instructions and skips group construction for
syntactically one-shot repeats. The reference predictor continues to
consider all repeats. Both retain conservative bounds if a proof fails.

Run `sh experiments/run-digits-demand.sh` from the repository root in the
GHC environment. The driver builds directly against the compiler. It
checks that Recurrent emits the default digits wrapper and uses
`measureFreshFor Digits` to check the peak independently of the reserve.

## What an intrinsic must describe

For each result track possible origins of (1) all reachable cells and
(2) the union of cells reachable from heads along the right spine.
These sets serve different purposes. A new list node changes the first
set. A new element stored in a list also changes the second. A zero head
carries no storage. A fresh numeral has no nonzero heads, but when used
as an element the whole numeral counts.

Let A and E be the respective sets for the left argument a. New means an
allocation outside the initial group. It is a reason to reject a required
containment claim, never evidence of sharing across calls. The following
rules follow the paths in `Core.Cost.primCV` on arbitrary trees.

| Operation | Whole result | Head union | Reason |
| --- | --- | --- | --- |
| add | A plus possible New | subset of E | Reuse a, prepend zero heads, or create a numeral |
| monus | A plus possible New | subset of E | Drop a prefix, possibly creating a new numeral tail |
| mul, lt, eq | possible New | empty | Always a numeral |
| divmod remainder | A plus possible New | subset of E | Reuse a or drop a prefix |
| divmod quotient | possible New | empty | Always a numeral |
| divmod pair | A plus possible New | E plus possible New | A positive quotient is itself a fresh head |

If the right operand is provably zero, add and monus return a unchanged.
For divmod by zero construct the abstract pair (0,a). Preserve the
existing conservative rule for projecting its tail because compression
can create a fresh numeral. For example, using the remainder as a whole
list can preserve its old *elements*. Inserting that remainder as a single
element may instead move a freshly allocated root into the group.

`Core.Demand` runs these rules on `compile True h`, which handles
longest primitive matches and nested compositions. Structural rules keep
the existing branch joins, zero-trip alternatives and loop closure.
The proof search tries tuples of arity two through four, initially covering
elements. References to a whole field require pinning it and rechecking.
The existing runtime refinement also needs sufficient tuple detail and
guards against compression. The existing masks and local price rules are
unchanged.

## Measurements

All numbers below are **fresh** peak storage units. The initial boundary
reserve is identical across variants. Each workload builds its source
during the step, processes it, then does scratch work. The 128-step cases
use repeated references to one fresh item except for the distinct control.

| Workload | Measured | Groups off | Opaque | Recurrent |
| --- | ---: | ---: | ---: | ---: |
| Reversal by projection | 389 | 1025 | 391 | 391 |
| Reversal by monus | 389 | 1411 | 1283 | 392 |
| Move head through add with zero | 389 | 1025 | 1025 | 392 |
| Nested monus | 389 | 2041 | 1913 | 392 |
| Filter with lt | 258 | 267 | 258 | 258 |
| Divmod tail | 389 | 391 | 391 | 391 |
| Distinct equal items | 770 | 1025 | 1025 | 1025 |
| Insert newly computed products | 642 | 769 | 769 | 769 |

Opaque applies the structural analysis but lets any intrinsic result
contain input cells and new allocations anywhere. This isolates the
benefit of operation-specific facts. Gains in Opaque can come from
another loop, such as the producer. A successful proof does not always
tighten a bound. The distinct-items control must not deduplicate equal
values. The experiment also checks rejection of fresh insertions for
all six operations, extracted quotients and remainders, a conditional
fresh branch and a nested construction.

### Differential checks

The 24,640 cases cross 112 loop bodies, five initial shapes, four fuel
values and eleven data values. The cases include zero trips, early exit,
mixed spines, nested repeats, and both sides of numeral digit thresholds.
All four policies agreed with the measured logical output, covered time,
space, allocation and the fresh peak, and left the predicted time and
allocation unchanged. Against Off, both precise policies tightened 147
cases and left 24,493 equal. Opaque left all equal in this grid. No
policy produced a looser bound here. These checks are finite evidence.

### Cost and applicability

Transfer applies the precise rules to all repeats. Recurrent skips
`KRepeat (KPair KZero body)` as a group candidate. Its flag is always
zero, so there can be at most one trip. These operations still take part
in the enclosing loop's flow analysis.

The following costs are modeled Digits work of the simplified diagnostic
wrapper, including the portable reserve and spine helpers. They are not
host CPU timings. The prepared evaluator can accelerate these helpers.
The five example rows each use one input, so they measure applicability
on those inputs only.

| Workload | Off | Transfer | Recurrent |
| --- | ---: | ---: | ---: |
| counter | 10506 | 10506 | 10506 |
| gcd | 310984 | 314723 | 310984 |
| sumlist | 837980 | 853847 | 837980 |
| tree | 578657 | 631392 | 580067 |
| shapes | 31257 | 37798 | 31868 |
| Reversal by projection | 3081895 | 3128059 | 3128059 |
| Filter with lt | 3973924 | 4099136 | 3984040 |
| Reversal by monus | 4038698 | 4090885 | 4090885 |

No surface example showed a tighter bound here. Recurrent retained the
128-step gains while reducing the extra cost of one-shot conditionals.
It still adds work in some cases. For example, the tree input saw no
precision change and the predictor grew by 7,106 term nodes.

## Regression coverage

The regular suite checks the default policy on a monus reversal with
shared and distinct items, including a serialized predictor. It also
checks rejection of fresh insertions and skips group setup for one-shot
loops. The experiment retains Off, Opaque and Transfer as controls for
comparing precision and cost with the deployed policy.
