# Can Fix be the foundation for recursive data?

[Self-hosting](../../docs/self-hosting.md) · [Recursive data](../../docs/recursive-data.md) · [Library experiment](../fixed-points/README.md)

**Keep named recursive declarations in source.** The underlying
representation can stay private even with a public `Fix`. The
[follow-up study](../base-functors/README.md) shares folds through a
generated one-layer view. In the examples here, ordinary nonrecursive
layers and a single unary fixed point express direct trees, list children
and three mutually recursive sorts. A transparent replacement loses some
types that current programs rely on. The compiler can hide that encoding.

This is a temporary compiler experiment at `df15c06`. The existing
[library](../fixed-points/Fixed.surface) uses mutual recursion to define
`Fix`. Here we start with no recursive declaration for `Fix` itself.
The compiler still accepts recursive declarations so we can compare
the two ways of expressing each program.

## How small is the primitive?

The [first patch](primitive.patch) adds one domain and one constructor
to the standard environment. In schematic notation, `f` takes one data
argument and produces data.

```haskell
PackFix :: f (Fix f) -> Fix f

project :: Fix f -> f (Fix f)
project (PackFix x) = x
```

Only the first signature is primitive. Pattern matching supplies the
inverse. Unification keeps the two sides distinct until the programmer
or compiler inserts the constructor or pattern. Neither operation adds
a runtime tag. The layer supplies the representation. For example,
[Pattern](Pattern.surface) uses `Fix (Bin Nat)` and matches
`PackFix (Node l r)` to expose two children.

This ties a **data** equation. It gives no operation for general
recursion on functions. It also makes no promise that every layer has
a finite inhabitant or a lawful map. A leaf of `Fix Identity` would
already require a child. A fold over that type still fails the ordinary
termination check. `cata` and `para` use a verified `Functor` in the
library. Construction, projection and handwritten traversals need none.

## What can be translated?

[Translate.hs](Translate.hs) rewrites parsed declarations, constructor
uses, patterns and top-level signatures before the usual type checker.
For [Calls](Calls.surface), the input `data Expr = Lit Nat | Call (List Expr)`
fails the current direct-field rule. Its translation uses
`data ExprLayer r = Lit Nat | Call (List r)` and represents expressions by
`Fix ExprLayer`. The original traversal works with the translated
patterns, including `sum (map total xs)`. This gives an implementation
route for the proposed extension without changing how Core represents
lists or how the compiler proves descent.

For [Mutual](Mutual.surface), the two equations are

```haskell
data Expr = Lit Nat | Let Def Expr
data Def = One Expr | Group Def Def
```

Hold the expression type fixed while solving the definition equation.
Use that solution in the expression layer, then close the expression
equation. The [handwritten result](Double.surface) has no cycle among
its declarations.

```haskell
data DefF e d = One e | Group d d
data ExprF e = Lit Nat | Let (Fix (DefF e)) e

total :: Fix ExprF -> Nat
defs  :: Fix (DefF (Fix ExprF)) -> Nat
```

The two sorts remain distinct. A definition cannot enter a slot that
expects an expression. [Translate.hs](Translate.hs) solves the equations
in the opposite order. Each generated layer only refers to earlier
layers, leaving later sorts and its own children as parameters. The
generated types differ between the two orders, but both programs have
the same Core ID as the original. A simultaneous fixed point isn't
necessary for this example. Sharing the generated types matters for
larger groups because repeated substitution can grow exponentially.

## One compatibility failure

[Higher](Higher.surface) passes a `Tree Nat` to `inspect :: f a -> Nat`.
The translated call with `Fix (TreeLayer Nat)` fails. The
[unifier](../../src/Surface/Typed/Types.hs) abstracts the last ordinary
argument of a constructor. Here the last argument of `Fix` is itself a
constructor, and `Nat` sits inside it. The same distinction matters for
APIs that expect the constructor `Tree` itself.

