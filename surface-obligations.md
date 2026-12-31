# Laws that travel with an implementation

**A law is an obligation when constructing an implementation and an
available theorem when consuming that same implementation.** The two
sides can be checked independently. Try the [runnable example](examples/surface/Lawful.tel)
from the repository root.

```sh
cabal run telomare -- check examples/surface/Lawful.tel
cabal run telomare -- types lib/Functional.tel
cabal run telomare -- types lib/Order.tel
```

## Public contracts

The [prelude](lib/Prelude.tel) declares two laws for `Functor`.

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

The [nested map in Lawful.tel](examples/surface/Lawful.tel) needs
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
callback. The [checker](self-host/Symbolic.tel) applies
a function to a fresh opaque argument and compares the symbolic result.
It never compares closure representations.

### How the provider earns the laws

A law of an implementation is proved with its actual `fmap`, for arbitrary
callbacks and values. A method such as `fmap = fmap listOps` uses the law of
`listOps`. For a recursive one the [compiler](self-host/Mapping.tel) checks the
shape of the definition. Each clause has to rebuild the constructor that it
matches. It copies a field, applies the callback to it, maps it with a checked
implementation, or calls itself on it. The last is allowed only for a field of
the same type, and with the same arguments.

By induction on the tree, a function of this shape satisfies both laws. For the
`Trees` example in the [typed tests](test/compiler/Typed.hs), the two children of
`Fork l r` are such fields. The compiler separately checks that the
implementation terminates.

The same procedure checks `List`, `Maybe` and `Either e` in the prelude
and `Identity` in [FunctionalInstances](lib/FunctionalInstances.tel).
It checks the inherited method even if the implementation is unused. The
`Mirror` test exchanges the branches of a tree and `InheritedMap`
discards every element of a list. Both fail the identity obligation.
A provider can also rely on previously checked implementations when
a field contains another collection.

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
`n`, even at the same constructor type. The `Interchange` test checks
that the compiler rejects that inference.

These rules suffice for this example. A different normal form is a
proof failure, which need not mean that a concrete counterexample exists.

## A semilattice from a total order

```haskell
least :: TotalOrder a -> a -> a -> a
least order x y = if le order x y then x else y

law symmetric order x y = least order x y === least order y x
```

The `symmetric` law expresses commutativity. Together with associativity
and idempotence it gives the three [semilattice](lib/Algebra.tel)
equations. An arbitrary Boolean callback would provide no basis for
commutativity or associativity.

For `ascending` and the [alternative orders](lib/OrderInstances.tel) the
[checker](self-host/Promises.tel) generates ordinary
Boolean proof obligations for arbitrary arguments. It compares the
results of `le` as Booleans. Antisymmetry compares the original values
using equality at the carrier type.

For the abstract client the compiler replaces the values by their **ranks**,
arbitrary natural numbers compared with `<=`. Any finitely many values of an
ordered type can be numbered this way, and a client can only compare its
inputs and select among them. So an equation that holds for all ranks holds for
every total order. The ordinary arithmetic rules then prove `symmetric`: if
neither input is less than the other, they are equal.

This works for one total order at a time. An interface is recognized as one by
its laws, not by its name. With `PartialOrder` two distinct inputs can be
incomparable. Each call then selects its second argument, and the law fails.
The same argument would not hold if the client could do arithmetic on values.

The same abstract derivation links with ascending and descending
natural orders. Picking the lesser of `x` and `2` yields the numeric
minimum in one link and maximum in the other. The client proof never
chooses which order is conventional.

## Running the regression checks

Run `sh self-host/check.sh typed` from the repository root. The
[typed suite](test/compiler/Typed.hs) runs [Lawful.tel](examples/surface/Lawful.tel)
on four inputs with both natural orders. It also checks the diagnostics
for invalid implementations and client claims.

| Rejected case | Missing justification |
| --- | --- |
| Passing a bare callback as an order | No evidence for the supplied callback |
| Swapped tree branches | Identity |
| Losing values through an inherited map | Identity |
| Numeric equality used as an order | Totality |
| Ordering by parity | Antisymmetry |
| Cyclic comparison | Transitivity |
| Interchanging two functor parameters | Identity of the implementation |
| Proving symmetric selection with a partial order | Totality |

## Current limits

* An unconditional equation can combine laws of several implementations. See
  the [guide to equations](surface-equations.md).
* Mapping laws are recognized by their shape, the type of the method and the
  prelude `id` and `compose`. Interface, method and binders can have other names.
  There is no rule for `bind` or `traverse`.
* A recursive map must have the shape described above. One that uses an
  accumulator, or that computes a field in another way, is rejected even if it
  satisfies the laws.
* Laws about the results of predicates are proved with ranks for a single total
  order, and otherwise by search among the laws of the interface.
* If an arbitrary input is not enough, the compiler tries each constructor of the
  first data argument, and then of its fields. It stops at 64 cases.

See [spec sections 9.10–9.16](spec.txt) for the boundary rules.
