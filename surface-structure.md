# A declaration as an open definition

Design proposal, 2026-12-15. This revisits the finite expansion in
[the binding study](surface-binding.md). The question is whether a library
can interpret a data declaration without asking the compiler to walk its
structure for each derivation.

**Yes, if we present the declaration as an open definition.** The current
compiler can already specialize this version. Checking the definition
once, before its consumers are known, needs two extensions to the
[calculus](surface-calculus.md). Automatic presentation of a conventional
`data` declaration still requires the front end to record its structure.

## 1. Write the structure once

Here is the entire description used in [TreeLayer.surface](experiments/surface/TreeLayer.surface).

```haskell
treeLayer unit both choice named field child =
  choice (named "Leaf" unit)
         (named "Node" (both child (both field child)))
```

Read the body as the sum of an empty constructor and a product of three
positions. It contains two references to child. Neither reference calls
treeLayer. One finite layer describes trees of arbitrary depth.

The original five cases simplify. A field and a recursive position are
ordinary parameters. Each occurrence uses the supplied operation.
Constructor names enter through a new parameter named, which takes a text
literal and an operation. A consumer can discard the literal. No facility
for looking up identifiers is needed.

Here are the three uses in the experiment. Each cell describes what the
library supplies at that position.

| Parameter | Render | Count children | Compare one layer |
|---|---|---|---|
| unit | Empty text | Zero | Leave work unchanged |
| both | Join with a comma | Add | Thread pending work through both |
| choice | Render selected arm | Count selected arm | Require matching tags |
| named | Wrap in `Name(...)` | Ignore name | Ignore name |
| field | Given printer | Zero | Given equality |
| child | Already rendered text | Already computed count | Enqueue a pair |

For rendering, the child operation is identity on text. The fold supplies
the rendered subtrees. For comparison, children are still trees. The same
description works because a caller chooses both the child domain and the
operation on it.

## 2. What would make this an ordinary checked definition?

Start with the §2 binding rule. Keep domains, values and computations
distinct. Allow two more things in a **static** requirement list.

1. A previously abstracted definition can itself be required by its open
   signature `[Δ] B`. A single supplied definition must work for every
   permitted binding of Δ. It can be applied at several domains.
2. A name K may stand for a family of operation signatures indexed by a
   domain. Write `K : Domain → Op`. For this test, Op ranges over single
   operations between data domains. A concrete K is an open signature
   abbreviation such as `[D domain] (D → Text)`. There is no inspection of
   signatures, conversion to data, or quantification over all kinds.

The second level matters. The result of both depends on its two input
domains, and the *form of the operation* depends on the library. Merely
binding a fresh result domain would lose that connection.

```
Algebra K =
  unit   : K 1
  both   : [P domain, Q domain, p : K P, q : K Q] K (P × Q)
  choice : [P domain, Q domain, p : K P, q : K Q] K (P + Q)
  named  : [P domain, label : Text, p : K P] K P

Layer A R = 1 + (R × (A × R))

treeLayer : [A domain, R domain, K : Domain → Op,
             Algebra K, field : K A, child : K R] K (Layer A R)
```

Algebra is a group of requirements. K is rigid while checking treeLayer.
The only way to use a `K P` there is to pass it to a suitable consumer or
return it. In particular the body cannot call it with a guessed argument.

Check from the leaves. The inner both yields `K (A × R)`. The outer both
yields `K (R × (A × R))`. The two named applications preserve their indices.
Finally choice yields the advertised result. The two occurrences of both
instantiate **the same binding** at distinct domain pairs. A requirement
for one monomorphic operation would fail at this point.

For the three clients, bind K as follows. T is the whole recursive tree,
and Work holds pending pairs of T as in the binding study.

```
Render D  = D → Text
Count D   = D → Nat
Match T D = (D × D × Work T) → Work T
```

Given a concrete algebra, the compiler can obtain K from its declared
signature. Infer the P and Q of the inner calls by checking treeLayer
with rigid K. Do not attempt to discover an arbitrary family from a few
examples of its results. If a library needs to declare the family once,
ordinary users of its derivations should still be able to omit it.

### What remains in the front end

