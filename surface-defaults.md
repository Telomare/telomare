# Lexically scoped default implementations

Design study, 2026-12-16. The [experiment](experiments/surface/CheckDefaults.hs)
uses the current type checker, law prover and compiler. The installed
language still uses explicit arguments. The [prelude](prelude.md) now
provides the common interfaces and implementations directly.

**A default can save you from repeating a choice. It should never make
the choice for you.** Resolve the name of the implementation lexically,
then check the resulting explicit program. This preserves the [open
calculus](surface-calculus.md) and the ban on instance search in
[sections 9.10–9.12](spec.txt).

## How far does ordinary binding get us?

Quite far. This already works with the [functional](functional.md) and
[algebra](algebra.md) libraries.

```haskell
square x = x*x

squares xs =
  let map = fmap listOps
      sum = foldWith listOps addition
  in sum (map square xs)
```

For two operations used together I'd write this today. Its cost in
declarations grows with the number of *functions* we want to use. If a
whole algorithm uses ten operations from two implementations, we would
like to select just the two *implementations*. That's where a new form
could earn its place.

## A small proposal

A library can offer a contextual name alongside the explicit operation.
Here `=>` marks the leading implementation arguments to supply at each
reference to the new name. The definition on the right is checked at
the full explicit type. These are proposed declarations.

```haskell
map    :: Functor f => (a -> b) -> f a -> f b
map    = fmap

reduce :: (Foldable t, Monoid a) => t a -> a
reduce = foldWith

walk   :: (Traversable t, Applicative f) => (a -> f b) -> t a -> f (t b)
walk   = traverse
```

A caller assigns an implementation to each interface it wants to use.

```haskell
using Foldable listOps, Monoid addition in
  let saved = reduce
  in using Monoid multiplication in
       (saved [2,3], reduce [2,3])
```

This expands to the following existing program, which gives `(5,6)`.

```haskell
let saved = foldWith listOps addition
in (saved [2,3], foldWith listOps multiplication [2,3])
```

The occurrence of `reduce` in the definition of `saved` fixes the
choice. Calling `saved` under another default cannot reopen that choice.
The same rule handles passing `reduce` as a callback. No argument counting,
saturation test or inference from later call sites is necessary.

The explicit spelling `foldWith listOps multiplication` always works
inside a scope that selected addition. Existing functions keep their
calling conventions. An alternate prelude could opt into the proposed
`map`. Replacing the current list `map` in place would break clients
without a default.

## One choice for a whole algorithm

Here is Horner's rule for a monic polynomial. The list holds the
coefficients in ascending order, omitting the leading one. These three
contextual names ask for the same semiring so the distributive and
identity laws relate the selected operations.

```haskell
add   :: Semiring a => a -> a -> a
add   = combine
mul   :: Semiring a => a -> a -> a
mul   = times
unity :: Semiring a => a
unity = one

monic :: Semiring a -> a -> List a -> a
monic r x cs =
  using Semiring r in
    foldr (\c acc -> add c (mul x acc)) unity cs
```

The explicit body is `foldr (\c acc -> combine r c (times r x acc)) (one r) cs`.
The signature of `monic` is unchanged. Its caller still decides what the
coefficients mean. The study evaluates `1 + 2x + x²` over naturals and
`1 + x²` over the two-element field. In the latter, adding one to one
gives zero.

This is the strongest case for the feature. A library can group its
notation around one shared requirement, and an algorithm can select
that notation once. A function that needs only a single operation
should keep the weaker explicit interface available.

## What determines a choice?

1. Resolve ordinary names, including implementation names, to their
   lexical binders. Only a declaration explicitly marked contextual
   requests defaults. Its ordered requirements are part of its public API.
2. Each `using` frame binds at most one implementation per nominal
   interface. Look up each requested interface independently in the nearest
   frame that binds it. Missing entries and duplicates are errors. Imports
   bring names into scope and install no defaults.
3. Insert those references as leading arguments in declaration order.
   Use ordinary type checking, including inherited views, to validate the
   selection. A type mismatch is an error even if an outer binding would
   have worked. The checker never tries a second implementation.
4. Check proofs, specialize and predict costs on the explicit result.
   No default environment travels through the runtime program. A generic
   function can install its own implementation parameter. A caller cannot
   supply ambient evidence to a definition that lacked it.

The key is just the interface. For instance, `using Monoid addition`
cannot also serve a Boolean fold. Use a narrower scope or the explicit
form. Keying by the inferred carrier would let later unifications affect
which binding an earlier reference denotes. This proposal avoids that
dependency, at the price of more explicit choices in mixed-type code.

### Why name the interface at the binding site?

Consider `using listOps, maybeOps in walk f xs`. Both implementations
supply `Traversable` and `Applicative`. Both also supply `Functor`
through several paths. Even a single list implementation might be
intended for just one of these roles.

```haskell
using Traversable listOps, Applicative maybeOps in
  walk previous [1,2,3]
```

Now the roles are apparent before we know the type of `previous`.
Inheritance lets `listOps` satisfy the selected `Traversable` slot.
It does not silently install `listOps` as a default for `Functor`.
Adding a parent to a library interface cannot change an existing choice.
If we also want the contextual `map` here, we must say which functor
to use. For one call, `fmap listOps` is shorter.

### Which laws survive?

A client that needs two operations to obey a law together should request
**one** implementation containing both. A `Monoid a` supplies a coherent
`combine` and `empty`. Independently chosen operations of compatible types
cannot establish the identity law. On naturals, taking addition's
operation and multiplication's identity would give `x + 1`.

The experiment checks a generic right-identity proof with two views of
the same parameter. The first prototype introduced a fresh `let` for
each view. This obscured their common origin from the restricted
equation checker. Inserting the original bound reference at each use
kept the proof intact. A test using two independent parameters still
fails. The checker assumes no new equations.

### Should `sum` use the default monoid?

I would reserve that freedom for `reduce`. The study tried `sumOf` with
the additive operation of a selected `Semiring`. This keeps `sum` stable
when a local fold switches to multiplication, but asks for more structure
than summation uses. A simpler alternative for today's prelude is
`sum t = foldWith t addition` for naturals. For general numeric types,
decide how to name the additive role separately before generalizing
`sum`. Default selection alone cannot supply that meaning.

## What the experiment establishes

The [driver](experiments/surface/CheckDefaults.hs) compares nine programs
against hand-written explicit versions. They cover ordinary local aliases,
map and sum, nested defaults, partial application, shadowing, two roles in
traversal, a generic parameter, a generic equation and Horner's rule.
For each it compares
the core term and standard Reference predictor structurally, then checks
five inputs. Six negative cases cover missing, conflicting, incompatible
or insufficient evidence, accidental parent defaults and mixed witnesses.

Run it from the repository root with GHC.

```sh
build=$(mktemp -d)
ghc -O1 -Wno-x-partial -isrc -outputdir "$build" \
    -o "$build/check-defaults" experiments/surface/CheckDefaults.hs
"$build/check-defaults"
```

This is a study of elaboration. A small table stands in for contextual
declarations. The existing parser reads `using (Monoid addition) (body)`
as ordinary application, and the study expands these nodes in definition
bodies. Its fixtures use distinct library names and check slots when
referenced. A production version would resolve provider symbols and
interface identities across modules, validate even unused bindings,
and handle contracts and law bodies uniformly. No new parser, public
signature format or prelude migration is included.

**Recommendation.** Keep the ordinary `let` idiom for small scopes.
Try explicit interface slots for groups of related operations before
offering any shorter form. Preserve an explicit name for every
contextual operation. In particular, keep `monic` generic in its
semiring even when most clients use only one implementation.
