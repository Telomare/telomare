# Nested recursive fields and structural descent

[Recursive data proposal](recursive-data.md) · [Self-hosting plan](self-hosting.md)

These are supporting notes for a **deferred extension**. The initial
proposal keeps the current declaration rules. It represents variable
numbers of children using a handwritten layer and `Fix`. The examples
below record the alternatives we tested, including how to write such
trees on the current compiler.

## What works already

A single-constructor, single-field wrapper lets us use ordinary lists of
children today. Save this as `Expressions.surface`.

```haskell
data Expr = Var Nat | Call Args
data Args = Args (List Expr)

total (Var n) = n
total (Call (Args xs)) = sum (map total xs)

step (_, (s,i)) =
  let x = readNat 0 i
  in (s, total (Call (Args [Var x, Call (Args [Var 2]), Call (Args [])])))
```

Run `printf '0\n7\n(1,0)\n' | newlang stream Expressions.surface`.
The results are 2, 9 and 2. The two declarations can refer to each
other because the checker collects domain names before checking fields.
The wrapper contributes no tag or pair to the internal representation.
The host wire format is a separate convention.

In a temporary compiler build I allowed the following form and removed
the wrapper from the patterns and calls.

```haskell
data Expr = Var Nat | Call (List Expr)

total (Var n) = n
total (Call xs) = sum (map total xs)
```

Both versions produced byte-identical printed Core for the example,
with 1,447 term nodes. An explicit recursive list helper in place of
`map` also worked with either representation. This gives us a way to
start writing the parser without a table of node IDs. IDs are still
useful when we want sharing, as in type substitutions and Core output.

## Candidate rule for a future extension

Allow an occurrence of the declared type inside a stored data field
when it has exactly the declaration's parameters in the same order.
Check the resolved type before substituting actual arguments. Preserve
the existing rules on kinds and stored data.

| Declaration | Decision and reason |
| --- | --- |
| `data Expr a = Var a \| Call (List (Expr a))` | Allow the same element type at every child. |
| `data Term = Ref Nat \| Let (List (Nat, Term)) Term` | Allow subterms in each binding and in the body. |
| `data Chain a = Chain a (Maybe (Chain a))` | Allow a child in the payload of `Just`. |
| `data Bush a = Tip a \| Fork (List (Bush (List a)))` | Reject. The recursive call would change the parameter. |
| `data Bad = Bad (Bad -> Nat)` | Reject. A stored field cannot contain a function. |

### What if two declarations refer to each other?

The current compiler accepts these declarations and the finite value
constructed by `sample`.

```haskell
data Expr a = Lit a | Call (Args a)
data Args a = Args (List (Expr (List a)))
sample x = Call (Args [Lit [x], Call (Args [Lit [[x]]])])
```

Going around the cycle once changes `Expr a` to `Expr (List a)`.
Adding the following fold fails with `infinite type in List a`. Checking
the body requires the same recursive binding to operate at both types.
This failure happens during type inference, before termination checking.

```haskell
size (Lit _) = 1
size (Call (Args xs)) = 1 + sum (map size xs)
```

By contrast, the following cycle swaps the two parameters and swaps
them back. The analogous fold works, even with distinct parameter types.

```haskell
data Expr a b = Lit a b | Call (Args b a)
data Args a b = Args (List (Expr b a))
```

For the bootstrap compiler, choose types that return to the same
parameters on every cycle. Keep existing mutual declarations compatible.
If a future generic operation needs uniform recursion across a group,
check the substitutions around the cycle. Checking each reference for
the same argument order would reject the working swap. The
[study](../experiments/recursive-data/README.md) tests both cases.

## What counts as a child?

[Structural descent](../spec.txt) depends on the paths through the
erased representation. For `Call xs`, matching the variant projects
its payload. In the specialized `map`, the head and tail of a nonempty
list are disjoint, strictly smaller subtrees. Thus the existing
[recursion classifier](../src/Surface/Termination.hs) can justify both the
call to `total` and the recursive call to `map`. Rebuilding `Call xs`
and recursing on it still fails.

A useful counterexample is `data Rose = Rose (List Rose)`. The constructor
erases to its field. The edge from `size` to `sizes` below consumes no
pair, so the current classifier rejects the group.

```haskell
size (Rose xs) = 1 + sizes xs
sizes [] = 0
sizes (x:xs) = size x + sizes xs
```

