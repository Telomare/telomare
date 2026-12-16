# Passing a function with a precondition

Design experiment, 2026-12-15. This extends the [contract study](surface-contracts.md)
and its [executable checker](experiments/surface/Contracts.hs).

**A function that requires P on its argument is total on the domain
refined by P.** Let ordinary polymorphic instantiation choose that domain
when a client supplies the function as an argument. The consumer must
still be able to obtain values in the chosen domain.

## 1. What happens to the obligation?

```haskell
first (Cons x _) = x
heads xss = map first xss
```

The pattern match gives first the domain `List A` and the obligation
`length xs > 0`. Name the corresponding refinement.

```
NonEmpty A = { xs : List A | length xs > 0 }
```

For a direct call `first xs`, prove the condition at xs or pass it to the
caller under the relevant branch guard. For a callback, the future argument
has no name in the current expression. Put the condition on the callback's
input instead.

```
first    : NonEmpty A → A
map      : [X domain, Y domain] (X → Y) → List X → List Y
          X = NonEmpty A
          Y = A
map first : List (NonEmpty A) → List A
```

The resulting type is equivalent to requiring `all nonempty xss` on a
list of lists. An empty outer list is valid. A singleton outer list
containing the empty list is invalid. Learning that the outer list has
positive length tells us nothing about its elements.

Only the polymorphic signature of map is used here. Removing its length
postcondition leaves the inferred type unchanged. That postcondition
matters for a different expression, `first (map first xss)`. There the
inner callback requires nonempty elements and the outer call requires
a nonempty result. The length law transports the second condition back
to the input spine.

## 2. Who gets to choose the domain?

Compare three user definitions. The checker infers their signatures from
their bodies.

```haskell
apply f x = f x
via xs f = map f xs
feed f = f nil
```

| Use | Result | Reason |
|---|---|---|
| `apply first xs` | Requires length xs > 0 | The caller can supply an eligible x |
| `via xss first` | Requires a list of nonempty lists | The same element domain occurs in the list and the callback |
| `feed first` | Rejected | feed supplies its own empty list |

In feed, only the element domain A is flexible. The callback must accept
**every** List A. Choosing A cannot eliminate the empty list. In via,
the entire input domain of the callback is flexible. This difference is
visible in the signatures alone.

The same rule gives additional examples in the prototype.

| Expression | Inferred result or requirement |
|---|---|
| `map (map first)` | `List (List (NonEmpty A)) → List (List A)` |
| `map second` where `second xs = first (rest xs)` | Each input list must have at least two elements |
| `map (divide n)` | `List Positive → List Nat` |
| `selectBy first` with `selectBy : (X → Bool) → List X → List X` | `List (NonEmpty Bool) → List (NonEmpty Bool)` |

The last result preserves the input refinement because selectBy returns
elements of X. This is different from discovering a new property of the
output by reasoning about which predicate was used for selection.

## 3. A small checking rule

Write `A ≤ B` when any A can be used as a B. For an operation supplied
to a consumer, match its signature in these directions.

```
supplied : S → T      requested : X → Y
X ≤ S                 T ≤ Y
────────────────────────────────────────
the supplied operation meets the request
```

The consumer chooses arguments from X. Every such argument must meet the
supplier's condition. The supplier in turn guarantees that the result can
be used as a Y. Products and immutable lists preserve the direction of
this relation in their components. A stronger lower bound can satisfy
a weaker one on the same domain. These rules grant no new observations
on a rigid opaque domain.

The experiment implements the following restricted strategy.

1. Instantiate the callee's quantified domains afresh. Infer the actual
   arguments, retaining their evaluation obligations.
2. When one callback parameter remains, collect unguarded lower bounds
   depending solely on that parameter. Take the strongest one. Retain
   ordinary calls with multiple-argument relationships in the existing
   contract system. Reject a callback conversion that would discard a
   guard or an unaccounted capture.
3. Before checking an application, collect bounds on each directly shared
   flexible callback input. Choose a common refinement for that input.
   This step proposes a binding. It does not establish that the binding
   works.
4. Check every argument and result in the directions above. Solve still
   flexible unknowns by unification, preserving refinements. At a direct
   value argument an outer bound can instead be proved using facts about
   that particular value. The ordinary linear solver also checks whether
   an advertised input bound suffices for an implementation's obligations.
5. Generalize and check for private names as in the contract study. Bounds
   participate in substitution, occurs checks and scope checks. They erase
   with the rest of the static interface.

This is intentionally incomplete. The representation `AtLeast n T` in
[the unifier](experiments/surface/Unify.hs) models natural values and list
lengths. It is a test fragment of predicate refinement. It adds no syntax
requirement for general users.

## 4. Two callbacks sharing an input

```haskell
both f g x = (f x, g x)
second xs = first (rest xs)

one xs = both first second xs
two xs = both second first xs
```

Committing to the first callback's domain immediately made one fail
and two succeed. Both callbacks use the same X. Their requirements give
two upper bounds on X under the inclusion order.

```
X ≤ { xs | length xs ≥ 1 }
X ≤ { xs | length xs ≥ 2 }
```

The largest common choice is their intersection, here lists of length
at least two. Both orders now infer that same requirement. For independent
inputs the bounds must remain separate. Intersection is justified by
the shared domain variable, never by a coincidence of representation.

The prototype combines direct lower bounds in one application. It does
not promise order independence across separate partially applied definitions
or principal solutions for arbitrary nested subtype constraints.

## 5. The limit of a uniform interface

```haskell
twice f x = f (f x)
dropTwo xs = rest (rest xs)
```

For dropTwo the length postcondition of rest proves that two elements
suffice. The ordinary inferred interface of twice is
`(X → X) → X → X`. Trying `twice rest` fails. Choosing X as nonempty
lists satisfies the first input check, but rest can return an empty
list. Choosing lists of length at least two simply moves the problem.
In fact any nonempty collection of finite lists closed under rest must
eventually include the empty list, where rest is undefined.

The distinction is observable even though the implementations would
perform the same two calls. The interface permits an arbitrary number
of applications. Recovering the precise condition of dropTwo would
require a stronger interface that describes the two successive calls.
Opening the private body at each use would undermine modular checking.

## 6. Selection and result laws

The [selection study](surface-selection.md) tests a producer that promises
`every p result`. Its checked law lets `map first` consume the result
of selecting nonempty lists, with no requirement on the original rows.
The plain signature of selectBy still lacks this guarantee.

Run the checks from the repository root.

```sh
runghc -isrc -iexperiments/surface -Wall -Werror -Wno-x-partial experiments/surface/Contracts.hs
```

The checker uses the original parser, the shared unifier and trusted
signatures for imported operations. It exercises the proposed rules in
isolation. No compiler behavior or core encoding changes in this study.

The [dependent callback study](surface-dependent-callbacks.md) takes
the next step. A future argument may have to meet a condition involving
another parameter. The experiment recovers that condition even when
the callback captures a private fuel value.
