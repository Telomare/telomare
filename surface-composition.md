# What evidence does composition need?

The compiler accepts [constructor-valued parameters and signed
builders](surface-language.md#interfaces-over-type-constructors).
The [composition library](lib/Composition.surface) puts those features
to use. Its functor proofs go through the existing mapping checker.

A separate [experiment](experiments/surface/CheckComposition.hs) finds
that the carrier equation solver can prove the same laws, plus equations
involving several methods, when partial applications carry their types.
The [programs](experiments/surface/composition) with a `.surface` suffix
run today. The `.laws` file supplies experimental hypotheses only.

## Start with the failure that matters

Try to compose two copies of the list monad. After applying a continuation
to each element of the inner collection, we have `g (f (g b))`. We need
to move `f` outside `g` before flattening the two adjacent `g` layers.
The following definition [type-checks](experiments/surface/composition/Interchange.surface).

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

Here is the [checked declaration](experiments/surface/composition/Compose.surface).

```haskell
data Compose f g a = Compose (f (g a))

composeFunctor :: Functor f -> Functor g -> Functor (Compose f g)
composeFunctor outer inner = implementation
  fmap h (Compose xs) = Compose (fmap outer (fmap inner h) xs)
```

The driver checks the declaration directly. The compiler infers two
unary constructor parameters and one ordinary type parameter. It
checks the method with abstract input implementations, then verifies
both mapping laws before clients can use the result. Reversing the two
layers fails the method signature.

[Operations](experiments/surface/composition/Operations.surface) also
checks the underlying operation independently at its payload type.

```haskell
nestedMap :: Functor f -> Functor g -> (a -> b) -> f (g a) -> f (g b)
nestedMap outer inner h = fmap outer (fmap inner h)
```

For a product the compiler can start with two independent fields.
Swapping fields of the *same* type passes the type check but fails the
identity proof. A single test value reused in both positions would
have missed this.

The [composed traversal](examples/surface/Composed.surface) proves client
equations using the public laws of an imported builder. The identity
of the resulting implementation includes the ordered identities of
its inputs, even when two input constructors coincide.

## One small equational experiment

Write `F` for `fmap outer` and `G` for `fmap inner`. Equality of total
functions in this experiment means pointwise equality of their results.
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

The [driver](experiments/surface/CheckComposition.hs) uses the actual
resolved operation bodies and method signatures. It reads the
[function equations](experiments/surface/composition/Constructor.laws)
as explicit hypotheses. It does **not** automatically derive their
point-free forms from arbitrary quantified laws.

1. Expand the candidate method, leaving every input operation opaque.
   Key a selector by its declaring method and its bound witness.
   Preserve that witness through checked parent projections.
2. Give each method occurrence fresh type variables and check each
   application by unifying the function type with `argument -> result`.
   Resolve both sides together. Keep the two constructor parameters rigid.
3. Represent a term as its type paired with a variable, a constant or
   an application of two similarly typed terms. Only rule variables are
   matchable. Goal variables and witness names remain rigid. The schema
   `fmap id === pure` fails type checking before search.
4. Send those trees to the existing bounded
   [carrier equation solver](src/Surface/Typed/Equation.hs). It can
   instantiate an equation inside a context and search from both sides.
   It has no rule for `Compose`, `Functor`, `pure` or `liftA2`.

For this fragment the solver only needs first-order matching of typed
trees. In particular, `compose` remains a constant, so the solver
doesn't have to guess a function from its behavior on an input.

| Goal | Evidence used by the study |
| --- | --- |
| Mapping identity | Identity from each layer |
| Mapping composition | Composition from each layer |
| `fmap h (pure x) === pure (h x)` | This equation from each layer |
| `liftA2 h (pure x) (pure y) === pure (h x y)` | This equation from each layer |
| Opposite monoid | The original associativity and unit equations |

All four constructor equations also pass for three layers. Removing a
needed mapping law from either layer, or supplying it from a different
witness at the same type, blocks the corresponding proof. The last row
uses the ordinary monoid declarations directly and reverses the two
arguments of `combine`.

## What does Applicative promise?

Today's `Applicative` inherits the mapping laws and provides signatures
for `pure` and `liftA2`. The last two constructor equations in the table
are **additional assumptions**. Each one suffices on its own at both
layers to prove its composite version. The solver cannot prove either
from the other three equations in this experiment. Failure of bounded
search alone says nothing about logical independence.

For the `liftA2` equation we have a concrete
[counterexample](experiments/surface/composition/Counterexample.surface)
accepted by the compiler.

```haskell
implementation discard :: Applicative Maybe where
  fmap = fmap maybeOps
  pure = Just
  liftA2 _ _ _ = Nothing
```

`liftA2 discard (+) (pure discard 2) (pure discard 1)` gives `Nothing`.
`pure discard (2 + 1)` gives `Just 3`. The proposed extra obligation
would change which implementations qualify. The proof experiment never
adds that assumption to the installed interface. These two sample laws
also leave other applicative obligations unexplored.

## Follow-up

1. The [equational calculus study](surface-equations.md) now derives
   function equalities from the pointwise laws. It compares the two
   type representations and tests why a proof must fix the advertised
   types before expansion. This is still a separate experiment.
2. Defer general monad composition until the language can state and
   check the exchange laws. An explicit function like `bindNested`
   remains useful without claiming it constructs a lawful monad.

## Reproduce

Run from the repository root.

```sh
runghc -Wno-x-partial -isrc -iexperiments/surface experiments/surface/CheckComposition.hs
```

The driver checks the declaration, the independent payload method,
the proof cases and their negative controls. It also
executes the [nested list/option client](experiments/surface/composition/Client.surface)
and both counterexamples on inputs zero through seven. The interchange
example uses a fixed input internally. The standard surface study runner
discovers this driver automatically.

For the [packaged client](experiments/surface/composition/Client.surface)
and the [direct operations](experiments/surface/composition/Direct.surface)
the generated core terms were identical at 2,159 nodes, as were their
standard Reference predictors. The driver compares the core term, model
and schema that determine the predictor. This is a check on this example.
The mapping equations alone say nothing about execution cost.
