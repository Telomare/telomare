# Laws that travel with an implementation

**A law is an obligation when constructing an implementation and an
available theorem when consuming that same implementation.** The two
sides can be checked independently. Try the [runnable example](examples/surface/Lawful.surface)
from the repository root.

```sh
cabal run newlang -- check examples/surface/Lawful.surface
cabal run newlang -- types lib/Functional.surface
cabal run newlang -- types lib/Order.surface
```

## Public contracts

The [prelude](lib/Prelude.surface) declares two laws for `Functor`.

```haskell
interface Functor f where
  fmap :: (a -> b) -> f a -> f b
  law identity xs = fmap id xs === xs
  law composition p q xs =
    fmap q (fmap p xs) === fmap (compose q p) xs
```

In the second law, `p : a -> b`, `q : b -> c` and `xs : f a`.
Quantify over independent element types and arbitrary total callbacks.
Compare both results at `f c`. The proof must not need an equality test
on `a`, `b`, `c` or `f c`. In particular, a programmer cannot discharge
the obligation by supplying a comparison that always succeeds.

The prelude separates the three laws of a
partial order from the stronger promise that every pair is comparable.

```haskell
interface PartialOrder a where
  le :: a -> a -> Bool
  law reflexive x = le x x === True
  law transitive x y z requires le x y === True, le y z === True =
    le x z === True
  law antisymmetric x y requires le x y === True, le y x === True =
    x === y

interface TotalOrder a extends PartialOrder a where
  law total x y = (le x y || le y x) === True
```

Antisymmetry concludes equality of carrier values. Comparing by parity
would require a different contract, since that comparison identifies
distinguishable naturals.

### Rules at a boundary

1. Check the signatures and totality of the operations. Prove
   every declared and inherited law using the provider definitions.
   An implementation cannot assume its own pending laws. A structural
   induction hypothesis may be used only for a strict child. When a
   mapping takes implementation parameters, a recursive call must also
   pass the same witnesses in the same order to use that hypothesis.
2. A client can instantiate a public law with suitably typed values and
   total functions. Each method occurrence refers to the **same bound
   implementation** throughout that instantiation. Restricting a bundle
   to a parent preserves that identity. Two parameters of the same
   interface and type can still denote different implementations.
   A checked [composition](surface-composition.md) retains its builder
   and ordered input identities even across a module boundary.
3. A [generic implementation](surface-construction.md) can establish a
   new contract using the contracts of its inputs. A caller supplies
   evidence for the inputs, with no need to repeat the generic derivation.
4. Check the link against the actual definitions that discharged the
   obligations. Keep proof information out of executable data. A
   failed proof rejects the claim. Equality of values gives no permission
   to change the cost of executing the program.

Both laws follow `Functor` into children such as `Traversable`.
A client that genuinely needs
only a callback can ask for that callback directly.

## Mapping over a pair of functors

The [generic client](experiments/surface/obligations/Client.surface) needs
no representation of either constructor.

```haskell
nested :: Functor f -> Functor g -> (a -> b) -> f (g a) -> f (g b)
nested outer inner h = fmap outer (fmap inner h)
law nestedIdentity outer inner xs = nested outer inner id xs === xs
law nestedComposition outer inner p q xs =
  nested outer inner q (nested outer inner p xs) === nested outer inner (compose q p) xs
```

Write `F` and `G` for the two mapping operations. The proof of composition
has two steps, each justified by a different interface argument.

```text
F (G q) (F (G p) xs)
  = F (compose (G q) (G p)) xs     by outer composition
  = F (G (compose q p)) xs         by inner composition, pointwise
```

Identity works from the inside out. `G id` acts as the identity at every
input. `F id` then eliminates the remaining map. This is why a proof
system for higher-order code needs to reason about equality under a
callback. The [mapping checker](src/Surface/Typed/Mapping.hs) applies
a function to a fresh opaque argument and compares the symbolic result.
It never compares closure representations.

### How the provider earns the laws

The checker examines the actual resolved `fmap` methods, following simple
aliases to their definitions. It tries an opaque input first, which can
be enough for a method such as `fmap = fmap listOps`. For induction it
builds each constructor with fresh symbols for its fields. It records
the order of applications such as `q (p x)`. Repeated applications
to the same symbolic argument agree. An attempted inspection of an opaque
field stops the proof.

For the [binary tree](experiments/surface/obligations/Trees.surface),
the leaf case reduces to a single field. In `Fork l r` the two children
are distinct arbitrary trees. The checker may apply the two induction
hypotheses on `l` and on `r` independently. For example, two successive
maps on `l` may be combined by the composition hypothesis on `l`.
The root cannot use that hypothesis. The ordinary compiler separately
checks that the implementation terminates.

