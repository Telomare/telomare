# Writing a typed surface program

Write source modules in `.surface` files. Programs compile to a step
and a predictor for the requested cost model. Saved `.core` terms
can also run directly.

## Run a program

From the repository root in the development shell, build the executable
and try the [examples](examples/surface).

```sh
cabal build exe:newlang
compiler=$(cabal list-bin exe:newlang)
"$compiler" types examples/surface/Compare.surface
"$compiler" check examples/surface/Main.surface
printf '(1,3)\n(2,3)\n(3,3)\n' | "$compiler" stream examples/surface/Main.surface
printf '3\n1\n' | "$compiler" stream examples/surface/Tree.surface --backend interpreter --cost --measure
"$compiler" build examples/surface/Main.surface -o /tmp/newlang-example
```

The comparison returns `(False, True)`, `(False, False)` and `(True, True)`.
The host prints their tree encodings `2`, `1` and `(1, 1)`. A pair
`(0,n)` is the numeral `n+1`. The tree program prints `(2, 1)` and
`(2, 0)`. The build writes `Main.core` and `Main.cost.core`.

`types` shows the public interface. The marker `[checked at use]` means
the function has an inferred type without an explicit promise that
every call at that type is safe. `check` also checks the specialized
program, if present. Libraries can
omit `step`. With `--store DIR`, `check` can
[reuse inferred types, specializations and proofs](docs/store.md#incremental-proof-checking)
for unchanged definitions. Use `ir` to see the executable first-order program after
erasure. The [prelude](prelude.md) is available in every source module.
Use `newlang types lib/Prelude.surface` to explore it.

## One declaration, several policies

[Edits](examples/surface/Edits.surface) declares the data.

```haskell
data Edit a = Keep | Set a | Replace a a
```

[Compare](examples/surface/Compare.surface) chooses a library and gives
its partial application a name.

```haskell
import Edits
import Equality

equalEdit = equal (structure Edit)
parity x y = (x % 2) == (y % 2)
exact = equalEdit (==)
byParity = equalEdit parity
```

The compiler infers `equalEdit : (a -> b -> Bool) -> Edit a -> Edit b -> Bool`.
Different fields can be related across types. The library author supplies
four handlers in [Equality](examples/surface/Equality.surface).

```haskell
equal = derive unit both choice named

unit _ _ = True
both f g (x,y) (u,v) = f x u && g y v
choice f _ (L x) (L y) = f x y
choice _ g (R x) (R y) = g x y
choice _ _ _ _ = False
named _ f = f
```

`derive` interprets the empty payload, product, alternative and constructor
name. A declaration's fields form a right-associated product, and its
constructors a right-associated sum. A singleton needs no wrapper.
`L` and `R` introduce the two alternatives of `Sum a b`. Constructor
labels have type `Text`, an alias of `List Nat`.

The compiler infers the operation family and rechecks the handlers at
independent abstract domains. If they ignore too much information, give
the `derive` binding a signature such as `forget :: a -> Nat`. In this
position its variables name the independent indices of the family.
Each ordinary field supplies an interpretation at those indices. Pass
one operation per distinct field domain, starting with bare parameters
in declaration order, then the remaining domains in first occurrence
order. A repeated field reuses the operation. For example, a declaration
with both `a` and `Nat` fields can be compared with
`equal (structure Record) compareA (==)`.

[Every](examples/surface/Every.surface), [Some](examples/surface/Some.surface)
and [Transform](examples/surface/Transform.surface) use the same interface.
They decide how to combine fields, short circuit, or rebuild results.
The compiler has no registry of instances or access to user code that
rewrites files.

## Law-constrained abstraction

A function that only needs a binary operation can take that operation
directly. A function that wants to regroup inputs needs a reason to
trust associativity. A `Semigroup` provides exactly that. A `Monoid`
also has an identity element. Both come from the [prelude](lib/Prelude.surface)
and form the basis of the [algebra library](algebra.md).

```haskell
interface Magma a where
  combine :: a -> a -> a

interface Semigroup a extends Magma a where
  law associative x y z = combine (combine x y) z === combine x (combine y z)

interface UnitalMagma a extends Magma a where
  empty :: a
  law left x = combine empty x === x
  law right x = combine x empty === x

interface Monoid a extends Semigroup a, UnitalMagma a
```

Inside the interface, `empty` and `combine` refer to the same abstract
implementation. Outside it, pass the implementation as the first argument
to each method. Exporting `Monoid` includes `Semigroup`, its methods
and its equations. The [Monoid module](lib/Monoid.surface) re-exports
the prelude declaration with `export (Monoid)`. Run
`newlang types lib/Monoid.surface` to inspect it.

The [client](examples/surface/Chunks.surface) can combine two chunks
independently, then join their results.

```haskell
chunk :: Monoid a -> a -> a -> a
chunk m x y = combine m x (combine m y (empty m))
balanced m a b c d = combine m (chunk m a b) (chunk m c d)
serial m a b c d = combine m a (combine m b (combine m c d))

law regroup m a b c d = balanced m a b c d === serial m a b c d

reduce :: Monoid a -> List a -> a
reduce = fold
```

The signature on `chunk` requests the laws needed to regroup its results.
Its body alone would infer `UnitalMagma a`. The compiler infers just
`Magma a` for `serial`, which uses only `combine`.
The same `m` works in both calls. To prove `regroup`, expand the two
calls to `chunk`, use right identity to remove
both trailing empty values, and apply associativity. A claim that
`combine m x y === combine m y x` fails. No law of `Monoid` permits
exchanging inputs.

### Adding laws and combining parents

The prelude adds commutativity to an existing operation. The
[commutativity example](lib/Commutative.surface) uses that law to prove
`reorder`. A child that only combines parents can omit the `where` block.

```haskell
interface Commutative a extends Semigroup a where
  law commute x y = combine x y === combine y x

interface CommutativeMonoid a extends Monoid a, Commutative a

law reorder m x y =
  combine (m :: CommutativeMonoid a) (combine m x (empty m)) y === combine m y x
```

The annotation asks for both parents. Right identity removes `empty`
and commutativity swaps the inputs. Changing the annotation to `Monoid a`
causes the proof to fail. Without an annotation, the compiler takes
the strongest requirement already requested by the code. If two
requirements are incomparable, name the desired child in a signature
or annotation. Adding a new child to a library cannot silently select it.

Both parents inherit `combine` from the same declaration. The child gets
one method and one associativity obligation. Overriding a method or law,
inheriting unrelated declarations with the same name, and cyclic
inheritance are errors.

You can also give a client access to just the associative operation.

```haskell
forget :: CommutativeMonoid a -> Semigroup a
forget m = m
```

The result keeps the original `combine`. Its type grants no access to
`empty` or to the commutativity law. This restriction also happens
implicitly when passing a child to a function expecting a parent.

The [program](examples/surface/Monoids.surface) chooses two ways to
combine naturals and a third for Booleans.

```haskell
implementation addition :: CommutativeMonoid Nat where
  empty = 0
  combine = (+)

implementation largest :: Monoid Nat where
  empty = 0
  combine = max
```

Now `balanced addition 4 1 2 3` gives 10 and `balanced largest 4 1 2 3`
gives 4. Replacing `(+)` with `(-)` fails the inherited associativity obligation,
even if the implementation has no callers. Implementation arguments are
static. Specialization removes the bundle and its method selections.

### Scope of equational proofs

* For an ordinary carrier, methods either all return carrier values or
  all observe them with Boolean predicates. A closed implementation names
  a data type and supplies one definition per method. Use an ordinary helper
  for multiple pattern clauses.
* `===` asserts equality and `!==` asserts inequality. Neither grants
  a runtime comparison operation. A comma-separated list of premises
  after `requires` guards an equation. For example, the [division
  laws](algebra.md#division-and-guards) require a nonzero divisor.
  Concrete proofs use numeric, Boolean or structural equality.
* An unconditional equality can use several implementations. Each use
  of a law belongs to one implementation. The checker can expand fully
  applied, single-clause local definitions with variable parameters and
  no contract. It compares functions at a fresh arbitrary input.

  ```haskell
  law twoSteps m n x = combine m (empty m) (combine n x (empty n)) === x
  law callback m = combine m (empty m) === id
  law nested f g = fmap f (fmap g id) === id
  ```

  The first proof uses left identity for `m`, then right identity for `n`.
  Swapping their units would invalidate the proof. The last proof uses
  the identity law of each map. See [how the checker replays these
  proofs](surface-equations.md).
* Guarded scalar proofs and predicate proofs use one abstract
  implementation. For predicates the checker considers
  every interpretation on the inputs that satisfies the declared laws.
  See [the order proof](surface-obligations.md#a-semilattice-from-a-total-order) for a selection function that needs
  totality to prove its result is independent of argument order.
  Proof search is bounded and can reject true equations.
* These proofs establish equality of results. They make no claim about
  equal cost. The optional [map optimizer](#optimizing-maps) checks the
  resource reports separately when running a program.
  Boolean laws, preconditions and postconditions still use the ordinary
  symbolic verifier.

## Optimizing maps

With [`--proof-opt`](docs/optimization.md#proof-directed-optimization) a mapping
method can use identity and composition laws declared with that method.
Each law enables its own transformation. For example, the prelude
`Functor` interface permits both of these replacements.

| Expression | Alternative |
| --- | --- |
| `fmap m id xs` | `xs` |
| `fmap m q (fmap m p xs)` | `fmap m (compose q p) xs` |

The same transformations are available for a generic helper with a
checked, unconditional pointwise equation. For example,

```haskell
nested f g h = fmap f (fmap g h)
law fuse f g p q xs =
  nested f g q (nested f g p xs) === nested f g (compose q p) xs
```

This licenses fusion for `nested`. Removing an identity map would need
its own equation. The [matcher](src/Surface/Typed/Optimize.hs) accepts
either orientation after [certificate replay](surface-equations.md).
The helper must take independent constructor interfaces, then a callback
and a value nested in those constructors in the same order. The proof
must work for the interfaces in the helper's signature. A stronger
assumption in a particular law cannot justify rewriting weaker calls.

The pass visits the body of `step`, including local definitions, from
the inside out. It respects shadowing of the operation, `id` and
`compose`. Fusion requires matching implementation names or matching
builder applications with the same ordered arguments. It leaves aliases
and shared intermediate results alone. At each opportunity it explores
the rewritten expression first, then the unchanged one. Each branch
matches its enclosing calls again. The compiler rechecks each proposal
from source, including contracts and termination, up to the search limit.
The [selection policy](docs/optimization.md#resource-ceilings) can choose a partial
rewrite when combining every transformation would exceed a bound.
With an explicit `--store DIR`, the compiler also records checked
whole-step equivalences. A later compilation can [reuse a rewrite](docs/optimization.md#reusing-checked-rewrites)
when its step has the same canonical Core ID as either endpoint, even if
it spells the operation differently.
When both implementations expose a traversal on the same unrestricted
argument, the compiler can also [reuse that traversal in another caller](docs/optimization.md#reusing-a-traversal-in-another-caller).
An [e-graph](docs/optimization.md#combining-proofs-with-an-e-graph) can combine several
such proofs and use equal arguments to share a traversal result.
Cost-directed searches can [reuse a saved frontier](docs/optimization.md#reusing-a-pareto-frontier)
across invocations. The compiler checks the supporting proofs' stored
links and applies the current resource limits to the recovered plans.

## Constructing implementations

Give a top-level function a signature and use `implementation` as its
body. The signature fixes the evidence available for each input and the
laws owed by the result. For example, reverse one factor of a product.

```haskell
paired :: Monoid a -> Monoid b -> Monoid (a,b)
paired m n = implementation
  empty = (empty m,empty n)
  combine (x,y) (u,v) = (combine m x u,combine n v y)

law unit m n p = combine (paired m n) (empty (paired m n)) p === p
```

The parameters name implementations. They and the result must all use
ordinary carriers or all use unary constructors.
The compiler checks every method and inherited law before use. It can
split unconditional equalities over pairs and visible, nonrecursive
single-constructor types. Each resulting scalar proof can use a different
implementation. Taking both identities from `m` would fail even if `a`
and `b` were the same type. Guarded laws, inequalities and predicate
laws are outside this open proof rule.

Use the prelude's `productMonoid` for the ordinary componentwise order.
See [constructing lawful implementations](surface-construction.md) for
the proof, a record built with `derive` and the cost of a nested fold.

## Interfaces over type constructors

An interface can abstract over the outer constructor while its methods
change the element type. Applying `f` in `f a` tells the checker that
`f` takes one type argument. A child inherits that requirement.

```haskell
interface Functor f where
  fmap :: (a -> b) -> f a -> f b
  law identity xs = fmap id xs === xs
  law composition p q xs = fmap q (fmap p xs) === fmap (compose q p) xs

data Box a = Box a
implementation box :: Functor Box where
  fmap = deriveMap (structure Box)

bothMaps :: Functor f -> f Nat -> (f Bool, f Nat)
bothMaps d xs = (fmap d odd xs, fmap d succ xs)
```

Both calls use the same implementation with different result types.
The checker verifies `fmap` for all `a` and `b` at the implementation
site. A definition like `fmap _ xs = xs` would require them to be equal.
Use `Functor (Either e)` to fix the first parameter and map the second.

Data declarations can take unary constructors, too. For example,

```haskell
data Compose f g a = Compose (f (g a))

composeFunctor :: Functor f -> Functor g -> Functor (Compose f g)
composeFunctor outer inner = implementation
  fmap h (Compose xs) = Compose (fmap outer (fmap inner h) xs)
```

The checker infers that `f` and `g` each take one ordinary type. A
parameter passed to another constructor slot inherits that requirement,
including through imports. An unused parameter defaults to an ordinary
type. A parameter cannot serve both roles. To use a partially applied
type with `Functor`, leave its final ordinary argument open. For example,
`Compose List (Either Nat)` is a unary constructor.

The structural description has one field of type `f (g a)`. The same
method can be written as
`fmap h = deriveMap (structure Compose) (fmap outer (fmap inner h))`.
Use [`Composition`](lib/Composition.surface) for the checked builders or
try the [composed traversal](examples/surface/Composed.surface).

The [functional library](functional.md) supplies this declaration,
its relatives and reusable law predicates. Each implementation must
also prove the two mapping equations. Generic proofs can combine
several functors while keeping track of which implementation justifies
each step. See [how the compiler checks these laws](surface-obligations.md)
for examples and limits.

## Parsing token lists

Import [`Parsing`](lib/Parsing.surface) to build parsers from ordinary
functions. A parser takes a `List t` and returns `Parsed value rest` or
`Rejected error`. For example, this parser recognizes a leading 1
optionally followed by 2.

```haskell
import Parsing

literal n = takeToken (\_ -> n) (\x -> if x == n then Just x else Nothing)
both = bindParse (literal 1) (\_ -> mapParse (\_ -> 12) (literal 2))
eitherForm = orParse both (literal 1)
```

`takeToken` consumes a matching token. Its first argument builds an
error from `Just token` on a mismatch or `Nothing` at end of input.
`bindParse` passes the value to a function that parses the remaining
tokens. `mapParse` transforms only the value. `orParse` returns the
first success or retries the second parser on the original input,
keeping the second error if both fail. For example, `eitherForm [1,3]`
returns `Parsed 1 [3]`.

For a loop, use `parseLoop advance eof initial tokens`. Each call to
`advance state token` consumes one token and returns `More nextState`,
`Done value` or `Stop error`. Exhausting the input first rejects with
`eof state`. See the [counting example](test/prelude/ParsingChecks.surface)
and [nested pair parser](self-host/Parser.surface).

## Public and private names

An import first looks for a sibling `Name.surface` file. If absent, the
compiler can load the bundled `Semigroup`, `Monoid`, `Commutative`,
`Algebra`, `AlgebraInstances`, `Functional`, `FunctionalInstances`,
`FunctionalLaws`, `Composition`, `Recursion`, `Order`, `OrderInstances`,
`Parsing`, `Terminal`, `Boundary` and the
[collection modules](prelude.md#collections) `Map`, `Set`, `Queue`,
`Array`, `Bytes` and `Graph`. Every file has its own
scope. Cyclic imports and ambiguous imported names are errors. Without
an export list, local declarations, constructors, descriptions and
definitions are public, except for the named handlers of `derive`.
An explicit export list may also name an imported interface. Its
methods, laws and ancestors keep their original identities. Replacing
one of the methods locally makes the re-export invalid.

[Private](examples/surface/Private.surface) exposes just this interface.

```haskell
export (Edit, keep, set, replace, equalEdit)
```

The [client](examples/surface/Client.surface) can build values and choose
a comparison policy. It cannot match a private constructor or interpret
`structure Edit`. Add `structure Edit` to the exports to permit structural
interpretation. Export a constructor by name, or use `constructor Box`
when the domain is also named `Box`. An exported operation cannot expose
an unexported domain, a hidden description or a private condition.

## Types and requirements

Use equations, local `let` bindings, lambdas, pairs, lists, `case` and
`if`. List patterns include `[]` and `(x:xs)`. Conditions require `Bool`.
`()` has type `Unit`. A signature uses `::` and arrows associate to the
right. Parenthesize an applied data field, as in `Node (Tree a) a (Tree a)`.
Generic operations are static parameters. Products, lists, constructors
and step outputs contain data only.

Recursive groups are checked together, with ordinary rank-one
generalization at definition boundaries. An explicit type variable is
universal. In `pick :: a -> a -> a`, testing `if x` on an argument
would grant an observation of `a` and fails even if every use supplies
a Boolean.

A partial operation can impose a requirement on a whole call. For example,

```haskell
first (x:_) = x
pick b xs d = if b then first xs else d
use xs d = pick (nonempty xs) xs d
```

`first` consumes `NonEmpty a`. Calling `pick` needs a proof that `xs`
is nonempty when `b` is true. The guard in `use` discharges it. Passing
`first` to `map` requires a list of nonempty lists. The
[lists example](examples/surface/Lists.surface) also shows `Positive`
as the divisor domain of `%`, `/`, `mod` and `div`.

`types` shows `pick : Bool -> List a -> a -> a [checked at use]`.
Only explicit contracts appear in the interface. A client can import
`pick` and call `pick False [] 0`. Calling `pick True [] 0` fails.
A partial match in the body may inspect a private constructor. A public
`requires` or `ensures` clause must use names the client can see.

An unused `bad n = 10 % 0` now passes a library check, with or without
a local `let`. Calling it fails. Strict initialization still checks
`bad = const id (10 % 0)` because constructing the function evaluates
the division. In `bad = \n -> 10 % 0` the division waits for an argument.

Use a complete signature to promise admissibility throughout a domain,
or state a narrower contract in a header.

```haskell
divide :: Nat -> Nat -> Nat
divide x y requires y > 0
divide x y = x / y
```

An `ensures` clause takes a predicate on the result, for example
`ensures \r -> r < y` for remainder. The verifier checks declared
top-level promises on symbolic inputs, including arbitrary callback
answers. A use at one convenient value cannot establish a universal
promise. The whole program is checked again after specialization.

A `law` names a Boolean proposition with zero or more universally
quantified parameters. For example, `law cancel n = pred (succ n) == n`
asks the compiler to check every natural number. The checker verifies
the law when it checks its module, including when no program uses it.
Boolean laws are private proof obligations and supply no runtime definitions or
rewrite rules. A failed proof rejects the module.

Use `assert predicate value` for a local proof. It evaluates to the same
value and requires the predicate to hold. A type annotation such as
`(65 :: Char)` also checks a refinement. A `Char` is a Unicode scalar value.
Text literals and `Text` use lists of natural code points. Use `isText`
to check a list from an untrusted source.

## Recursion and representations

Every definition is typechecked. Recursion alone no longer asks for
a proof on arbitrary arguments. For example, a library containing
`loop x = loop x` passes `check`. A client can import it and leave it
unused. Calling `loop` fails termination checking, even in a proof or
the right side of a strict `let` whose result is discarded. Giving it
`loop :: Nat -> Nat` makes the library check fail immediately.

To keep independent checking for a public operation, give it a complete
signature or a contract that states its admissible inputs. Strict
initialization, laws and implementation obligations are still checked
even in libraries without a `step`.

Recursive equations can match constructors and call themselves on
subtrees. If structural descent fails, the checker can try a natural
argument as a measure. For [GCD](examples/surface/Gcd.surface),
`types` reports `gcd : Nat -> Nat -> Nat [checked at use]`. The
specialized program proves descent on the second argument.
A computed measure can be written
explicitly, as in the [measured driver](examples/surface/Measured.surface).
The compiler verifies decreases and retains the rank for fuel analysis.

A callback can also recurse on a subtree through a short, known fold.
For example, the compiler can unfold this singleton fold to expose
`walk ys n` directly.

```haskell
walk [] n = n + 1
walk (_:ys) n = foldl (\r _ -> walk ys r) n [()]
```

This [bounded retry](docs/compiler.md#recovering-structural-descent-through-callbacks)
requires a statically known list spine. If the number of callback
invocations depends on runtime data, consider passing a shared work
budget through an explicit work list.

A recursive `structure Tree` describes one layer. Supply the child
operation last. The [tree example](examples/surface/Tree.surface) uses
the ordinary comparison and transformation libraries for both comparison
and folding.

```haskell
sameTree eq = descend (structure Tree) (visit eq)
visit eq original call here other =
  equal (structure Tree) eq call here (layer (structure Tree) other)
```

`visit` receives `original`, `call`, the current layer, and a changing
argument. The first two operations consume a fresh child type. The
checker rejects calls on the partner tree, a rebuilt parent or a child
already converted back by `original`. `layer` opens one visible layer
and `roll` rebuilds it. Both erase to identity in this representation.

### Fixed points and folds

Use `Fix` when you want to write the shape of one node separately.
For example, a call can have any number of child expressions.

```haskell
import Recursion

data ExprNode r = Lit Nat | Call (List r)

total :: Fix ExprNode -> Nat
total (PackFix (Lit n)) = n
total (PackFix (Call xs)) = sum (map total xs)

sample = embed (Call [embed (Lit 2), embed (Lit 3)])
```

`total sample` gives 5. The built-in constructor `PackFix` takes one
layer of type `ExprNode (Fix ExprNode)` and returns a `Fix ExprNode`.
The pattern opens exactly one layer. The two types are distinct and
share a representation. You can also fix a partially applied constructor
such as `Fix (Either Nat)`. Its last ordinary argument is the child type.

[Recursion](lib/Recursion.surface) defines `embed = PackFix` and
`project (PackFix x) = x`. These operations work without a map.
With a verified `Functor` implementation for the layer, you can write
`total = cata (fixed exprOps) add`. The fold replaces each child
with its answer before calling `add`. Use `para` to receive each
original child paired with its answer. Each specialization must still
pass the usual termination check.

Run the [complete fold example](examples/surface/Expressions.surface)
with `printf '[2,3,4]\n' | newlang stream examples/surface/Expressions.surface`
to get 9.

### Deriving a layer for a named tree

With the bundled `Recursion` module, you can give a recursive declaration
a one-node view. Keep using `Leaf` and `Node` to construct ordinary trees.

```haskell
import Recursion

data Tree a = Leaf a | Node (Tree a) (Tree a)
derive Layer Tree

add :: Layer (Tree Nat) Nat -> Nat
add (Tree.Layer.Leaf n) = n
add (Tree.Layer.Node l r) = l + r

total :: Tree Nat -> Nat
total = cata Tree.recursive add
```

`Tree.project` opens the root. For example, `Tree.project (Node (Leaf 2)
(Leaf 3))` yields `Tree.Layer.Node (Leaf 2) (Leaf 3)`. The verified map
`Tree.Layer.functor` lets the fold replace those two children with 2 and 3
before calling `add`. `Tree.embed` closes one layer back into a tree.

`Layer (Tree a)` is another way to write `Tree.Layer a`. Its final
argument specifies what goes in each child position. A leaf always
keeps its payload. `Layer (Fix f)` reduces to `f`.

The [tree module](examples/surface/LayeredTree.surface) defines this
view. Its [client](examples/surface/TreeFolds.surface) uses the same
algebra on a named tree and an explicit fixed point. Run both folds
with `printf '[2,3,4]\n' | newlang stream examples/surface/TreeFolds.surface`
to get `(9, 9)`.

Only the declaring module can request a layer. The type must have a
direct recursive field and cannot participate in a mutual recursion
cycle. The directive accepts the type name alone. It can precede the
declaration. Export the carrier and the layer together to make the
association public. For a read-only view, the owner could use

```haskell
export (Tree, Tree.Layer, Tree.Layer.Leaf, Tree.Layer.Node,
        Tree.recursive, sample)
```

Here `sample` is an owner-defined function supplying a tree. Clients
can inspect and fold it. The original constructors, `Tree.embed`,
`Tree.corecursive` and `structure Tree` remain private.

### Writing a generic fold

A reader of type `Recursive t` supplies both `observe`, which opens
one node, and `layerOps`, which supplies a verified map for that node.
The library defines `cata` in terms of the explicit fold `cataWith`.

```haskell
cata :: Recursive t -> (Layer t a -> a) -> t -> a
cata reader = cataWith (layerOps reader) (observe reader)
```

The reader determines the carrier `t`. For example, `Tree.recursive`
chooses `Tree a` and `fixed Tree.Layer.functor` chooses `Fix (Tree.Layer a)`.
Both have the same layer. The checker can wait for a later argument
or a signature to determine the carrier. It rejects a binding if the
layer alone would have to determine that choice.

A builder of type `Corecursive t` supplies `build`. Use `Tree.corecursive`
for the derived tree or `fixWriter` for any `Fix f`. Building a value
requires no map. You can implement either direction yourself.

```haskell
rebuild :: Recursive t -> Corecursive t -> t -> t
rebuild reader writer t = build writer (observe reader t)
```

The result can differ from `t`. For example, a [custom builder](test/cases/ok_recursive.surface)
can discard its input and return `Leaf 42`. Only the map's identity
and composition laws come with the reader.

### Proving that a layer round-trips

Use `LayerIso t` when you need a reader and a builder that undo each
other. The compiler checks both equations, one on trees and one on layers.

```haskell
law onTree p x = build (p :: LayerIso t) (observe p x) === x
law onLayer p y = observe p (build (p :: LayerIso t) y) === y
```

The annotation tells the checker which laws `p` supplies. Both operations
must come from the same pair. You can pass `Tree.iso` or `fixed exprOps`
wherever either parent interface is expected. A module can also publish
only `Tree.recursive` or only `Tree.corecursive` and keep `Tree.iso` private.

The [mirror example](test/cases/ok_layer_iso.surface) swaps the children
of a node in both directions. On `Node (Leaf 7) (Leaf 1)` the two swaps
restore the original tree. Using the mirror to read and `Tree.iso` to
build leaves the children swapped. The checker rejects a law claiming
that this combination always restores the tree.

The proof uses arbitrary payloads and subtrees. It can split on the
root and its immediate recursive children when their structure is
visible. A valid pair that requires deeper inspection may fail this
check. Folds still need a separate termination proof.

## Boundary and limits

Write a transition of type `s -> i -> (s,o)`. The library adapter checks
that the new state has the same type as the old state.

```haskell
import Boundary

transition :: Nat -> Nat -> (Nat,Nat)
transition s i = let total = s + i in (total,total)
step = numbers transition
```

`numbers` validates the state and input on each call. To choose the
protocol and failure policy, use
`machine restore save decode encode transition`. See the
[boundary functions](prelude.md#at-the-host-boundary).

The low-level input to `step` is `((Nat, Nat), (Fix List, Fix List))`.
The sizes come first. The two trees may have any shape. Match
`PackFix []` for zero or `PackFix (x:xs)` for a pair whose right subtree
is `PackFix xs`. Use `withNat fallback f x` to pass a valid numeral to
`f`. A Boolean test never changes the type of a variable. The result is
a pair of saved state and output. See [Main](examples/surface/Main.surface).
The [migration guide](experiments/typed-boundary/README.md#source-changes)
lists replacements for the former `Raw` type and its operations.

To prove a property of states across a stream, define a total function
of type `Fix List -> Bool` in the main module. A [stream build with
`--state-invariant`](docs/optimization.md#state-predicates) checks the
predicate at zero and proves that each admissible step preserves it.
The ordinary checks on `step` still cover every raw state and input.

For generated bindings declare `data Input` and `data Output`, or give
a wire alias such as `wire Output = List Action`. These names describe
the host protocol. Write the conversions at `step`, as in
[Tic-Tac-Toe](examples/tictactoe.surface). A nullary enumeration uses
bare tags. Other host constructors use `(tag, [fields])` with tags
numbered from zero. See [binding generation](docs/execution.md#host-bindings-haskell-and-c).

This implementation supports regular direct recursive fields and
structural interpreters with first-order residual operations.
Give an explicit contract to
publish a stable boundary. The symbolic proof can reject a valid program
when it lacks a necessary fact. Independent callback answers can lose
correlations between repeated calls.

The [specification](spec.txt) explains which observations an interface
allows. The [CLI tests](test/cli/Typed.hs) exercise the implemented
language on both backends.
