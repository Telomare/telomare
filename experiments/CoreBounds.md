# Can the fresh-space analysis run in the core?

This generator targets the unary-repeat reference machine. It uses the
masks and provenance plans in Core.Demand at compile time.
It emits ordinary Term values. Runtime inputs are exactly the step boundary.
No representation tag, heap identity, host size query or new primitive is
available to the generated calculation. Core.CostProgram uses Prefix with
group analysis by default. The experiment also measures two alternatives.

## Reproduce

From the repository root in the GHC environment, run the following.

```sh
out=$(mktemp -d)
ghc -O1 -Wall -Werror -isrc -outputdir "$out" -main-is CoreBounds \
    experiments/CoreBounds.hs experiments/LegacyCostProgram.hs -o "$out/check"
"$out/check"
"$out/check" "$out/reverse.cost.core"
cabal run --offline newlang -- eval "$out/reverse.cost.core" '((16,1),([1,1,1,1,1,1,1,1],1))'
```

The last command evaluates the prefix predictor for the shared reversal
workload and returns (331,57). The boundary contributes 26 to the space
bound, and the additional peak bound is 31. The corresponding step term
is `workload Fst rev` in CoreBounds.hs.

## Inductive width bound

Let M bound the longest right spine starting at any subtree of a value.
Every numeral stored anywhere inside it has at most digits(M) digits.
The whole boundary has L = 3 + 2*(|s|+|i|) logical pair nodes. This bounds
initial storage and every initial spine. A projection can inherit M, even
when the projected numeral must be recreated. Zero gets M=0. For a pair use

    M(a,b) = max(M(a), 1 + M(b))

The possible longest spine is inside either child or begins at the new
root. Even if both children point to the same entire graph, forming the
pair increases the previous maximum by at most one. After k constructions
M <= L+k. This argument applies to the step being modeled, excluding
metadata allocations in the predictor itself.

Maintain (d,T) with T=2^d and M<T. Initialize by doubling from (0,1).
At a pair select the larger child threshold. Doubling at most once suffices
since the new M is at most that threshold. All arithmetic is derived core
arithmetic. No node count of an intermediate value is needed.

## Precision choices

* Prefix checks at most two heads. Zero and a nonzero inspected head rule
  out a positive numeral. Numerals 1 and 2 are priced exactly. Remaining
  candidates use d. A false positive must still cover the ordinary pair.
* Scan runs repeat on the candidate, counts zero heads and maintains the
  same threshold. A nonzero head stops with zero. This supplies the exact
  created size for positive numerals and zero for nonnumerals. It is an
  experimental time oracle, expensive on numerals and long zero prefixes.

If a pair may compress, charge max(1,d) or the tighter price above. For F
and B take the maximum of the ordinary-pair and numeral cases. A numeral
adds no element storage, so the ordinary element caps remain conservative.
Retaining both logical children is safe only if snd separately accounts
for a possible new numeral root. With a zero left and a nonzero right,
reprice the right value and raise both F and B to cover that allocation.
This applies equally to body results, continuation fuel tails and the
final split after exhaustion. A free split charges only possible allocation.
An explicit snd costs at least one.

## Structural translation

Each translated term consumes a description and returns a description,
time, peak fresh storage and cumulative allocation. Ordinary logical values
drive all branch decisions. Pairing uses the phase-specific allocation caps
from FreshSpace.md. A repeat on fuel n runs the simulation on (0,n), one
extra spine node for the final test. Early exit stops both executions.
Only the continued description is trimmed to the static demand mask.

The group cap is computed once from the initial state by core projections.
A missing field description falls back to its whole storage cap. When a
tuple's first field is zero, its representation could be compressed. Skip
the ordinary tuple refinement there. The group rule applies only where
the selected plan proves the origin invariant. The generator emits the
public report (time, H0 + min(peak, allocation)), where H0 is the
[compressed unshared boundary size](InitialSpace.md). The test wrapper also
returns the logical output and internal counters for comparisons.

## Measurements

Each mode passed 7,206 cases against Core.Cost, including all library terms,
early stops, long zero prefixes with nonzero tails, powers of two, and
two-, three- and four-field loop states. Checks cover logical output,
time, full space, and fresh peak separately. Scan additionally matches
reference time exactly. The suite round-trips a generated cost file in
each mode and compares two evaluations with intrinsics enabled and disabled.
The larger suite uses arithmetic intrinsics to run the predictors.

At 128 iterations the following are reference-model units. Fresh excludes
the initial boundary. The no-group control uses the same prefix pricing.

| Workload | Time | Prefix time | Fresh | Prefix fresh | Without groups |
| --- | ---: | ---: | ---: | ---: | ---: |
| Shared reversal | 4767 | 4775 | 389 | 391 | 1025 |
| Distinct reversal | 5535 | 5543 | 770 | 1025 | 1025 |
| Partition | 7071 | 7978 | 390 | 393 | 1027 |
| Duplication | 1026 | 1026 | 130 | 130 | 130 |

For duplication above eight iterations the test checks resources without
unfolding the exponential logical output for equality. The reversal and
partition examples include building the list and subsequent scratch work.

The following values measure the predictor's own work under Digits, with
the same target step `snd ; repeat(go(<id,id>))` in both translations.

| Duplications | Legacy node-count implementation | Prefix |
| ---: | ---: | ---: |
| 32 | 90797 | 193352 |
| 128 | 737232 | 830214 |
| 512 | 8957447 | 3588248 |
| 2048 | 131840354 | 15473634 |

On `snd ; snd ; snd` with input numeral 2048 and zero state, Prefix cost
284649 work units and Scan cost 739548. Exact detection can be much more
expensive than the reference operation being priced. The numbers include
portable reserve calculation. The host specializes that calculation when
preparing a predictor.

## Limits

These checks are finite evidence. The argument assumes the reference
representation, correct boundary sizes and soundness of the experimental
provenance plans. A formal simulation proof is outstanding. Section 14.3
leaves prediction time unrestricted. The initial threshold takes
O(log L) rounds of growing digit arithmetic, potentially O(log² L) work
even when the target term takes constant time. The conservative initial
space reserve itself can be very loose for heavily shared trees.
Physical backend calibration and admission cutoffs remain separate issues.