The same procedure checks `List`, `Maybe` and `Either e` in the prelude
and `Identity` in [FunctionalInstances](lib/FunctionalInstances.surface).
It checks the inherited method even if the implementation is unused. A
[tree that exchanges branches](experiments/surface/obligations/BadTrees.surface)
and a [traversal whose map loses every value](experiments/surface/obligations/BadInherited.surface)
both fail the identity obligation. A provider can also rely on previously
checked implementations when a field contains another collection.

```haskell
data Rows a = Rows (List (Maybe a))
implementation rows :: Functor Rows where
  fmap f (Rows xs) = Rows (fmap listOps (fmap maybeOps f) xs)
```

### How the client uses the laws

The checker represents an abstract callback by a path of operations.
Identity is the empty path. Composition concatenates paths. Lifting an
empty path yields an empty path when identity is declared. Composition
allows adjacent lifts by the same method and witness to combine their
paths recursively. The witness is the identity of the
parameter, so lifting `p` with `m` need not agree with lifting it with
`n`, even at the same constructor type. The driver tests that invalid
inference explicitly.

These rules suffice for this example. A different normal form is a
proof failure, which need not mean that a concrete counterexample exists.

## A semilattice from a total order

```haskell
least :: TotalOrder a -> a -> a -> a
least order x y = if le order x y then x else y

law symmetric order x y = least order x y === least order y x
```

The client proves associativity, commutativity and idempotence, the
three [semilattice](lib/Algebra.surface) equations. An arbitrary Boolean
callback would provide no basis for the first two conclusions.

For `ascending` and the [alternative orders](lib/OrderInstances.surface) the
[interface checker](src/Surface/Typed/Interface.hs) generates ordinary
Boolean proof obligations for arbitrary arguments. It compares the
results of `le` as Booleans. Antisymmetry compares the original values
using equality at the carrier type.

For the abstract client the [equation checker](src/Surface/Typed/Equation.hs)
considers every way the inputs could coincide. For each partition it
enumerates all predicate tables on the distinct values. It keeps a table
only if every declared and inherited axiom holds for every assignment
on those values. The client conclusion must hold whenever its premises
do. With `PartialOrder`, two distinct incomparable inputs give a
counterexample to `symmetric`. Each call selects its second argument.
Adding totality rules out that table.

This check is exhaustive. Any counterexample on a larger domain would
still be a counterexample on the inputs alone. Selection cannot produce
a fresh carrier value, and restricting predicates preserves universal
axioms. The same argument would fail if the client could do arithmetic.

The same abstract derivation links with ascending and descending
natural orders. Picking the lesser of `x` and `2` yields the numeric
minimum in one link and maximum in the other. The client proof never
chooses which order is conventional.

## Running the regression checks

From the repository root with GHC available, run

```sh
runghc -Wno-x-partial -isrc experiments/surface/CheckObligations.hs
```

The [driver](experiments/surface/CheckObligations.hs) uses the normal
compiler for all proofs. It evaluates the
[linked application](experiments/surface/obligations/Run.surface) on
eight inputs with each natural order. It expects eight rejections.

| Rejected case | Missing justification |
| --- | --- |
| Passing a bare callback as an order | No evidence for the supplied callback |
| Swapped tree branches | Identity |
| Losing values through an inherited map | Identity |
| Numeric equality used as an order | Totality |
| Ordering by parity | Antisymmetry |
| Cyclic comparison | Transitivity |
| Interchanging two functor parameters | Identity of the implementation |
| Returning the left operand unconditionally | Commutativity |

## Current limits

* For unconditional client equalities the [equational calculus](surface-equations.md)
  can combine laws from distinct implementations, including carrier and
  mapping laws in one proof. For instance, `fmap m (combine n (empty n)) === id`
  uses left identity for `n` and mapping identity for `m`.
* Constructor interfaces can declare either or both mapping equations.
  Recognition uses their shape, the polymorphic method signature and
  the prelude `id` and `compose`. The interface, method, binders and
  labels can have other names. There is no generic proof rule for
  `bind` or `traverse`.
* A mapping proof uses unconditional equality. Delegation to a checked
  map can work on an opaque input. Structural induction needs a visible
  data description or the built-in list shape. The checker can follow
  aliases and reduce constructors, clauses, cases and lambdas. A callback
  must reduce to a sequence of actions on its input. Opaque inspection
  and exhaustion of the symbolic budget fail the proof. Each case has
  a limit of 4,096 evaluation steps and 4,096 result nodes per side.
* Predicate interfaces use one carrier, and every method returns `Bool`.
  Generic clients use one abstract implementation. The search allows
  up to four carrier variables, twelve table entries and an estimated
  one million axiom evaluations. A binary order fits for three variables.
  Exceeding a limit rejects the proof.

* Open carrier implementations support unconditional equalities. Products
  and visible single-constructor payloads can have independent proofs
  for their fields. Each scalar proof can use one input implementation.

See [spec sections 9.10–9.16](spec.txt) for the boundary rules.
