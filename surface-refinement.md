# Deriving refined fields from a structural predicate

Design experiment, 2026-12-15. The [list result](surface-selection.md)
generalizes to the finite inductive domains of [§4](surface-calculus.md).
For example, with a total predicate p on A,

```
{t : Tree A | allTree p t}   ≡   Tree {x : A | p x}
```

Read ≡ as having the same inhabitants after erasing refinements. The
conversion preserves each value, including its shape. A client that knows
`allTree positive t` can immediately pass t to a function expecting
`Tree Positive`. A client that only knows `Tree Nat` still owes the proof.

**Recommendation.** Derive the predicate in a library. Check once that
each handler computes membership in the corresponding refined domain.
Transport that fact through the declaration and its fold. This gives
the checker a reason to use the equivalence without privileging the
names Tree, allTree or positive.

## 1. A fourth use of the same declaration

Use the [description](experiments/surface/TreeLayer.surface) already shared by
equality, rendering and counting. The new library has `K D = D → Bool`.

```haskell
always _ = True
conjoin a b (x,y) = a x && b y
branch a _ (L x) = a x
branch _ b (R y) = b y
ignoreName _ p = p

allTree p = foldTree (treeLayer always conjoin branch ignoreName p id)
```

The [executable version](experiments/surface/AllTree.surface) uses `derive`
with `structure Tree`. The fold has already
replaced each child with its Boolean result. Hence the operation for
a child is identity. The field operation is p, even if A is also Bool.

Expanding the application gives the familiar equations.

```haskell
allTree p Leaf         = True
allTree p (Node l x r) = allTree p l && p x && allTree p r
```

Leaf satisfies even the constantly false predicate on labels. The law
proves nothing about the existence of a label.

The two library laws compose. Suppose each label is a list of divisors
and a producer has established `allTree (every positive) t`.

```
{t : Tree (List Nat) | allTree (every positive) t}
  ≡ Tree {xs : List Nat | every positive xs}
  ≡ Tree (List Positive)
```

Now `mapTree (map (divide n)) t` is safe. The tree library needs no
knowledge of lists or division. An empty list is still admissible, so
`mapTree first t` would require a further fact.

## 2. What the checker can establish once

Relate a predicate q on D to a subdomain D′ of D when, for every x in D,
`q x` is true exactly when x belongs to D′. This is a reasoning principle
for the checker. No runtime operation inspects an abstract domain.

| Position | Predicate result | Membership condition |
|---|---|---|
| Unit | True | Unit is unchanged |
| Product | Conjunction | Both components belong |
| Left or right | Selected predicate | The payload belongs to the selected summand |
| Constructor name | Unchanged | The label adds no constraint |

The signature alone admits disjunction at a product. It also admits a
handler that ignores a component. But a handler restricted to observing
each component through its supplied predicate can distinguish at most
four pairs of answers. Check all four. Unit contributes one case and
each sum arm contributes two. Check that naming simply returns the
predicate. **Nine Boolean cases and the naming rule suffice for the
whole library**, independent of the number and arity of constructors.
This argument requires that the observations really are restricted.
A handler that inspects a name or calls an unknown helper needs further
reasoning.

For any finite layer expression, supply related predicates and domains
at its slots. The table proves by induction on the expression that its
result is related as well. A fixed field that is to remain unchanged
gets the constantly true predicate. A field being refined gets p.

Now take a finite value of `T A = μR.F(A,R)`. Assume the equivalence
for each proper child. The fold substitutes a bit for that child, and
by induction that bit records precisely whether the child belongs to
`T {x : A | p x}`. Reading the bit with identity supplies exactly the
membership answer required at that position. The layer argument gives
the result for the parent, including the base case with no children.
This second induction is on values. It requires no recursive static
definition or depth bound.

## 3. Where the correspondence stops

* **Slot identity matters.** In `Tree (A × B)`, checking just the first
  component yields `Tree ({x : A | p x} × B)`, even if both parameters
  are later bound to Nat. In `data Twice A = Twice A A`, claiming
  `Twice {x : A | p x}` requires both occurrences. With p positive,
  `Twice 1 0` witnesses the difference.
* **Keep the same bindings.** The fold and description must belong to
  the same declaration. Each recursive slot must receive the result for
  its own child. The predicate includes its captures. Evidence for
  `allTree (above m) t` cannot be reused at an unrelated threshold n.
* **Respect abstraction.** Use a declaration-derived description or an
  independently justified view. A private implementation can export a
  checked law while withholding its structure. A type constructor with
  hidden invariants grants no automatic change of parameter. For example,
  a cached count might depend on which domain was supplied.
* **Use the direction proved.** A predicate that additionally demands
  a nonempty tree may justify a refined view on success. It cannot be
  recovered from refined fields alone. The prototype checks equivalence.

Choose layout after erasing these refinements. A proved postcondition
permits a change of view with no rebuilding or retesting. An explicit
`if allTree p t` still pays for evaluating the predicate. The successful
branch may use the view. The compiler never inserts the test implicitly.

## 4. Evidence and limits

From the repository root, with the current compiler at `result/bin/newlang`,

```sh
runghc -isrc -iexperiments/surface -Wall -Werror -Wno-x-partial experiments/surface/Infer.hs
runghc -Wall -Werror -iexperiments/surface/structure experiments/surface/structure/Main.hs
runghc -Wall -Werror experiments/surface/CheckEquality.hs
```

1. [Inference](experiments/surface/Infer.hs) recovers `D → Bool`.
   [The law checker](experiments/surface/PredicateLaw.hs) checks the
   parsed handlers and the application of the fold. It accepts conjunction
   in either order and rejects disjunction, dropping either input, rejecting
   unit, ignoring a sum arm, discarding child results and shadowing id.
   It recognizes a small fragment of patterns and Boolean expressions.
   The experiment supplies the matching fold and description and assumes
   the indicated imports. A compiler would use resolved binding identities.
2. The [typed model](experiments/surface/structure/Refinement.hs) gives
   the same open description two interpretations. One builds a
   [predicate](experiments/surface/structure/Predicate.hs). The other
   enumerates possible input bits with expected membership, independently
   at each occurrence. This gives five cases for a list layer, nine for
   a tree and seventeen for a tree labeled with a pair. It checks both
   mixed and repeated fields. The enumeration is a test oracle. The
   library proof above avoids enumerating entire layers.
3. [Both backends](experiments/surface/CheckEquality.hs) agree with a
   direct recursive reference on all 49 trees of depth at most two with
   labels in {0,1,2}. On the same inputs the typed model checks positivity,
   reuses the tree via Haskell's representation coercion inside the module
   defining Positive, and divides by each label. An independent reference
   checks each label at the division site.

The inductions above justify the proposed general rule. The compiler
currently executes the predicate. Automatic use of this rule in client
inference and proof of a particular producer's postcondition remain
separate work.
