# How far does binding take us?

Design test for the [surface calculus](surface-calculus.md), 2026-12-15.
The examples use the proposal's notation. The [equality experiment](experiments/surface/Equality.surface)
runs in the current language.

**Keep the three kinds of requirements.** A module used in a lexical scope
can share a private domain using ordinary abstraction. A concrete structural
derivation can use ordinary binding and folds. The missing piece for automatic
derivation is a way to present the **visible declaration** to a library.
I propose one rule for elaborating that description. It adds no runtime
operations. A fully general function taking an unknown algebra or an escaping
package of hidden types would go beyond this result.

## 1. A module is a client checked before binding

Take two implementations of a counter. One stores a numeral, another a list
of units. Their tree encodings happen to coincide. A third could use a pair
of a count and some private bookkeeping. The following signature abbreviates
a list of requirements.

```
Counter =
  S domain
  start : S
  tick  : S → S
  read  : S → Nat
  law read start = 0
  law [s : S] read (tick s) = 1 + read s
```

The equalities here compare naturals. A consumer of a counter can write

```
use C as Counter in
  let once  = tick start
      twice = tick once
  in read twice
```

Elaborate the entire body before looking up C's implementation.

```
([S domain, start : S, tick : S → S, read : S → Nat, laws]
    let once = tick start in read (tick once)) [supplies of C]
```

The result is 2 by two uses of the second law and one of the first.
The checker need never unfold a counter. The provider of the list version
discharges the laws using the two defining equations of length.

### Sharing and separation

All occurrences of S introduced by this binder refer to **one** rigid name.
Within its scope, `read (tick start)` works. Open a second independent
counter D and the client is checked under two names, S and T. Passing
C's start to D's tick fails even if the same implementation is supplied
twice. A lexical alias of C reuses S. To share an existing S, require
additional operations on that name instead of introducing T.

This suggests a simple rule for the surface language. Open a named module
once around all its clients. Imports and aliases of that binding use the
same name. Two independent openings make no promise of interchangeability.
Each client can still be checked separately against the same signature.

### The scope check matters

Suppose C chooses `S = Nat`. A naive expansion can accept
`use C as Counter in start`, substitute Nat and let a caller do arithmetic
on the result. That would expose the representation.

Check the following side condition **before substitution**.

```
Γ, Δ ⊢ body : B           Γ ⊢ supplies satisfy Δ
Γ ⊢ B well formed         Γ ⊢ any escaping obligations well formed
────────────────────────────────────────────────────────────────────
Γ ⊢ use supplies as Δ in body : B
```

Here Δ contains all the private names. Check the full outward interface,
including remaining requirements and refinements. During inference,
apply the same check to solutions of unknowns from Γ, as demonstrated
in the [capture study](surface-capture.md). Discharge obligations
involving private names locally. For example, returning a public Nat with a
postcondition mentioning private `read` also fails. A public fact proved
using the laws, such as equality to 2, can escape. Reuse §2 binding for the
computation once this check succeeds. Ordinary transparent application still
permits a domain to appear in its result.

This encodes **using** a private package with a statically known provider.
It does not encode choosing between heterogeneous packages at runtime,
returning one as a value, or passing a universally quantified client to
an arbitrary function. None of those is needed to share S among these
operations.

### Across host steps

Put the stateful client and the host adapter in the same scope.

```
client = [Counter, s : S]
           let t = tick s in (t, read t)

adapter = [Counter, load : Raw → S, save : S → Raw, raw : Raw]
            let (t,n) = client [Counter, s = load raw]
            in (save t, n)
```

The client sees only Counter. The adapter has two more operations. Supply
all of them together, leaving the public interface `Raw → Raw × Nat`.
A step wrapper handles the input, size annotations and output encoding
of spec §8. The example ignores the input. The compiler keeps no private
type identity in the saved tree.

The provider must handle arbitrary raw seeds. One implementation saves a
count n as the singleton list [n], loads a well-formed singleton numeral,
and otherwise returns start. Zero therefore initializes the counter.
For uninterrupted sessions require the laws

