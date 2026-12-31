# Why every call returns

This argument is about the first-order program that the verifier accepts. It
follows [Verify](../self-host/Verify.tel) and [Ranks](../self-host/Ranks.tel)
and is a paper argument like that for [obligations](obligations.md), whose
notation it uses. The [native lowering argument](native-recursion.md) carries
the result over to frames and continuations.

It does not cover the compiler itself. The compiler's own analyses are
written in Telomare and checked by the same rules, so a compiler that accepts
its own sources terminates if the argument below is right.

## The rule

Build a graph with an edge for every call in the program. Include calls in
proof code, calls whose result is unused and calls in measures. Take its
strongly connected components.

* A component must not contain an edge from a measure. A rank that depended
  on the recursion it bounds would prove nothing.
* For each member of a component, pick **one** rank.
* On every edge inside the component, the rank of the callee must be strictly
  less than the rank of the caller, in every run.

| Rank | Value |
| --- | --- |
| `ChildOf i` | The number of pairs in parameter i |
| `SpineOf i` | The length of the right spine of parameter i |
| `Stated` | The value of the `decreasing` clause |

All members use the same kind of rank for a given edge. The two sizes cannot
be mixed, since the left child of a tree can have a longer spine than the
tree. A function with a `decreasing` clause uses that clause.

**Then every call returns.** Suppose a run does not end. Each body has
finitely many operations and no loops, so some chain of nested calls is
infinite. The graph is finite, so from some point on the chain stays in one
component. Ranks are natural numbers and fall at every step, which is
impossible.

The proof of each decrease may assume that no obligation has failed so far.
By the [first-failure argument](obligations.md#the-argument-in-one-step) none
ever does, whether or not the run ends. This is also why a decrease can use
what is known about the result of an earlier recursive call: that call has
returned by the time the next one is made.

## Proving a decrease

Three methods look for ranks, from the cheapest to the most expensive. Each
offers a list of pairs of ranks per edge. A backtracking search then picks
one rank per member such that every edge offers the pair it needs. It can
fail to find an assignment only if there is none among the offers.

**Structure.** [Descent](../self-host/Descent.tel) reads the body once. It
follows projections and subtractions of constants from each parameter, and
which tests show that a parameter is nonzero. An argument reached by at
least one projection from parameter i is strictly inside it once i is known
to be nonzero. It is enough that some value below i is nonzero, because both
projections of zero are zero. This pass accepts a function only if it has no
obligations to prove.

**Facts.** The walk that checks obligations also records the facts at every
recursive call. An argument decreases if its origin is a child of the
parameter and the parameter is nonzero, or if its length is provably less.
The second case covers `n - 1`, `n / 2` and `filter p xs`, whose contract bounds
its length.

**Splitting.** If no assignment exists, each pair of ranks is tried for each
call with the same [search over choices](obligations.md#splitting-on-demand)
that proves other goals.

A parser returns the rest of its input together with a result. If the ranks
fail for a function of one argument, the verifier guesses that its result is
at most two cells longer than the argument. This pays for the tag and the
payload. It proves the guess by induction on completed calls and then checks
every recursive edge again with it.

## Nested recursion

Some functions reset one argument when another decreases. Ackermann's
function is an example, and so is a loop that restarts an inner loop.
[Nested](../self-host/Nested.tel) accepts these without a stated measure if

1. each member has an **outer** rank that never increases on any edge;
2. there is a set of parameters whose spines never exceed the largest spine
   in the caller's set, on any edge, even where the outer rank decreases;
3. after removing the edges where the outer rank strictly decreases, every
   component that still has a cycle has an **inner** spine per member,
   chosen from that set, that strictly decreases on every edge inside it.

To find the set, start with all parameters and remove those that some call
can make longer than every parameter in the set. Repeat until nothing
changes.

**Bound.** Let N be the outer rank at entry and M the longest spine in the
set. The outer rank decreases at most N times, which cuts a chain of calls
into at most N+1 segments. By (2) no spine in the set is ever longer than M.
Within a segment the chain visits each of the remaining components at most
once. One without a cycle takes one call, and by (3) one with a cycle at most
M+1. With P components, C of them cyclic, a chain has at most
(N+1)·(P + C·M) calls.

Ackermann's function itself does not satisfy (2), because its inner argument
grows. It needs an explicit bound.

## What is rejected

There is no unchecked recursion. Diagnostic 90 names a member of a group
without ranks and 89 a measure that depends on itself. Correct programs can
be rejected. Common cases are an argument that decreases only over two calls,
a decrease that depends on an invariant of the data, and recursion on a
list returned by a function without a bound on its length, such as `drop`
or `dropWhile`.
Pass a separate argument that shrinks, or state a measure with a
`decreasing` clause and prove what it needs in a contract.