Splitting on the list first makes every recursive edge strict. This
version counted three nodes for `Rose [Rose [], Rose []]` in the prototype.

```haskell
size (Rose []) = 1
size (Rose (x:xs)) = 1 + size x + sizes xs
sizes [] = 0
sizes (x:xs) = size x + sizes xs
```

### What if the traversal is split into helpers?

Even with today's `Args` wrapper, extracting a helper from the working
example above makes it fail the structural check.

```haskell
total (Var n) = n
total (Call args) = totals args
totals (Args xs) = sum (map total xs)
```

The first call goes down through the `Call` tag. The second passes the
same tree from `totals` to the specialized `map` because `Args` erases.
Only the latter edge needs a more permissive rule.

A [temporary compiler experiment](../experiments/recursive-data/README.md)
allowed chains of calls on the same subtree when every cycle still
descends and sibling calls use disjoint positions. The longest chain
determines the extra fuel needed. Both this helper and the one-field
rose traversal then worked. The experiment uses existing declarations
and can be evaluated separately from the proposed field syntax.

For now, keep the list pattern in the caller where convenient. Revisit
the termination rule when factoring real compiler passes into helpers.
The experiment found a measurable cost for those calls.

## Generic operations

For the currently supported direct recursive declarations,
[the generator](../experiments/base-functors/Generate.hs) uses
`roll (structure TreeF) (layer (structure Tree) t)` to expose a named
layer. It derives the child map with `deriveMap`. In particular, the
layer works with ordinary `Functor` operations even if the client
cannot access `structure Tree`. The following additional issues arise
when extending the direct syntax to support nested recursive fields.

Simply relaxing [the declaration check](../src/Surface/Typed/Data.hs)
let ordinary pattern matching work, but `descend` still reported that
`Expr` was nonrecursive. A second prototype used the following rules.

* For `Expr a`, open one layer as `Sum a (List child)`. Replace each
  exact occurrence of `Expr a` with the same fresh child type, including
  occurrences inside a field. For `layer` and `roll`, put `Expr a` back
  in those positions. Leave the runtime representation alone.
* Give `derive` one operation per distinct field domain. A caller
  supplies the operation on `List child`. Only a direct child field
  takes the existing final child operation. For a node with a callee
  and an argument list, the caller can supply both `map go` and `go`.
* Keep [the visitor's abstract child type](../src/Surface/Typed/Check.hs)
  local. A visitor may call back on an element of the list. Passing a
  rebuilt parent or the result of `original` to the callback must fail.
  Actual recursive calls still go through the ordinary termination check.

For example, with the existing [Transform](../examples/surface/Transform.surface)
library, this visitor changes the children to their sizes, then adds them.

```haskell
import Transform
data Expr a = Var a | Call (List (Expr a))

size t = descend (structure Expr) visit t Unit
visit _ call here arg =
  count (transform (structure Expr) id (map (\child -> call child arg)) here)
count (L _) = 1
count (R xs) = 1 + sum xs
```

Proving a `Functor` implementation is a further step. The current
[mapping prover](../src/Surface/Typed/Mapping.hs) sees a list field as
opaque. It rejected the identity law for a recursive map over `Expr`.
Treating the entire list as one child would apply the induction
hypothesis to the wrong type. Keep this rejection until the proof can
combine the container's laws with induction on individual elements.

## A separate bug in recursive calls

Testing the generic fold exposed a failure that also affected ordinary
binary trees. In [the regression case](../test/cases/ok_tree_join.surface),
the source adds one to the result of a case expression. One branch
recursively counts two subtrees. The direct interpreter counted 3 and 5
nodes, while compiled Core returned 1 and 2.

The compiler assigned tags to the two return sites before assigning the
tag for the outer addition. The dispatcher put the addition first.
Matching the dispatch order to the assigned tags fixed the binary tree,
the wrapped list fold and the prototype visitor. This correction is
independent of the proposed type rule.

## Acceptance tests for the extension

1. Compare the wrapped and unwrapped programs above on both backends.
   Test empty, deep and wide inputs, nested binding pairs, mixed direct
   and list children, and a polymorphic tree instantiated at two types.
2. Exercise `layer`, `roll`, `derive` and `descend` across module boundaries.
   Reject private structure access, escaping child types, changed
   parameters, stored operations and recursion on reconstructed parents.
3. Check every accepted fold against the direct IR interpreter, then check
   both resource predictors. Include the one-field `Rose` counterexample
   and cases with several return sites inside a branch.
