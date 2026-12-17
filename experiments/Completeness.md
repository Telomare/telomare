# Completeness of the §12 acceptance floor

The original compiler fell short of the stated floor. The strongest
example needs no interpretation of "linear arithmetic" or of the scope
of induction. Section 12.3 explicitly promises that a tested predicate
is available in the successful branch.

    p x y = x % y == 0
    step (_, (s, i)) = (s, if p i s then (i :: (\x -> p x s)) else 0)

The compiler now accepts this annotation. Repeating the exact test uses the
same inputs, including when the divisor is zero. The prover gives the
second division the same symbolic result within that branch. The guarded
call to a function requiring p i s now succeeds as well.

## Method

From the root, build the library with `cabal build --offline lib:newlang`
and run `sh experiments/run-completeness.sh`. The script uses a temporary
copy of the prover and the [shared probe](ProverProbe.hs) to compare the
[original solver](LegacyLinear.hs), the [bounded prototype](completeness.patch)
and the [production solver](../src/Surface/Linear.hs). The three runs
share the same fact preservation, evaluation and induction code.

[Completeness.hs](Completeness.hs) checks specific derivations and an
arithmetic family with an independent exact oracle. Parser errors and
unexpected diagnostics fail the experiment. Every accepted program is
also interpreted with obligations intact on 36 pairs of state and input.
Those executions are a cross-check. The derivations and oracle determine
validity. The arithmetic family is deliberately small and biased towards
integer gaps. The rates below do not estimate acceptance of typical code.

| Test | Original solver | Bounded prototype | Production |
|---|---:|---:|---:|
| Valid targeted cases accepted | 10/11 | 10/11 | 11/11 |
| Valid affine induction cases accepted | 45/45 | 45/45 | 45/45 |
| Invalid affine induction cases rejected | 117/117 | 117/117 | 117/117 |
| Operand refinement cases accepted | 20/20 | 20/20 | 20/20 |
| False targeted cases rejected | 4/4 | 4/4 | 4/4 |
| Valid arithmetic claims accepted | 93/119 | 119/119 | 119/119 |
| False arithmetic claims rejected | 238/238 | 238/238 | 238/238 |
| Earlier obligation experiment, accepted programs | 123/664 | 123/664 | 123/664 |
| Earlier experiment, executions without violation | 17,712/17,712 | 17,712/17,712 | 17,712/17,712 |

## Where derivations stop

**Rule 1.** A function returning 1 at zero and otherwise calling itself
on the predecessor computes 1 on input 2. Pattern matching on zero
succeeds. Writing the test as `n < 1` with `decreasing n` used to fail.
Following projections to parameters misses the comparison.
The compiler now also unfolds when all arguments
are concrete trees, subject to the existing budget. It still rejects a
claimed result of 2. This check alone cannot cover all closed terms
under a fixed unfolding budget.

**Rules 2–4.** The guarded remainder example used to fail even with divisor 3.
Per-world memoization of division results by both symbolic operands
closes these cases. A branch can reuse its own result by determinism.
Reversing operands is an invalid control, witnessed by i = 2 and s = 1.
All three runs reject it. The production compiler records abstract
primitive results and resolves both operands again on lookup. The 20
refinement tests use five operations, two predicates and a split on
either operand. Reusing a result never excuses checking
preconditions or nested obligations at the new site.

**Rule 5, shape.** The first projection of a positive zero prefix on
any tree is zero. The original prover succeeded at 4096 and failed at
4097. Above the threshold the production prover retains a zero head and an
unknown tail of the correct length. This fixes one projection. A compact
prefix representation would also handle deeper projections.

**Rule 5, integer arithmetic.** For positive coefficients A ≤ B ≤ 6
and C from 0 to 16, ask whether A·a+B·b can never equal C. Boundary
sizes a and b range over all naturals since numerals realize every size.
Any witness lies in [0,C]², so enumeration classifies all 357 cases.
For example 3a+4b = 5 forces b to be 0 or 1, and neither leaves a
multiple of 3. Eliminating variables can forget these divisibility
conditions even when each individual inequality has been tightened.

The prototype takes one variable with a proved upper bound at most 16
from a nonpositive-coefficient inequality. It substitutes every value
from zero to the bound and requires a contradiction in every case.
The bound follows from nonnegativity of all other variables. Substitution
matters here. Adding equality constraints and allowing the same solver
to choose its elimination order left all 26 misses in an initial trial.
One split can cost up to 17 additional solver calls. The larger control
20a+21b = 379 is impossible since b must equal 19 modulo 20 but b ≤ 18.
Both earlier versions miss it. Increasing the cutoff simply moves this
boundary. The production solver proves it by exact equation elimination.
For systems without equations, it can enumerate finite slack values
of an active bound even when the variables have no known upper limits.
See the [proof](../proofs/linear-arithmetic.md) and the independent
[20,000-system comparison](../test/linear/LinearChecks.hs).

**Rule 6.** Consider the following program.

    ones 0 = 1
    ones (_ : xs) = ones xs
    step (_, (s, i)) = (s, (ones i :: (\r -> r == 1)))

The base case is immediate. The sole recursive result satisfies the
same equality by structural induction, with no precondition needed.
All three runs accept the annotation with or without the explicit
summary `ones n ensures \r -> r == 1`. When comparison splits the world,
the prover can return to the state before the split and try the original
expression as a postcondition. See the [obligation proof](../proofs/obligations.md)
for the capture and descent requirements.

For the generated family, f returns b on zero and adds d to the result
on the tail. Its length on a spine of length n is b + dn. We compare
that length to a + cn by equality and greater-than-or-equal, varying
all four coefficients from 0 through 2. The two coefficient comparisons
are necessary and sufficient for each claim over all naturals. For the
45 valid claims the harness also checks that the generated core step
equals the step with the annotation omitted.

## Recommendation

1. Keep the §12.3 regression cases for deterministic result sharing,
   operand refinement, branch isolation and fully known calls.
2. Keep inferred and explicit versions of result equality in the suite.
   Broader invariant discovery remains an extension.
3. Keep the full rule 5 guarantee for the linear facts available in a
   world. Measure worst-case elimination costs before tuning the search.
4. Distinguish a failed derivation from exhausted compiler resources in
   diagnostics. A fixed resource cutoff cannot itself define mathematical
   derivability. The experiments establish specific gaps, not a complete
   characterization of every rule or a proof of prototype soundness.