A handwritten definition needs no structural expansion. To provide the
same convenience for `data Tree A = Leaf | Node (Tree A) A (Tree A)`,
elaborate the declaration once into its layer domain, constructors and
the open definition above. Record recursive occurrences and field slots
before substituting types. Multiple independent slots can take different
operations even if their domains coincide. Repeated uses of a single bound
slot reuse its operation.

A module chooses whether to export that definition. Keeping it private
lets the module export a renderer without exposing all its constructors.
An exported description discloses its structure and labels to an arbitrary
consumer. An equality implementation ignoring names provides no protection
against another interpretation that prints them.

There is **no** new rule for evaluating `interpret H F` at each use.
The compiler still specializes applications. This distinction matters
when a new library appears after the declaration was checked.

### What the signature cannot prove

A handwritten description could rename Leaf to Empty. It would still
type-check. Two fields of identical domain could be accidentally interchanged
where the layer type allows it. A declaration-derived description must
preserve order, slot identity and labels by construction. For a user-defined
view, its correspondence to some other declaration is a separate contract.

The signature also does not establish the laws of a supplied comparator.
Inherit equivalence only from lawful field operations and law-preserving
combinators. The structural induction in the binding study is still needed.

## 3. Static termination and erasure

The proposed fragment is deliberately narrower than general compile-time
evaluation. Check only the static wiring with the following restrictions.

* Static definitions are finite, acyclic bindings. They may accept and
  partially apply other static definitions. No recursive static bindings,
  self-referential signatures or recursive families.
* Give every static argument a fixed simple sort. Forget the indices
  for this termination check only. Domains, operation signatures and
  residual operations have base sorts. A family of operation signatures
  has sort domain → signature. An open definition has the arrow sorts of
  its static arguments and result. Keep all index checks during typing.
* Runtime expressions, including captured labels and fields, remain code.
  A binding may construct a residual operation that branches on an input.
  It cannot inspect a runtime result to choose the next static signature.
  Recursion in that code is checked by the existing descent rules.
* After specialization, no signature argument or algebra dictionary
  remains. Text used in a renderer is ordinary data whose use is charged.
  Derive costs after lowering the resulting program.

The intended termination argument replaces each acyclic definition by its
body, treats residual code constructors as constants and reduces static
applications in the simply typed lambda calculus. The same erasure must
apply to the arguments of partially applied templates. Each static beta
step must correspond to reduction there, with no new computation hidden
in type equality. The argument applies only to the proposed restrictions.
The existing elaborator would require a separate proof. Termination gives
no useful bound on specialized code size.

## 4. Two executable checks

From the repository root, with the current compiler at `result/bin/newlang`,
run both checks.

```sh
runghc -Wall -Werror experiments/surface/CheckEquality.hs
runghc -Wall -Werror -iexperiments/surface/structure experiments/surface/structure/Main.hs
```

The [newlang experiment](experiments/surface/TreeLayer.surface) supplies the
same definition to [count and comparison](experiments/surface/Equality.surface)
and an [independent renderer](experiments/surface/RenderTree.surface). It exercises
the existing specializer with hand-written structure and the old untyped
payloads. Each backend passed 49 renderings and 2,401 ordered pairs under
both exact and parity equality, checked against independent expectations.

The [typed model](experiments/surface/structure/Structure.hs) uses Haskell
to test the proposed interface. The [declaration](experiments/surface/structure/Trees.hs),
[renderer](experiments/surface/structure/Render.hs) and
[comparators](experiments/surface/structure/Compare.hs) import only the shared
algebra from this experiment. The [client](experiments/surface/structure/Main.hs)
connects them. It checks two printers, both equalities and the case where
field and child are both text. Hiding the field of a node with two leaves
produces `Node(Leaf(), _, Leaf())`. The two child strings survive.

The Haskell record with polymorphic members models static binding.
It provides no evidence about newlang's eventual inference, erasure or
proof automation. Conversely, the current compiler demonstrates execution
but cannot enforce the proposed abstract signature.

## 5. Recommendation

Use open definitions for visible structure. Keep the finite expansion in
the binding study as a simpler fallback if the extra static signatures
prove too costly. Both approaches preserve the current runtime universe.

The [inference experiment](surface-inference.md) recovers the treeLayer
signature given Algebra and checks each of the three libraries. It also
shows when two different families satisfy the same implementations and a
library author has to choose the intended interface.
