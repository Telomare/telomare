# Can a library express recursive syntax trees?

[Recursive data proposal](../../docs/recursive-data.md) · [Structural descent through helpers](../recursive-data/README.md)

**Yes, for the compiler examples here.** A library can separate the
description of one node from the recursion that builds a tree. It can
also express folds that retain original children and visitors that carry
a changing environment. This is enough to try the design in a parser
without changing newlang.

Keep direct recursive declarations available. The library itself uses
mutual recursion. A [separate experiment](../fix-foundation/README.md)
replaces both declarations with a primitive `Fix` and one constructor.
The same folds and visitors work, and the compiler still checks
termination after specialization. A [base functor experiment](../base-functors/README.md)
uses the same fold on a named tree and on `Fix` with both implementations.

## Try it

With a compiler built from `df15c06` on the path, run from the repository
root. The scope example counts unbound occurrences of names. One name is
bound by the input and the other is always 7.

```sh
dir=experiments/fixed-points
newlang types "$dir/Fixed.surface"
printf '7\n3\n' | newlang stream "$dir/VisitScope.surface"  # 0 then 1
printf '[2,1,3,0]\n' | newlang stream "$dir/FoldCalls.surface"  # 6
sh "$dir/run.sh"
```

[The runner](run.sh) uses GHC, Git, `tar` and `patch`. It first extracts
the compiler at `df15c06`, then applies the [experimental descent rule](../recursive-data/descent.patch)
in a temporary directory for three additional checks. The library needs
no compiler changes. The files `Rose`, `Identity` and `Revisit` are
intentional rejection cases with that compiler. For the current compiler,
see [Recursion](../../lib/Recursion.surface) and the
[expression example](../../examples/surface/Expressions.surface).

## Separate a layer from the tree

[Fixed.surface](Fixed.surface) hides the constructors of two mutually
recursive types. Each has a single field and erases to that field. The
current compiler rejects writing the same recursion in a single field
as `data Fix f = In (f (Fix f))`.

```haskell
data Fix f = In (Layer f)
data Layer f = Wrap (f (Fix f))

embed x = In (Wrap x)
project (In (Wrap x)) = x
```

Read `Fix f` as a finite tree built from layers of shape `f`. For
[CallLayer](CallLayer.surface), the type of a complete expression is
`Fix ExprF`. A literal has no children. A call can have any number.

```haskell
data ExprF r = Lit Nat | Call (List r)
```

This lets the checker prove the mapping laws for **one layer** by
delegating to `fmap listOps` on the list. The recursive result is
supplied separately by the fold. [Bindings](Bindings.surface) goes
further, using `Let (List (Binding r)) r`. The map for bindings acts
on the right-hand side while retaining the name. This example needs
only one recursively defined sort, even though several types describe
the syntax. For several mutually recursive sorts, [nesting fixed
points](../fix-foundation/Double.surface) keeps the types distinct.
Combining all sorts in a sum could allow ill-formed trees.

## Which traversal?

| Operation | What the caller sees | Example |
| --- | --- | --- |
| `project` | One layer containing the original children. The caller writes ordinary recursion. | [ProjectTree](ProjectTree.surface) |
| `cata` | A layer in which every child has been replaced by its answer. | [FoldCalls](FoldCalls.surface) |
| `para` | Each original child paired with its answer. | [OriginalChild](OriginalChild.surface) |
| `walk` | The original layer and a recursive function. The visitor chooses which children to visit. | [VisitTree](VisitTree.surface) |
| `walkWith` | The same choice plus a parameter that can change at each call. | [VisitScope](VisitScope.surface) |

For example, a name resolver can push a binder before visiting its body.
An ordinary bottom-up fold would have to represent pending work as data
to return a computation that depends on the environment. newlang excludes
stored functions. The following visitor needs no mapping implementation.

```haskell
data Term r = Name Nat | Scope Nat r | Both r r
visit _ env (Name n) = if elem n env then 0 else 1
visit recur env (Scope n body) = recur (n:env) body
visit recur env (Both x y) = recur env x + recur env y
```