```
read (load zero) = 0
[s : S] read (load (save s)) = read s
```

These suffice for the counter's observable trace. By induction a fresh
session emits 1, 2, 3, … . For a richer interface, restoring the same
count might lose observable state. Then require preservation of the
relevant relation across save and load. Changing the wire format can
still break saved sessions. Equivalence on *all* raw seeds needs an
agreement about decoding, and the host can observe the saved trees.

## 2. What a derivation needs to know

Try to define `equal : [A domain, x : A, y : A] Bool`. Section 7 of the
calculus permits the total relation connecting every pair of inhabitants.
The result must then be the same Bool for all input pairs. Ordinary binding
cannot discover equality for an opaque A.

Even `mapF` alone cannot solve the problem. In `F R = 1 + (A × R)` it
leaves A alone. Mapping over recursive positions gives no comparison on A.
A derivation must see the outer structure and must receive an operation
for each opaque field. It can rely on exactly those distinctions.

### One proposed elaboration rule

Give a visible declaration a finite description with five cases. A library
supplies the corresponding definitions in a store H. At the derivation
site expand the description with that store and the chosen field operations.

```
interpret H 1          = H.unit
interpret H (field D)  = H.field [evidence for D]
interpret H R          = H.child
interpret H (P × Q)    = H.both   [interpret H P, interpret H Q]
interpret H (P + Q)    = H.choice [interpret H P, interpret H Q]
```

The description records the **declared** structure. Mark each occurrence
of a field or recursive position before specialization. A parameter
instantiated with the enclosing domain is still a field. A field of domain
Nat may use parity equality even though Nat itself has structure. Unit here
means an empty constructor payload. A private declaration can withhold its
description and export only a derived operation.

This is one bounded walk over a finite description. The child case stops
at R. No source text, name creation, arbitrary compiler inspection or
per-instance search is involved. Bind the resulting open definitions using
§2. Check each application against the domains at that node. A malformed
interpretation can fail at a specific node. An unavailable field operation
remains a named requirement, subject to the declared public interface.

For instance, for `Shape = Circle Nat | Rect Nat Nat` the resulting
definition is equivalent to

```
choiceEq [fieldEq [natEq], bothEq [fieldEq [natEq], fieldEq [natEq]]]
```

Here `bothEq` and `choiceEq` take **operations** as requirements. The
former compares corresponding components. The latter rejects unequal tags
and invokes the selected operation on matching payloads. No shape-specific
logic is needed in the library.

There is a real limit to the claim about binding. In this calculus we can
name `bothEq` and partially supply it. We cannot take an arbitrary
polymorphic `both` with operation parameters as a single requirement of
the form `f : A → B`. Nor can a quantified domain stand for an unknown
family of result interfaces indexed by a layer. Treat `interpret` as
elaboration over a known declaration and known store. Do not promise that
it is already an ordinary higher-order function. If we later need to
verify an arbitrary interpreter once for all shapes, revisit the static
interface language. Constructor names for rendering are a separate test.

## 3. Recursive equality using only first-order folds

There is a second obstacle. Folding the first tree into a function expecting
the second tree would require a function as the fold's result domain.
The calculus permits only data there. A fold giving each child a Bool
instead would have to know its partner before computing that Bool.

We can do it with two ordinary folds. The first counts constructor visits
in the left argument. The second iterates a comparison of one layer at a
time using that count. Both folds return data.

```
T       = μR.F
Work    = Failed | Pending (List (T × T))
Match D = (D × D × Work) → Work
```

`Match D` is an abbreviation for an operation signature. For each piece of
the layer, the library supplies these operations, here written as equations.
Every operation propagates Failed.

