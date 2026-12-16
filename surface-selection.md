# From a result law to an element domain

Design experiment, 2026-12-15. This follows [the callback study](surface-callbacks.md).
The [contract prototype](experiments/surface/Contracts.hs) explores a
selector parameterized by a predicate.

```haskell
keep p xs ensures \ys -> every p ys
keep p [] = []
keep p (x : xs) = if p x then x : keep p xs else keep p xs

heads = compose (map first) (keep nonempty)
```

The prototype infers `heads : List (List A) → List A` with no outstanding
precondition. For example, `[[], [2,3], [], [7]]` gives `[2,7]`.
The [typed program](experiments/surface/Selection.surface) specializes
the selector to `nonempty`, proves `keep xs ensures \ys -> all nonempty ys`
and computes `mapMaybe headMaybe (keep rows)`.

## 1. One fact, two presentations

Define every by ordinary list equations.

```haskell
every p []       = true
every p (x : xs) = p x && every p xs
```

For a total predicate p on A, the following domains have the same
inhabitants in the same representation.

```
{ys : List A | every p ys}   ≡   List {x : A | p x}
```

The empty list belongs to both. A cons belongs to either when its head
satisfies p and its tail belongs to the corresponding domain. Induction
on the tail finishes the argument. This is a static change of view.
No traversal, rebuilding or additional predicate test is required.

The direction matters for inference. The postcondition says something
about a particular result. Viewing it as a list of refined elements
makes exactly that fact available to the next polymorphic consumer.

```
keep nonempty  : List (List A) → List (NonEmpty A)
map first      : List (NonEmpty A) → List A
heads          : List (List A) → List A
```

Neither the length law for map nor a special rule for composition is
needed. The test defines `compose f g x = f (g x)` in the client and
withholds map's length law. Another client uses the very same producer.

```haskell
quotients n ds = map (divide n) (keep positive ds)
```

Its inferred domain is `Nat → List Nat → List Nat`. The result law now
establishes positivity of each divisor.

## 2. Check the producer with p abstract

The producer needs to know only that p is a total predicate on its element
domain. The proof of the law has three cases.

* The base returns the empty list, which satisfies every p.
* When p x holds, emitting x is justified. The recursive result satisfies
  every p by induction on the proper tail.
* Otherwise keep returns the recursive result and the same hypothesis
  suffices.

This proof uses the fact that the recursive call receives the **same p**.
It makes no assumption about p on the original tail. The checker rejects
returning that tail unchecked, emitting x on the false branch, and using
the original list as recursive input. It also rejects a function that
returns its input unchanged. Take a singleton and the constantly false
predicate as a counterexample.

A producer that always returns the empty list passes. So could one that
duplicates every matching element. The law establishes the safety of
the next consumer. To specify filtering exactly we would also have to
account for which elements are retained, their order and multiplicity.
Avoid charging a client that only needs element safety for those stronger
proofs.

## 3. What the client may conclude

The [proof fragment](experiments/surface/ElementLaw.hs) issues a checked
interface independently of the client. The [inference experiment](experiments/surface/Contracts.hs)
reads this interface without inspecting the producer's clauses. Supplying
a predicate specializes the guarantee on the eventual result, even if
the list argument remains open. The input list keeps its original domain.

| Client | Decision |
|---|---|
| `map first (keep nonempty xs)` | Accept arbitrary lists of lists |
| `map second (keep nonempty xs)` | Reject the missing length-two guarantee |
| `first (keep nonempty xs)` | Reject the missing guarantee that the outer list has an element |
| `map first (keep p xs)` for an opaque p | Infer a narrower input with nonempty elements |
| The same call on `[[]]` with opaque p | Reject |
| A parameter named nonempty hiding the known predicate | Treat it like any other opaque p |

The opaque case is instructive. The checker can still choose NonEmpty A as
the element domain of keep, so it accepts a client requiring that stronger
input. In a more expressive system another possible interface would take
arbitrary lists and require a law that `p x` implies `nonempty x`. These
put the obligation on different providers. The prototype does not infer
such implication laws.

## 4. Scope of the result

The implementation recognizes the two defining equations of every and a
small grammar of structural list producers. Both the predicate and producer
can be renamed. Its proof checks an abstract predicate by analyzing both
truth values of the current test. The client recognizes unary predicates
whose public truth summaries express bounds on natural values or list
lengths. The concrete summaries for nonempty and positive are trusted
imports. An unknown predicate retains the ordinary element domain.
There is no general proof engine for arbitrary user-defined predicates
or data structures in this experiment.

In the original experiment a partial first-element match needed the
result law. In the typed program `headMaybe` handles both list shapes,
so the proof of the selector's postcondition is independent of coverage
in the consumer. The compiler accepts the full program and the selector
alone, each with or without the postcondition.

## 5. Reproduction

Run from the repository root with a compiler at `result/bin/newlang`.

```sh
runghc -isrc -iexperiments/surface -Wall -Werror -Wno-x-partial experiments/surface/Contracts.hs
runghc -isrc -Wall -Werror -Wno-x-partial experiments/surface/CheckSelection.hs
```

The [runtime check](experiments/surface/CheckSelection.hs) enumerates all
outer lists of length zero through three with rows of length zero through
two over {0,1,2}. Both backends matched an independent reference on all
2,380 inputs. These tests check the behavior of this implementation of
keep. The separate abstract proof establishes the weaker result law.

## 6. Design consequence

Prefer a single programmer-facing contract. A library author should be
able to state `every p result` and have the checker recover the refined
element view when needed. The [structural refinement study](surface-refinement.md)
applies the library extensibility test from spec §9.3. It derives the
same connection for a tree with labels and two recursive children and
gives a general argument for visible sums of products.
