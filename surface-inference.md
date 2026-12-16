# Inferring structural operations

Design experiment, 2026-12-15. This tests the open definitions in
[the structure proposal](surface-structure.md). The compiler still implements
the earlier language. The [prototype](experiments/surface/Families.hs) uses its
lexer and parser and runs a separate inference pass on selected definitions.

**Recommendation.** Give the checker the shared `Algebra` interface once.
Infer the indices of a description with its family held abstract. For a
library implementing the interface, try to reconstruct the family from
the handlers and then check the whole interface with arbitrary domains.
When reconstruction is inconclusive, accept one family signature at the
library boundary. A client uses the checked signature.

## 1. Who needs to know what?

| Author | Supplies | Checker recovers |
|---|---|---|
| Designer of the structural interface | The signatures of unit, both, choice and named in terms of K | Each use of the polymorphic handlers gets fresh domain arguments |
| Data author | Constructors, fields and recursive positions | The operation on the entire layer |
| Library author | Implementations of the four handlers and their association with the interface | The family in the four tested libraries, subject to a fresh check |
| Caller | A library and operations for the fields and recursive positions | The specialized result when those operations constrain it |

The first row matters. The checker knows that `both` is polymorphic in
two independent domains. It does **not** discover this higher-rank
requirement from six unannotated positional arguments. A generated
description gets the context from the declaration rule. A handwritten
one can request the same interface by name. The experiment supplies this
context directly.

## 2. An abstract family while checking a description

Use the [tree description](experiments/surface/TreeLayer.surface) as written.
Hold K rigid and introduce fresh unknowns for the field and child operations.
Use one unknown per parameter, shared by all its occurrences. In contrast,
instantiate the declared inputs of both, choice and named afresh at each use.

```
both field child              : K (A × R)
both child (both field child) : K (R × (A × R))
named "Leaf" unit             : K 1
named "Node" (...)            : K (R × (A × R))
choice (...) (...)            : K (1 + (R × (A × R)))
```

After generalizing the remaining independent unknowns, the residual
signature under `Algebra K` is

```
[A domain, R domain, field : K A, child : K R] K (1 + (R × (A × R)))
```

The experiment also infers `K (1 + (A × R))` from a list description with
different parameter names. Neither expected result is used during inference.
The checker should compare the inferred result with the advertised layer
when the definition is meant to describe an existing declaration.

Here `K A` and `K R` must agree syntactically if used interchangeably,
because the body must work for **every** K. That reasoning would be wrong
after binding a concrete family that ignores its argument. Substitute a
known family before solving the caller's ordinary domain constraints.

## 3. An unknown family while checking a library

There is a small source of information in the interface itself. For any
valid implementation these two expressions must have the indicated types.

```
both   unit unit : K (1 × 1)
choice unit unit : K (1 + 1)
```

This suggests a general rule that requires no knowledge of both or choice.

1. Instantiate each requirement's universally bound domains at unit.
   Every valid implementation has to work at this particular choice.
2. Replace each distinct application of K in the resulting signatures
   with a shared unknown. Here we get three unknowns for `K 1`,
   `K (1 × 1)` and `K (1 + 1)`. Require at least two indices with different
   outer constructors. A single observation at Nat cannot distinguish
   `D → D` from `Nat → Nat`.
3. Unify each implementation's inferred type with its modified signature.
   The first unknown connects the output of unit to the inputs of both
   and choice. This has the effect of the two applications above, and
   named also contributes constraints. No values are executed.
4. Compare the solved signatures together and check the proposed family
   against the original requirements.

For readability the table shows the required unit instantiations. The
inferred types can be more general inside the differing subtrees. U stands
for unit and W for the fixed pending-work domain.

| Library | Product result | Sum result | Recovered K D |
|---|---|---|---|
| Render | (U × U) → Text | (U + U) → Text | D → Text |
| Count | (U × U) → Nat | (U + U) → Nat | D → Nat |
| Predicate | (U × U) → Bool | (U + U) → Bool | D → Bool |
| Match | (U × U) → (U × U) → W → W | (U + U) → (U + U) → W → W | D → D → W → W |

**Reconstruction rule.** Traverse the column of inferred signatures at
each path. If at least two known outer constructors differ, insert the
formal parameter D and stop descending there. Reuse that same D everywhere.
Otherwise retain unanimous rigid atoms and recurse on matching constructors.
If a variable prevents a decision, request a declaration. Require the
resulting signature to describe a first-order operation on data.

