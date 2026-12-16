# Checking public equations

Design experiment, 2026-12-15. This follows [the module study](surface-modules.md).
The proposed law file and checker live under [experiments/surface](experiments/surface).
The command-line compiler is unchanged.

**Write laws as equations between expressions a client can use.** For
example, these laws say what it means to lift a field comparison through
two of the public ways to build an edit.

```haskell
law p a c   . equalEdit p (set a) (set c)       = p a c
law p a c d . equalEdit p (set a) (replace c d) = False
```

The dot ends the list of universally quantified names. Both sides of
`=` are expressions. In particular `set a` is an ordinary call to an
exported function. Writing this law gives a client no ability to match
on an edit.

One failed obligation in the [merged implementation](experiments/surface/modules/Merged.surface)
has this explanation, with the directory prefix omitted.

```
Edits.laws:7:1  law fails
  equalEdit (==) (set 0) (replace 0 0) gives True
  expected False
```

The checker produces the example and the [driver](experiments/surface/CheckLaws.hs)
executes it using only the public module. The message still makes sense
to someone who has never seen the implementation.

## 1. What the author supplies

Here is the full [law file](experiments/surface/modules/Edits.laws).
The driver associates this one file with each candidate provider of
`Edits`.

```haskell
law p         . equalEdit p keep          keep          = True
law p c       . equalEdit p keep          (set c)       = False
law p c d     . equalEdit p keep          (replace c d) = False

law p a       . equalEdit p (set a)       keep          = False
law p a c     . equalEdit p (set a)       (set c)       = p a c
law p a c d   . equalEdit p (set a)       (replace c d) = False

law p a b     . equalEdit p (replace a b) keep          = False
law p a b c   . equalEdit p (replace a b) (set c)       = False
law p a b c d . equalEdit p (replace a b) (replace c d) = p a c && p b d
```

These are nine independent promises. There is no clause order, fallback
or implicit converse. In particular, a client cannot infer a negative
answer for a missing case. An abstract module can make just the promises
it needs.

The checker looks up operations through the [public interface](experiments/surface/Sealing.hs).
Here it infers `p : a -> a -> Bool` from `equalEdit`. Each field variable
ranges over the same arbitrary domain. The implementation must work for
every total predicate of that type. Asking that `p` be an equivalence
relation would weaken the promise and hide some errors.

## 2. Checking a provider

[PublicLaw.hs](experiments/surface/PublicLaw.hs) first checks the library
and provider and typechecks every equation with just public names.
It then evaluates the equations symbolically using the checked provider,
its generated structural description and the actual library handlers.
There is no client program or table of expected callback answers in this
check.

A pattern on a known pair or tag selects a clause. A call of the unknown
predicate produces an observation, identified by its **ordered** arguments.
The allowed Boolean results are `False` or a conjunction of observations.
Represent the conjunction by a set. The empty set means `True`, conjunction
takes union, and `False` absorbs either operand.

For example, two implementations of `replace` store fields in opposite
orders. Here is what each side of the last law reduces to.

| Expression | Calls in evaluation order if all succeed | Required observations |
|---|---|---|
| Right side of the law | `p a c`, `p b d` | {`p a c`, `p b d`} |
| Direct representation | `p a c`, `p b d` | {`p a c`, `p b d`} |
| Reversed representation | `p b d`, `p a c` | {`p a c`, `p b d`} |

For `set` the second implementation stores each field twice. The
conjunction `p a c && p a c` has the same one observation as `p a c`.
This reasoning uses purity and totality. It establishes a Boolean
result. Evaluation order, sharing and cost remain separate questions.

Equal forms give equal results for all assignments, including assignments
that give different variables the same value. Conversely, two unequal
forms in this fragment always admit a counterexample.

* For `False` versus a conjunction, make every observation true. With
  a binary predicate, equality on zero suffices.
* For different sets, choose a call in exactly one set. Give the field
  variables distinct naturals and choose a predicate false on that
  ordered tuple alone. All the other calls succeed.

The second construction is possible because the law ranges over arbitrary
field domains and predicates. A fixed finite domain or a requirement
that `p` be symmetric would change the argument. The checker tries a
shorter witness using `(>)` before resorting to a custom predicate.

## 3. Results

| Candidate | Laws established | What changed |
|---|---:|---|
| [Direct](experiments/surface/modules/Direct.surface) | 9/9 | One constructor per operation |
| [Reversed](experiments/surface/modules/Reversed.surface) | 9/9 | Permuted constructors, reversed and duplicated fields |
| [Merged](experiments/surface/modules/Merged.surface) | 7/9 | `set x` and `replace x x` coincide |
| Direct with a modified comparison library | 8/9 | The product handler reverses the first predicate's arguments |

The merged provider fails both directions of the `set` versus `replace`
equation. The [previous test](surface-modules.md) counted six failing
callback tables. Each table exercised all nine equations. Here each
equation is checked for all callbacks.

The modified library is instructive. Changing `f x u` to `f u x` in
[the product handler](experiments/surface/syntax/Equality.surface) preserves
the inferred type. Both ordinary equality and parity comparison would
miss it. The checker reports

```
Edits.laws:11:1  law fails
  equalEdit (>) (replace 0 1) (replace 1 0) gives True
  expected False from 0 > 1 && 1 > 0
```

Swapping two independent tests preserves the result. Swapping the
arguments to a test can change it. Quantifying over `p` lets the checker
make that distinction without a built-in notion of equality derivation.

## 4. What should clients learn?

After verification, a client should be able to instantiate a published
law directly. For example, the second law about `set` above settles
`equalEdit parity (set x) (replace y z)` even when all three arguments
are unknown. Nothing about the implementation of `parity` matters beyond
its admissibility as a callback.

There is a limit worth keeping explicit. The nine laws say what happens
on results of `keep`, `set` and `replace`. They do not assert that every
inhabitant of `Edit a` is such a result. A future provider could export
another operation that returns a fourth kind of edit. Reasoning by cases
over *arbitrary* edits needs an additional public guarantee. Inferring it
from a private declaration would compromise abstraction.

## 5. Reproduction and limits

Run from the repository root.

```sh
runghc -isrc -iexperiments/surface -Wall -Werror -Wno-x-partial -Wno-name-shadowing -Wno-unused-do-bind experiments/surface/CheckLaws.hs
```

The driver also tests a unary predicate from [Every](experiments/surface/syntax/Every.surface),
a witness requiring a custom predicate, invalid public names and ill-typed
laws. It compiles and executes both sides of every reported counterexample
through the existing compiler and core evaluator.

The prototype supports one nonrecursive provider, one structural library
at a time, one total predicate per equation and fields of a single abstract
domain. It uses the first binder for the predicate and infers its arity.
The law parser handles application, parentheses, conjunction and Boolean
constants. The symbolic evaluator accepts the fragment used by these
handlers. An unsupported expression such as disjunction stops verification
without claiming a counterexample. The evaluator assumes well-formed,
total definitions in the supported fragment. It is a separate experimental
implementation of their semantics. The [client experiment](surface-client-laws.md)
uses these verified equations and tests an optional coverage promise.
General proof search remains open.