[Trees](Trees.surface) uses the nonrecursive declaration
`data Tree a = Tree (Fix (Bin a))`. It wraps children at the boundary of
recursive calls. A [client](Client.surface) can pass the abstract tree
to `inspect`, recovering the original Core ID. A [second client](Private.surface)
cannot use the private constructor to extract the representation. A
compiler implementation should preserve the public name, parameters,
constructor signatures, visibility and structure evidence, then insert
private conversions. A bare expansion also changes exported signatures
such as `Leaf : a -> Tree a` to the more general layer constructor.
Exposing that change would make module interfaces depend on the encoding.

## Erasure affects peak space

[Scope](Scope.surface) counts free occurrences across expressions, named
definitions and clauses. A let binds all definition names in the body
and each right-hand side. Each clause adds its own parameter. This tests
two list fields in a cycle and an environment that changes on descent.

At state zero, with four repetitions of `[2,1,3,0]`, all versions return
8. These are measured `digits` units.

| Representation | Core nodes | Time | Peak space |
| --- | ---: | ---: | ---: |
| Direct declarations | 4,004 | 71,024 | 488 |
| Pack through the prelude identity | 4,004 | 71,024 | 521 |
| [Erase a checked, saturated pack early](erase.patch) | 4,004 | 71,024 | 488 |

In erased IR the identity version finishes building a definition before
the recursive list call. The direct version builds the final pair after
that call. Wrapping just the result of `bind` in `id` in the direct
program reproduced the second Core ID. Dropping the checked pack before
scheduling restored the first ID. No optimization of arbitrary user
identities was necessary.

## Does Fix need a special visitor?

The library suite works without one. For stronger checking at the call
site, the [optional visitor patch](visitor.patch) reuses the current
`descend` checker and its implementation. The visitor must work at a fresh
abstract child type.

```haskell
-- Visitor arguments
(child -> Fix f) -> (child -> p -> a) -> f child -> p -> a
-- Result of descendFix visit
Fix f -> p -> a
```

The first operation recovers an original subtree. The second recurses
with a new parameter. [Visitor](Visitor.surface) uses a binary layer and
[Nested](Nested.surface) calls back on elements of a list. The checker
rejects a rebuilt tree, a recovered original passed back to the callback,
and an escaping child. [NoProgress](reject/NoProgress.surface) passes the
child check but fails termination because the identity layer exposes no
smaller value. Keep the two checks separate. The [proof-search performance
issue](../fixed-points/proof-search.md) is also independent of the type
encoding.

## Reproduce

From the repository root with GHC, Git, `tar` and `patch`, run

```sh
sh experiments/fix-foundation/run.sh
```

The [runner](run.sh) extracts the [original baseline](baseline.sh) into
a temporary directory. It compares the step
IDs or rejection messages of 73 existing cases with the unmodified
compiler at each stage. All matched. [Study.hs](Study.hs) compares IR
and Core with expected answers, including five successive updates of a
persisted tree. After early erasure the following automatic translations
all preserved the direct Core ID.

| Source | Core nodes |
| --- | ---: |
| [Stateful tree](../../test/cases/ok_tree.surface) | 6,324 |
| [Branch continuation regression](../../test/cases/ok_tree_join.surface) | 1,202 |
| [Tree from a list](../fixed-points/DirectTree.surface) | 1,080 |
| [Polymorphic map](Poly.surface) | 1,972 |
| [Two sorts](Mutual.surface) | 1,690 |
| [Scoped traversal](Scope.surface) | 4,004 |

The runner also replaces just the representation and conversions in a
temporary copy of [Fixed](../fixed-points/Fixed.surface) and runs its
13 positive cases, predictor checks and three expected termination
failures before adding the visitor. [Negative cases](reject/) separately
test kind errors, raw input, mixing distinct layers and visitor safety.

The translator assumes a single closed group with uniform parameters,
fresh generated names and the syntax used by these fixtures. It does
not implement separate compilation, annotations, contracts, local type
signatures, changing parameters or generated structure operations. The
patches use experimental names without a compatibility or cache migration.
They leave the production compiler, built-in lists and Core unchanged.

The two-module example uses a handwritten abstract wrapper. The
[follow-up study](../base-functors/README.md) tests generated layers
with public constructors, mapping evidence and selective exports.
It leaves the original declaration intact. Automatic replacement of
the underlying representation would still need stable interfaces
under declaration reordering.