Why this works for the restricted templates is easiest to see on two
fully known signatures. A constant constructor in a template has the same
head in both instances. An occurrence of D has different heads. Induction
on the template recovers every occurrence. This relies on transparent,
freely constructed signatures. It does not cover type-level case analysis,
equations identifying different constructors or opaque type functions.

The inferred handler types can be less informative than these fully known
instances. Treat the reconstruction as a candidate. Never fall back to
search over arbitrary signature expressions.

### A candidate is insufficient

Use fresh instantiations, independent of the temporary bindings. With P and Q now
fresh **rigid** domains, check that the library implementations can be
instantiated at all four requirements.

```
unit   : K 1
both   : K P → K Q → K (P × Q)
choice : K P → K Q → K (P + Q)
named  : Text → K P → K P
```

An implementation of both that only accepts two unit printers passes
the initial comparison. Rechecking rejects it because P cannot be unified
with unit. A printer's named handler mixed into the counter fails because
Nat and Text disagree. These checks also explain why sampling a handful
of actual client instantiations would be insufficient.

## 4. A real ambiguity

Consider a library that discards all information.

```
zero _ = 0
discard _ _ _ = 0
keep _ p = p
```

Supply zero for unit, discard for both and choice, and keep for named.
Both of the following signatures pass the full check.

```
K D = D → Nat
K D = Nat → Nat
```

The first produces an operation on the described domain. The second
produces a fixed operation on numerals regardless of the description.
These choices affect what a caller may pass. Defaulting silently to either
would decide the public API on behalf of its author.

Ask once at the library definition. For example, in provisional notation,

```
measure D : D → Nat
```

A useful diagnostic would identify the unconstrained input of the result
operation and point at the handlers that ignore it. The prototype reports
the residual unknowns. It does not enumerate possible solutions.

## 5. Cost to the language

The finite expansion in [the binding study](surface-binding.md) could
also avoid per-use annotations. It checks each generated combination at
its particular shape. The benefit of the open definition is that the
declaration and the library each have an independently checkable interface.
The unit-only product error can be reported when checking the library,
even if all current clients happen to use unit.

To test library extensibility, give the same solver an unrelated interface
with two members and no products, sums or structural interpretation.

```
bump   : K Nat          bump x   = x + 1
suffix : K Text         suffix x = append x "!"
```

The signatures Nat → Nat and Text → Text vary at both argument and result.
The solver recovers `K D = D → D` in either declaration order. Removing
suffix leaves insufficient evidence and triggers the annotation fallback.
The solver reads signatures. It contains no special cases for the handler
names. Keep **checking an explicit family** sufficient even when the
inference strategy fails.

## 6. Reproducing the experiment

```sh
runghc -isrc -iexperiments/surface -Wall -Werror -Wno-x-partial experiments/surface/Infer.hs
```

The test reads [TreeLayer.surface](experiments/surface/TreeLayer.surface),
[RenderTree.surface](experiments/surface/RenderTree.surface),
[Equality.surface](experiments/surface/Equality.surface) and
[AllTree.surface](experiments/surface/AllTree.surface). It checks the inferred tree
and list descriptions, the four families above, and application to
supplied field and child signatures. It exercises the two ambiguous
declarations, constant-family specialization, bad handlers, a mismatched
caller, an occurs check and attempted storage of code. The
[refinement study](surface-refinement.md) also checks the laws of the
predicate handlers, including Boolean conditionals.

Several limitations matter for interpreting the results.

* The test harness groups the four handler names and supplies primitive
  signatures for text append, natural addition, Booleans and Failed. It models L
  and R as sum constructors and Work as a fixed domain. It does not infer
  a hidden tree parameter inside Work.
* The clients supply operation types directly. The prototype checks
  specialization, without inferring whole programs, contracts, termination
  or the choice of an instance.
* The existing parser erases `""`, `[]` and `0` to the same expression.
  For these fixtures the prototype consults the lexer for clauses with
  one kind of literal. It rejects mixed text and numeric literals. The
  new surface AST should retain literal forms until after domain checking.
* This is a bounded reconstruction procedure. It can request an annotation
  even when other constraints would settle the matter. The examples
  establish no general completeness or principal-type result.

The [contract study](surface-contracts.md) reuses the unifier to explore
local polymorphism, refinements and obligations on calls. The
[capture study](surface-capture.md) adds a fifth family with a private
accumulator and checks the scope of the inferred interface.