```
unit   ((), (), w)                 = w
field  [eq] (x, y, w)              = if eq (x,y) then w else Failed
child  (x, y, Pending ps)          = Pending (cons ((x,y), ps))
both   [a,b] ((x,y), (u,v), w)    = a (x,u, b (y,v,w))
choice [a,b] (left x, left y, w)   = a (x,y,w)
choice [a,b] (right x, right y, w) = b (x,y,w)
choice [a,b] (_, _, _)             = Failed
```

For instance, `both` requires `a : Match P` and `b : Match Q` and yields
`Match (P × Q)`. Interpreting `1 + (R × (A × R))` gives

```
choice [unit, both [child, both [field [eqA], child]]]
```

Use the result as `match : Match (F[T/R])`. The rest of the algorithm is
independent of the shape.

```
advance Failed                        = Failed
advance (Pending nil)                 = Failed
advance (Pending (cons ((x,y), rest))) =
  match (unroll x, unroll y, Pending rest)

equal (x,y) =
  let initial = Pending (cons ((x,y), nil))
  in case iterate (count x) advance initial of
       Pending nil ⇒ true
       _           ⇒ false
```

Here `iterate` is a Nat fold. For `count`, interpret the same description
with recursive positions replaced by Nat. Unit and fields contribute zero,
a recursive position contributes its supplied count, products add, and sums
choose the matching arm. Fold with one added for the current constructor,
including a leaf. The whole tree algorithm can now be specialized to
`count : T → Nat` and `advance : Work → Work` without quantifying over F.

**Why the count suffices.** For a pending list sum the counts of the left
trees in its pairs. Initially the sum is `count x`. Each successful step
removes a root and retains each corresponding child exactly once. The sum
decreases by one. Tags and fields are checked at that root. A mismatch
makes failure permanent. Since every tree contributes at least one, success
at zero means the list is empty and all corresponding positions matched.
Equivalence laws follow by structural induction when all field comparisons
are equivalences. A claim of exact structural equality requires exact field
equality too.

**Cost.** This is a witness to expressivity. It counts the entire first
tree even for a mismatch at the root, allocates pending pairs and runs the
remaining iterations after failure. A direct comparison can stop early.
The [structural recursion study](surface-descent.md) compares these
folds with direct equations and a derived comparison that passes a
changing second argument while descending on the first. Spec §11.2
already admits this pattern. Derive the cost program from the
implementation actually selected.

### Executable check

[Equality.surface](experiments/surface/Equality.surface) implements the construction
for a tree of naturals. The updated experiment shares one hand-written
[layer description](experiments/surface/TreeLayer.surface) between matching,
counting and rendering. The current compiler has no opacity check or
automatic description expansion. The experiment uses `Any` for intermediate
payloads and `foldr` on a numeral spine for iteration.

```sh
printf '((1,[1,2,1]),(1,[1,0,1]))\n' | result/bin/newlang run experiments/surface/Equality.surface
```

These two one-node trees differ only in the label, 2 versus 0.
The result `[1, (1, 1)]` contains a pair of answers for each binding
(fold, direct). In the current tree printer the pair (0,0) prints as 1.
Exact equality rejects the pair and parity accepts it.

For a bounded check, start with the singleton collection containing Leaf.
Twice replace the collection with Leaf plus every Node formed from two
previous trees and a label in {0,1,2}. This yields 49 trees. Compare every
ordered pair against literal tree equality and equality after reducing each
label modulo two. Both algorithms agreed with both expectations on all
2,401 pairs on each of the arena and interpreter backends.

Run the [bounded check](experiments/surface/CheckEquality.hs) from the
repository root with a built compiler at `result/bin/newlang`.

```sh
runghc experiments/surface/CheckEquality.hs
```

## 4. Decision

Keep the calculus small. Add scoped hiding as a restriction on binding
and test the finite interpretation rule as elaboration. The first handles
static abstract modules. The second makes a declaration's structure
available only where permitted. Neither requires a change to core trees.

The [follow-up study](surface-structure.md) tests a renderer needing
constructor names and an independent client. It shows how to replace the
per-use expansion with an open definition generated once, and identifies
the extra static signatures needed to check that definition independently.
