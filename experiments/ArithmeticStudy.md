# Sharing the arena arithmetic charges

The [private arena rule](../arena/Backend/Arena/ArithmeticRule.hs) now
computes arithmetic charges for the [native forecast](../arena/Backend/Arena/Cost.hs),
[workspace predictor](../arena/Backend/Arena/Prediction.hs) and [portable generator](BlockPrediction.hs).
The two predictors remain experimental. Report formats and execution
limits are unchanged.

## Boundary of the rule

Each adapter supplies the root width of the input, both spine prefixes,
lengths and limb counts, and a description of the result. The rule returns
fresh cells, bank words and extra work as defined in [arena dispatch v1](ArenaCost.md).
The caller still adds the instruction tick and fresh-cell work.

* The host inspects canonical values. The workspace reads arena slots and
  retains its existing scan fuel checks and scratch failure behavior.
  Both evaluate the same formula over natural numbers.
* The portable adapter passes core expressions. Its binding operation
  shares intermediate maxima and the doubled width. This keeps the same
  let bindings as the original generator. The rule never branches in
  Haskell on a dynamic core value.
* Representation-specific logic stays local. For example, monus can
  retain an ordinary suffix for free. The generator can use a cached
  suffix width, while the workspace can inspect a tag. Physical division
  reuse and prediction fuel are separate from the logical charge.

The bank maximum includes the unsplit argument. An input of 2^64 needs
two words even though its implicit operands are 0 and 2^64−1. Multiplying
2^64 by itself requires three fresh result limbs but only two words per
bank, since the product spans two banks. Dividing 2^64 by zero produces
a compressed numeral with two limbs. Dividing it by one needs a pair
and a two-limb quotient. Both divisions charge 512 extra work units.

## Validation

[The study](ArithmeticStudy.hs) runs the arena test suite's
[nine hand-calculated examples](../test/arena/ArithmeticChecks.hs) and
[3,990 records](ArithmeticStudy.csv) across all six primitives. It covers
immediate and limb boundaries at 63, 64, 128, 192 and 256 bits, implicit
operand splitting, ordinary prefixes, wide numeric suffixes, zero divisors
and compressed results. Addition with an ordinary left operand is limited
to small right lengths because it constructs a pair per unit.

For each record it compares the old and new native charge and estimate,
then runs the isolated primitive with the predicted bank width and only
input storage plus fresh cells. Every result matched the intrinsic value
without collection. It compares both workspace implementations including
fuel and peak occupancy, retries at one tick short and at exact fuel, and
checks the portable requirements report against the workspace alternatives
and native dispatch fields. All six generated requirements terms were
structurally identical to their originals.

The [generated suite](SharedDispatchStudy.hs) also passed on 573 terms
and [9,774 records](SharedDispatchGenerated.csv). Both builds used the
integrated dispatcher. The comparison preserved workspace results, fuel
and peak occupancy across branches, aliased slots and nested repeats.

## Allocation control

[The profile](ArithmeticProfile.hs) measures 120,000 calls per variant
and family with GHC 9.12.4.20261102 at -O1. The same cyclic input stream
and checksum overhead are included on both sides. Values are prepared
before measurement. [Results](ArithmeticProfile.csv) are whole host
bytes allocated per call, rounded down.

| Input family | Original | Shared |
|---|---:|---:|
| Small numeral | 508 | 267 |
| Ordinary pair | 541 | 306 |
| Wide numeral | 12,997 | 10,494 |

These figures describe the host formula only. End-to-end performance
remains unmeasured.

## Reproduction

Run from the repository root. The runner reverses the
[integration patch](ArithmeticRule.patch) on temporary copies to recover
the three independent formulas. The integrated side uses the checked-in
sources, including the native forecast's usual limb counter.

~~~sh
experiments/run-arithmetic-study.sh
experiments/run-arithmetic-study.sh generated
experiments/run-arithmetic-study.sh profile +RTS -T
~~~