For `para`, the recursive worker returns `(tree, answer)`. I also tried
the following equivalent-looking definition on the binary example.

```haskell
para ops alg t = alg (fmap ops (\child -> (child, para ops alg child)) (project t))
```

On the original-child example the alternative passed type inference,
but a separate run spent 25 seconds in proof checking before I stopped
it. The worker form passed all checks. In a temporary diagnostic build
with an unfolding budget of 16, inspecting the original child repeatedly
made [the prover](../../src/Surface/Prove.hs) revisit suspended recursive
calls. The lambda version used all 16 unfolds during verification of the
recursive function. The worker version triggered no such retries there.
See the [open proof-search issue and reproducer](proof-search.md).

## What guarantees termination?

`Functor` supplies mapping and equations. The compiler must still find
the actual recursive calls in each specialization and prove descent.
Three examples distinguish the requirements.

* [Numbers](Numbers.surface) uses `Fix Maybe`. `Nothing` ends the chain,
  and matching `Just` exposes a smaller subtree. Its fold works today.
* [Rose](Rose.surface) uses `Fix List`. The empty list is a valid leaf.
  Calling `map` passes the unchanged list before the first projection.
  The production checker rejects this fold. The temporary rule admits
  it, budgets the extra calls and returns the expected size of 3.
* [Identity](Identity.surface) has a lawful map, but every layer requires
  another child and contributes no pair. There is no finite construction
  starting from a leaf. Both checkers reject the attempted recursive fold.

The library also differs from [built-in descent](../../src/Surface/Typed/Check.hs).
Its callback takes an ordinary `Fix f`. A visitor can *type-check* a call
on a rebuilt parent. [Revisit](Revisit.surface) does just that. Both
compilers reject the specialization at termination checking. Built-in
`descend` uses a fresh child type to exclude that call earlier.

These tests establish operational behavior on finite values. They do
not establish a universal property for arbitrary functors or justify
new rewrite laws.

## Comparable costs

[Study.hs](Study.hs) compares programs that read the same raw list,
build a tree, and sum its literals. A nonnumeral element contributes zero.
The binary tree grows along its right branch. The other example puts
all the literals in the argument list of one call. Compare rows within
one shape. Costs include decoding and construction.

Measured `digits` units at state 0 on four copies of `[2,1,3,0]`
concatenated into one 16-element list, at revision `df15c06`.

| Shape | Traversal | Core nodes | Time | Peak space |
| --- | --- | ---: | ---: | ---: |
| Binary | [Direct declaration](DirectTree.surface) | 1,080 | 9,938 | 182 |
| Binary | [Project](ProjectTree.surface) | 1,080 | 9,938 | 182 |
| Binary | [Visitor](VisitTree.surface) | 1,080 | 9,938 | 182 |
| Binary | [Fold](FoldTree.surface) | 1,290 | 16,258 | 182 |
| Calls | [Direct with Args wrapper](DirectCalls.surface) | 1,335 | 10,676 | 181 |
| Calls | [Project](ProjectCalls.surface) | 1,335 | 10,640 | 218 |
| Calls | [Visitor](VisitCalls.surface) | 1,327 | 10,629 | 218 |
| Calls | [Fold](FoldCalls.surface) | 1,568 | 14,186 | 218 |

The direct, projected and visitor versions of the binary traversal share
one canonical Core ID. So do [Scope](Scope.surface) and its visitor
version. The calls example shows why these equalities need testing.
Its direct and projected variants have the same node count but construct
a literal on opposite sides of a recursive call, changing what stays
live. The generic folds construct an intermediate layer of answers and
inspect it again. The extra work was 64% for binary trees and 33% for
calls relative to their direct versions on this input.

The runner checks each of 13 accepted programs on seven inputs and two
initial states against both a formula and the direct IR interpreter.
It also compares measured time and space against both standard predictors
on the empty and singleton samples. These are model costs on small
programs. The first compiler pass to try is a scoped traversal over
real syntax, measuring the size and lifetime of the environment.
