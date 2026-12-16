# Functional interfaces

The [prelude](lib/Prelude.surface) provides the common interfaces,
generic functions and checked implementations for lists, optional
values and results. The following example works without imports.

```haskell
previous n = if n == 0 then Nothing else Just (n - 1)

checked = traverse listOps maybeOps previous [1,2,3]
choices = traverse listOps listOps (\x -> [x, x + 1]) [1,2,3]
```

`checked` is `Just [0,1,2]`. A zero anywhere in the input would make it
`Nothing`. `choices` contains eight lists, starting with `[1,2,3]` and
`[1,2,4]`. The first argument to `traverse` determines the structure to
visit. The second determines how to combine the effects.

```haskell
traverse :: Traversable t -> Applicative f -> (a -> f b) -> t a -> f (t b)
```

Try the [executable example](examples/surface/Traverse.surface) with
`printf '0\n1\n2\n' | newlang run examples/surface/Traverse.surface`.
Each result gives the number of choices and the sum of the predecessors,
using zero if the check failed.

## Choosing a constraint

| Interface | Extends | Methods it adds |
| --- | --- | --- |
| `Functor` | | `fmap` |
| `Foldable` | | `foldRight` |
| `Apply` | `Functor` | `liftA2` |
| `Applicative` | `Apply` | `pure` |
| `Traversable` | `Functor`, `Foldable` | `traverse` |
| `Monad` | `Applicative` | `bind` |
| `Alternative` | `Applicative` | `none`, `choose` |
| `MonadPlus` | `Monad`, `Alternative` | |
| `MonadFail` | `Monad` | `fail` |
| `MonadZip` | `Monad` | `mzipWith` |
| `Comonad` | `Functor` | `extract`, `extend` |

Functions are static. Haskell's `(<*>)` would put a function inside a
container. Here `liftA2` takes the callback directly. The same distinction
lets `liftA2 listOps (+) [1,2] [3,4]` yield `[4,5,5,6]` while
`mzipWith listOps (+) [1,2] [3,4]` yields `[4,6]`.

Use `toList`, `foldWith` and `foldMapWith` for generic folds. The latter
two take an explicit [Monoid](lib/Monoid.surface). The prelude's
`foldr` and `foldMap` remain available for lists. Other derived operations
include `sequenceA`, `for`, `mapM`, `sequence`, `flatten` and `kleisli`.
Run `newlang types lib/Prelude.surface` for their signatures. Import
[Functional](lib/Functional.surface) for `Comonad` and additional
combinators such as `guardA`, `asum` and `duplicate`.

## Choosing an implementation

* `maybeOps` and `listOps` supply `Collection`, which combines
  `Traversable`, `MonadPlus`, `MonadFail` and `MonadZip`. Choice keeps
  the first success for `Maybe` and appends alternatives for `List`.
* `eitherOps` supplies `TraversableMonad (Either e)` for any error type
  `e`. Mapping acts on `Right`. Sequencing propagates the first `Left`.
* Import [FunctionalInstances](lib/FunctionalInstances.surface) for
  `identityOps`. It supplies `IdentityOps Identity`, combining
  `TraversableMonad`, `Comonad` and `MonadZip`. Use `runIdentity` to
  recover the value.

All paths through a bundle share one `fmap`. A generic function can ask
for the smallest interface it uses, and a caller can pass a stronger one.
The compiler specializes away the bundle. There is no instance search.

To implement `Functor` for a new type, supply a mapping operation. For a
simple product the [structural interface](surface-language.md#interfaces-over-type-constructors)
already has everything it needs.

```haskell
data Box a = Box a

implementation box :: Functor Box where
  fmap = deriveMap (structure Box)
```

## Composing implementations

Import [Composition](lib/Composition.surface) for the wrapper
`Compose f g a` and its builders. Each layer can have a different
constructor. Its argument supplies the operations to use there.

```haskell
import Composition

rows = Compose [Just 2, Nothing, Just 3]
mapped = runCompose (fmap (composeFunctor listOps maybeOps) succ rows)
total = sumWith (composeFoldable listOps maybeOps) rows
```

`mapped` is `[Just 3, Nothing, Just 4]` and `total` is `5`. The fold
requires only two `Foldable` arguments. `composeApplicative` and
`composeTraversable` build the corresponding bundles. For two independent
fields use `Product f g a`. For example, `Product [2,3] (Just 4)` has
type `Product List Maybe Nat`. Use `productFunctor` to map both fields.

Run `printf '2\n' | newlang run examples/surface/Composed.surface` to
see `([3, 4], 7)`. The [example](examples/surface/Composed.surface)
also proves identity and composition using the imported builder.

The compiler checks the inherited mapping laws. The additional laws
about `pure` and `liftA2` in the [composition study](surface-composition.md)
remain experimental. The study also shows why sequencing two lists is
insufficient to construct a lawful composed monad.

## Laws and evidence

Every `Functor` implementation proves identity and composition. The
obligations follow `fmap` through inheritance, so a `Traversable List`
implementation that always maps to `[]` fails even if nobody calls it.
The [prelude](lib/Prelude.surface) uses those laws twice to prove
composition for a nested map.

```haskell
mapNested outer inner f = fmap outer (fmap inner f)
law nestedComposition outer inner p q xs =
  mapNested outer inner q (mapNested outer inner p xs) === mapNested outer inner (compose q p) xs
```

Each use of composition needs the same implementation on both maps.
The [proof guide](surface-obligations.md) explains how the checker
distinguishes the witnesses and where structural induction applies.

For additional concrete properties, import
[FunctionalLaws](lib/FunctionalLaws.surface). Its predicates take an
explicit comparison at the result type.

```haskell
import FunctionalInstances
import FunctionalLaws

law listIdentity xs = functorIdentity listOps (equalBy (==)) xs
law listTraverse xs = traversableIdentity listOps (equalBy (==)) xs
```

These two proofs cover arbitrary lists of naturals. The module also
proves properties for `Identity` and `Maybe`, including right identity
of `bind` for every `Maybe Nat`. These proofs concern the specified
operations and types. The compiler currently accepts only identity
and composition as interface laws on type-changing maps. Other
methods such as `bind` and `traverse` have no generic laws of their own.

The [executable checks](test/prelude/FunctionalChecks.surface) exercise
additional laws, including composition and associativity, over all 40
lists of length at most three with elements drawn from `[0,1,2]`.
