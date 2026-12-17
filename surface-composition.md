# What evidence does composition need?

The compiler accepts [constructor-valued parameters and signed
builders](surface-language.md#interfaces-over-type-constructors).
The [composition library](lib/Composition.surface) puts those features
to use. Its functor proofs go through the existing mapping checker.

The [composed traversal](examples/surface/Composed.surface) shows how to
combine two implementations. The choice of interface matters. A pair of
functors gives a functor directly, while a pair of monads leaves a
choice about how to exchange the layers.

## Start with the failure that matters

Try to compose two copies of the list monad. After applying a continuation
to each element of the inner collection, we have `g (f (g b))`. We need
to move `f` outside `g` before flattening the two adjacent `g` layers.
We can pass that exchange as an explicit argument.

```haskell
bindNested :: Monad f -> Monad g -> (g (f (g b)) -> f (g (g b))) -> f (g a) -> (a -> f (g b)) -> f (g b)
bindNested outer inner cross xs k =
  bind outer xs (\ys -> fmap outer (flatten inner) (cross (fmap inner k ys)))
```

Both layers are lists, so let's use `sequenceA listOps listOps` for
`cross`. This is the ordinary Cartesian sequencing operation.

```haskell
chain = bindNested listOps listOps (sequenceA listOps listOps)
p x = if x == 1 then [[1]] else [[2],[3]]
q x = if x == 1 then [[1],[4]] else [[x]]
xs = [[1,2]]
```

| Expression | Result |
| --- | --- |
| `chain (chain xs p) q` | `[[1,2],[4,2],[1,3],[4,3]]` |
| `chain xs (\x -> chain (p x) q)` | `[[1,2],[1,3],[4,2],[4,3]]` |

On the left, `p` makes the choice between `2` and `3` first. Each
choice then branches on `q 1`. On the right the first position branches
on `q 1` before the second position makes its choice. Order is observable
in a list, so associativity fails. This refutes this particular recipe.
It leaves open other choices of `cross`.

A reusable contract for an exchange of layers would need to talk about
**two** constructors. A candidate is a distributive law with a uniform
`cross :: g (f a) -> f (g a)`, natural in `a` and compatible with both
units and both flattenings. The example above needs only one particular
instantiation to run. It illustrates what we lose if we accept the
callback's type as sufficient evidence of a lawful composition.

## The smallest useful positive case

The [composition library](lib/Composition.surface) defines the wrapper
and its functor together.

```haskell
data Compose f g a = Compose (f (g a))

composeFunctor :: Functor f -> Functor g -> Functor (Compose f g)
composeFunctor outer inner = implementation
  fmap h (Compose xs) = Compose (fmap outer (fmap inner h) xs)
```

The compiler infers two unary constructor parameters and one
ordinary type parameter. It
checks the method with abstract input implementations, then verifies
both mapping laws before clients can use the result. Reversing the two
layers fails the method signature.

The [Lawful example](examples/surface/Lawful.surface) uses the same
operation directly on the payload.

```haskell
nested :: Functor f -> Functor g -> (a -> b) -> f (g a) -> f (g b)
nested outer inner h = fmap outer (fmap inner h)
```

For a product the compiler can start with two independent fields.
Swapping fields of the *same* type passes the type check but fails the
identity proof. A single test value reused in both positions would
have missed this.

The [composed traversal](examples/surface/Composed.surface) proves client
equations using the public laws of an imported builder. The identity
of the resulting implementation includes the ordered identities of
its inputs, even when two input constructors coincide.

## Why the mapping proofs compose

Write `F` for `fmap outer` and `G` for `fmap inner`. The
[equational calculus](surface-equations.md) checks equality of total
functions by applying them to a fresh argument.
Each of the prelude's two universally quantified mapping laws therefore
has a function form. Applying the function form to an arbitrary value
recovers the original law. In the other direction we use extensionality.

```text
F id                 = id
compose (F q) (F p)  = F (compose q p)
```

The two proofs now fit on a few lines.

```text
F (G id) = F id = id

compose (F (G q)) (F (G p))
  = F (compose (G q) (G p))     by outer composition
  = F (G (compose q p))         by inner composition under F
```

The second step works because an equation can replace a subterm inside
an application. The callback itself is that subterm. This use of
extensionality is for reasoning about results only. It grants no
executable comparison of functions and no equality of costs.

## What does Applicative promise?

`Applicative` inherits the mapping laws and provides signatures for
`pure` and `liftA2`. To justify either of the following equations for
a composition by applying it at each layer, the caller would need
evidence for that equation from both layers.

```haskell
fmap m h (pure m x) === pure m (h x)
liftA2 m h (pure m x) (pure m y) === pure m (h x y)
```

Neither equation is part of the [interface](lib/Prelude.surface).
For the second, the compiler accepts this counterexample.

```haskell
implementation discard :: Applicative Maybe where
  fmap = fmap maybeOps
  pure = Just
  liftA2 _ _ _ = Nothing
```

`liftA2 discard (+) (pure discard 2) (pure discard 1)` gives `Nothing`.
`pure discard (2 + 1)` gives `Just 3`. Requiring the second equation
would therefore change which implementations qualify.

## Run the composed traversal

```sh
newlang check lib/Composition.surface
newlang check examples/surface/Composed.surface
printf '0\n2\n' | newlang stream examples/surface/Composed.surface
```

The client combines `List` and `Maybe`. The two results are
`([1, 4], 5)` and `([3, 4], 7)`. The [CLI tests](test/cli/Typed.hs)
also reject a map that loses a layer and a product map that swaps
fields of the same type.
