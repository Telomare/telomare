# Surface language design recommendation

**Make a derived instance an ordinary named definition.** Let its author
choose a data description once and leave the field operations open. This
gives a caller a short way to pick a policy, and gives the data author
control over which choices the caller can make.

The [compiler guide](surface-language.md) describes the implementation
of the first five decisions below and includes runnable `.surface` programs.
The [principles in the spec](spec.txt) and the [calculus](surface-calculus.md)
explain the design. This document records the original prototype studies.
The [lexical defaults study](surface-defaults.md) explores how a client
can choose implementations once for several generic operations.
The [constrained mapping study](surface-constrained.md) compares the
evidence needed to map lists, ordered sets and unordered collections.
The [interface proof guide](surface-obligations.md) explains how the compiler
checks functor and order laws and uses them in generic client proofs.
The [implementation construction guide](surface-construction.md) builds
a lawful product from two abstract monoids and measures what survives
specialization.
The [composition study](surface-composition.md) tests a higher-kinded
wrapper and reuses the carrier equation solver for laws about functions.
The [equational calculus](surface-equations.md) replays proofs of
those function equalities from the original pointwise laws.

## Try it

For the integrated compiler, start with the [command-line examples](surface-language.md#run-a-program).
The commands below reproduce the earlier standalone preview.

From the repository root with GHC available (for example in `nix develop`),
run the [preview](experiments/surface/Try.hs) on
[Compare.surface](experiments/surface/syntax/Compare.surface).

```sh
client=experiments/surface/syntax/Compare.surface
runghc -Wno-x-partial -isrc -iexperiments/surface experiments/surface/Try.hs "$client"
runghc -Wno-x-partial -isrc -iexperiments/surface experiments/surface/Try.hs "$client" compareFields 1 3
runghc -Wno-x-partial -isrc -iexperiments/surface experiments/surface/Try.hs "$client" checkFields 0 2
```

The first command prints the client interface. The other two each print
`(False, True)` for different reasons. Here are the relevant definitions
from [Edits](experiments/surface/syntax/Edits.surface) and its client.

```haskell
data Edit a = Keep | Set a | Replace a a
```

```haskell
equalEdit = equal (structure Edit)
parity x y = (x % 2) == (y % 2)
positive x = x > 0

exact = equalEdit (==)
byParity = equalEdit parity
allPositive = every (structure Edit) positive
anyPositive = some (structure Edit) positive

compareFields x y = (exact (Set x) (Set y), byParity (Set x) (Set y))
checkFields x y = (allPositive (Replace x y), anyPositive (Replace x y))
```

One and three differ but are both odd. Of the fields zero and two, only
the second is positive. The preview also measures the compiled step and
checks the generated Reference bounds. For `compareFields 1 3` on this
checkout the measured time and space are 658 and 19, bounded by 718 and 28.
These are model units for the whole step, including its input wrapper.
The preview evaluates the standard cost report before simplification.

For a failure, run the first command on
[BadField.surface](experiments/surface/syntax/BadField.surface). The
client supplies zero where a divisibility test requires a positive
divisor. The diagnostic identifies the second argument to `Replace`.

```sh
runghc -Wno-x-partial -isrc -iexperiments/surface experiments/surface/Try.hs experiments/surface/syntax/BadField.surface
```

## Why stop binding at `equalEdit`?

The inferred type is more general than the usual equality instance.

```text
equalEdit : (a -> b -> Bool) -> Edit a -> Edit b -> Bool
```

It relates edits over *different* field types. Nothing in the library
requires them to coincide. Supplying `(==)` ties them together. A client
can name both `exact` and `byParity` at the same type, use them in one
expression, and import a third comparison without changing either. An
equality law would be an additional promise about the chosen policy.
The type alone admits an arbitrary relation.

The programmer defines the generic operation once. This is the complete
[Equality library](experiments/surface/syntax/Equality.surface).

```haskell
equal = derive unit both choice named

unit _ _ = True
both f g (x,y) (u,v) = f x u && g y v
choice f _ (L x) (L y) = f x y
choice _ g (R x) (R y) = g x y
choice _ _ _ _ = False
named _ f = f
```

`structure Edit` describes one visible layer using empty payloads,
products, alternatives and names. `derive` gives an interpretation of
those four forms. The field operation fills every occurrence of the
parameter. The library decides how to combine results and whether to
inspect a second field. [Every](experiments/surface/syntax/Every.surface)
and [Some](experiments/surface/syntax/Some.surface) choose different
answers on empty payloads and different ways to combine fields.
Adding `Some` required only a library and an import. No new compiler
rule, source transformation or global instance search was needed.

A class-like interface can group operations and laws. Its instance can
supply those names together. Use ordinary lexical binding for selection.
The preview demonstrates the individual operations. It introduces no
class declaration syntax.

## What belongs in the first implementation

1. **Open definitions and scoped hiding.** A definition may require a
   domain, a value or a statically supplied operation. Supply them in
   stages, preserve shared evaluation and erase static arguments after
   checking. Check an advertised abstract domain as a rigid name. Even
   if all current callers supply numbers, a selector on an abstract
   field cannot branch on its encoding. Check for private names escaping
   through inferred requirements as well as results.
   [Binding](surface-binding.md) · [Scope](surface-capture.md) ·
   [Selector test](experiments/surface/CheckRelations.hs)
2. **Local inference and explicit public promises.** Infer ordinary
   rank-one types and retain guarded obligations across partial application.
   A missing pattern in `first` can infer a nonempty requirement. A use
   guarded by a nonempty test discharges it. A complete public signature
   with no precondition promises every input of that domain. Reject an
   implementation that silently narrows it. Keep inferred private facts
   private unless the author publishes them.
   [Contracts](surface-contracts.md) · [Callbacks](surface-callbacks.md) ·
   [Refined fields](surface-refinement.md)
3. **One structural interface.** Generate a finite description once per
   declaration. Check each library at arbitrary component domains. Infer
   independent input and output types where the handlers permit them.
   When the handlers ignore too much to determine their interface, ask
   the library author for one signature. A client need not resolve that
   ambiguity at every use.
   [Description](surface-structure.md) · [Inference](surface-inference.md) ·
   [Mapping](surface-mapping.md) · [Syntax](surface-syntax.md)
4. **Explicit access to representation.** Exporting `Edit` grants access
   to a domain. Exporting `structure Edit` also grants the ability to
   inspect its cases, fields and labels. A provider can derive `equalEdit`
   privately and export just the operation alongside public builders.
   This leaves the client free to choose its field comparison and the
   provider free to change its layout within the published promises.
   [Modules](surface-modules.md) · [Public laws](surface-laws.md)
5. **One rule for structural recursion.** Elaborate recursive equations
   to `descend`. The step receives children in a fresh domain, a way to
   retain each original subtree and a way to recurse on a child with
   changed arguments. It cannot promote an arbitrary tree to a child.
   This permits short circuiting. Folds and recursion by decreasing rank
   can be library definitions. Preserve rank evidence for fuel analysis
   and recheck the specialized code with the existing compiler.
   [Descent](surface-descent.md) · [Measured recursion](surface-measure.md) ·
   [Callback contracts](surface-dependent-callbacks.md)

## Which promises should travel across a boundary?

Start with what a client must prove. Each additional observation limits
the available replacements. The experiments support the following choices
as optional, independently checked extensions.

| Client need | Sufficient promise | What can still change |
| --- | --- | --- |
| Know the answer on public builders | [Equations](surface-laws.md) | Layout and evaluation strategy |
| Reason about every valid input | [Coverage](surface-client-laws.md) or a [generated domain](surface-generated.md) | Private states outside the valid domain |
| Recover public cases and arguments | [Unambiguous cases](surface-cases.md) with checked [projection and rebuilding](surface-views.md) | Internal field duplication and order |
| Read data saved by another provider | [Agreement across writers and readers](surface-persistence.md) | In-memory representation |
| Supply a partial predicate | [Permitted calls](surface-permissions.md) and [answer facts](surface-answers.md) | Redundant calls and independent ordering |
| Rely on a particular traversal | [Call limits](surface-field-use.md) for counts or [ordered laws](surface-order.md) for traces | Details outside the published limit or trace |

For example, a comparison on `x` and `y` requires `x + y > 0`. A True
answer establishes `x > 0`, so a library may then compare `x` with zero.
Publishing that condition admits a provider that caches the first answer.
It excludes one that speculatively compares `x` with zero before learning
the answer. Both could give the same result on total predicates. Conversely,
a provider could obey every permission and return the wrong Boolean.
Publish both promises when the client needs both.

[Structural induction](surface-induction.md) can establish equations once
for a whole library, including [functor laws](surface-functor-laws.md).
Keep those equations symmetric. Before optimizing, check the source as
written, then check the replacement in the same caller and apply the
caller's resource requirements. In the [fusion study](surface-fusion.md)
one rewrite reduced measured space from 77 to 60 while raising the Digits
space bound from 182 to 185. Ship the chosen step with its own predictor.

## Scope and verification

The [preview front end](experiments/surface/Preview.hs) loads sibling
`.surface` files. Use one nonrecursive declaration with one parameter,
fields of that parameter, one `derive` binding per closed library and
simple client definitions in dependency order. To run a binding, supply
zero or more natural arguments and return naturals, Booleans or pairs.
This fragment handles direct positivity requirements. The other studies
exercise recursion, abstraction and proofs with their own drivers.
They do not form a single general-purpose parser or proof checker.

The design deliberately leaves out runtime packages of fresh types,
functions stored in data, unrestricted recursion and general compile-time
execution. The prototype establishes neither completeness of inference
nor a general representation-independence theorem. Its abstraction claim
concerns functional observations through the interface. Encoded host state
and measured costs can still distinguish representations.
Proof performance also depends on how inputs are presented. One
[measured recursion example](surface-measure.md#why-normalize-the-input)
originally needed explicit numeral normalization. The compiler now checks
both input forms.

Run the [suite](experiments/surface/check.sh) from the repository root
with Bash and the project's GHC environment.

```sh
experiments/surface/check.sh
experiments/surface/check.sh --published
```

The second command includes the first run's checks and also compares
fusion reports against the final simplified predictors. The runner builds
a private CLI from this checkout, runs 28 study drivers and leaves the
existing `result` link alone. Negative tests print expected diagnostics.
Use the final pass line and exit status to judge the run.

The [calculus and study index](surface-calculus.md#8-design-tests) give
the individual arguments and their limits. The suite combines symbolic
checks with finite execution tests, including 676 selector relations,
2,401 tree pairs per equality implementation on each backend, 35 preview
results with cost bounds and 324 executions of the permission examples.
