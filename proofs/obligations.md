# Why an accepted program meets its obligations

This is a paper argument about the verifier in the compiler:
[Verify](../self-host/Verify.tel), [Goals](../self-host/Goals.tel),
[Symbolic](../self-host/Symbolic.tel) and the modules they use. It covers
the first-order program that [Specialize](../self-host/Specialize.tel)
produces. It assumes that inference and specialization preserve the
meaning of the source. Nothing here is machine checked, and the
[last section](#evidence-and-gaps) lists what supports it and what doesn't.

**Claim.** Let a program be accepted. Then on every input

1. no obligation evaluates to zero, and no `Impossible` is reached;
2. every call returns.

The [termination argument](termination.md) derives the second part from the
first. The claim concerns unbounded arithmetic and storage. A native run can
still stop at a resource limit.

## What has to be proved

[IR](../self-host/IR.tel) keeps proof code next to the code it is about.

| Statement | Meaning |
| --- | --- |
| `Require p claim xs a` | Running `xs` must give a nonzero `a` |
| `Assume xs a` | Running `xs` gives a nonzero `a`, for a reason stated elsewhere |
| `SetRank own xs a` | `a` is the stated measure of this call, or of the next call |
| `Impossible p` | Control never gets here |

Values are finite trees. Write L for the length of the right spine and call
a tree zero if L = 0. Every operation is a total function of its operands,
except that [division](#division) needs a positive divisor.

### Where assumptions come from

An `Assume` is safe because of a `Require` that runs earlier, or because the
types leave no other case. The specializer emits it in these places only.

| Assumption | Justification |
| --- | --- |
| The precondition, inside a recursive instance | Every call to the instance first requires it |
| The postcondition, after a call to a recursive instance | Every return of the instance requires it |
| The pattern of a header, inside an instance | Every call requires the match |
| A `Positive` or `NonEmpty` parameter is nonzero | Inference puts a requirement on the argument, or the argument already has the type |
| An argument matched against a type with several constructors is nonzero | Such a value is a pair of a tag and its fields |
| A universally quantified `Positive` or `NonEmpty` input is nonzero | The theorem quantifies over such values |

A function that is expanded in place requires both its precondition and its
postcondition, and nothing is assumed about it.

A match whose rows do not cover every case starts with one `Covered`
obligation per missing case. It says that the case cannot occur. Each claim
stands before the first row, so the facts around the match are available and
the code behind the last row is unreachable once the claims hold.

## The argument in one step

**Look at the first failure.** Suppose some run of an accepted program
fails an obligation. Evaluation is sequential and deterministic, so there is
a first failure, at some goal g. Only finitely many events come before it.
All obligations before it held, including those in calls that have returned.
So every `Assume` before it held as well.

Now it suffices that the proof of g is valid for a run in which *everything
before g went well*. This has three consequences.

* The proof of g may assume every other obligation it passes on the way. If
  one of them were false, that one would have been the first failure.
* It may use what is known about the result of a call, if that is a
  property of *completed* calls whose obligations held. Such a property is
  proved by [induction on evaluations](#facts-about-results).
* No obligation needs the termination argument. If a call never returns,
  there is no later goal to worry about.

There is no circularity between a function and its callers. A caller uses
a callee's postcondition only after the callee has returned, and a callee
uses its precondition only after the caller has established it. Both times
the obligation is earlier in the run.

The rest of this page shows that the walk through a block covers every
such run.

## Worlds

A state of the walk (`Facts`) gives each register a root, a linear
expression for its length and what is known of its structure. It also has a
list of rows, which are linear expressions that must be at least zero.

A concrete environment **satisfies** the facts if there are natural numbers
for the linear variables such that

* all rows hold;
* each register has the length that its expression gives;
* registers with the same root hold the same tree;
* each recorded meaning is true. For example, a register with the meaning
  `Pair a b` holds the pair of `a` and `b`, one with `Comparison r` is
  nonzero exactly if r ≥ 0, and one with origin `Child i n` lies strictly
  inside parameter i, unless i, whose length is n, is zero.

The invariant is coverage: *the state of any run without an earlier failure
satisfies the facts of at least one path*. Facts may describe states that
never occur. Forgetting facts is therefore always allowed, and so is
splitting a path into cases that cover it. Dropping a path is allowed only
if its rows contradict each other.

### Operations

Each assignment extends the environment by one register. It keeps the
invariant if the new entry is true of the result.

* **Copies and pairs.** The length of a pair is one more than that of its
  second part. Projecting a known pair returns the same roots. Projecting
  the same root twice returns the same register.
* **Projection of an unknown tree.** The second part has length
  max(0, L−1). Its origin is the child of a parameter if the operand is one,
  or lies below one.
* **Subtraction.** The result d of a−b is a new variable with the rows
  d ≥ a−b and a ≥ d, unless the facts decide which side of zero it is on.
  `measure` checks that again whenever the length is read, because a guard
  can come after the subtraction.
* **Multiplication.** A product with a constant is linear. Another product
  is a new variable, at least as large as each factor when both are known to
  be positive.
* **Comparisons.** The result is a flag of length at most one that remembers
  the rows it stands for. `Same` compares trees. It becomes a comparison of
  lengths only if both operands are known numerals, and it is true if both
  have the same root, equal parts, or equal [polynomials](#polynomials) of
  lengths of numerals.

<a id="division"></a>
**Division.** The specializer requires a positive divisor before it emits
`DivMod`. For quotient q and remainder r of a by b the walk adds q ≤ a and
r < b, and with a constant b also 0 ≤ a − bq < b. Note that r < b is false
for a zero divisor, so this rule depends on the obligation.

### Tests

Entering an arm adds what the test says. For a positive test these are the
rows of the comparison, for a negative one their complement over the
integers. An equality that fails has two cases, less and greater. A product
is nonzero if both factors are, and zero if either is, and a sum is zero if
both terms are. These rules expand nested tests in at most 32 steps. When
the steps run out, the tests that are left add nothing.

A path is dropped when [linear arithmetic](linear-arithmetic.md) refutes its
rows. The solver only has to be right about refutations.

### Runs of list tests

Matching `[x,y]` tests the list, then its tail, then the tail of that.
Treating these as unrelated tests would multiply the ways to fail.
`SpineTest n k` stands for the whole run: with an open end it is true if the
length n is at least k, and with a closed end if n equals k. A run grows
only by a test of a value whose length is one less, cut off at zero, than
the last one tested. While the tests succeed the last length is positive,
so the subtraction is exact. The equations between the lengths are used only
where the whole run succeeded.

### Polynomials

Two numerals are equal if their lengths are the same polynomial of the
lengths of other registers. The check expands sums and products of at most
64 monomials and compares them as multisets. It says nothing about trees
that are not numerals, because their heads can differ.

## Choices

The walk follows the recursion of the code. It visits both arms of a choice
with all paths at once and then the code behind it **once**, with the result
of the choice joined into one register.

* If both arms can return, the facts of both arms are dropped. The new
  register keeps the length on which all ways out agree, or a lower bound
  that holds for each and an upper bound if all of them are constants.
* If one arm cannot return, every run that continues comes through the other
  one, so its facts stay.
* An arm that contains no goal of interest is not walked. The result is
  joined from what its expressions say without it.

In each case the state after the choice satisfies the facts, for a suitable
number for the new variable. A register that exists only in one arm can
appear in the joined length only if both arms agree on it, and that is
impossible unless the register is irrelevant to the value.

A failed equality on the way is treated the same way. Instead of two paths,
less and greater, the walk keeps one with what both share: the test is zero.

### Splitting on demand

These joins are often too weak. If g cannot be proved, `prove` walks again
for g alone and **splits** a choice c: one walk considers only runs that take
the first arm of c, the other only runs that take the second. A choice runs
at most once per evaluation of its block, so each run is covered by one of
the walks. A run that never reaches c is covered by both. Splitting a failed
equality brings back its two cases within one walk.

The goal holds if every walk proves it, or drops all paths that lead to it.
Which choice to split only affects how long the search takes. The compiler
takes the nearest one that the goal is computed from, or one behind a
condition on the path. If there is none, the obligation is reported.

Two statements that test the same atom are one goal. It is proved only if
all of them are.

## Facts about results

A walk treats a call as an unknown tree, unless a summary says more. A
summary is a property of the arguments and the result of every call that
*returns without a failed obligation*.

A candidate is proved by induction on the height of the evaluation. Walk
the body on arbitrary arguments, use the candidate for calls to the same
instance, and show it for the result on every path. Calls inside have
smaller evaluations. If no path returns, the property holds trivially,
because there are no completed calls. A candidate that fails is not used.

| Summary | Says | Found by |
| --- | --- | --- |
| `Exact c ps` | L(result) = c + the lengths of the arguments at positions ps | Trying c = 0 or 1 with sums of up to two arguments |
| `AtMost k c` | L(result) ≤ c + L(argument k) | Trying c = 2 for a function of one argument that lacks a rank |
| `ReturnsInput` | f x = x | One layer: f 0 = 0, and f (h:t) = h:t if f t = t |
| `Reflexive` | f x x = 1 | One layer in the same way |
| Depth relation | Which depths of the result go with which depths of the argument | [SpineFold](../self-host/SpineFold.tel) |

`Exact` with no arguments describes a constant length. The one-layer proofs
leave h and t arbitrary.

**Depth** counts left turns, up to 3. A tree is a numeral exactly if its
depth is at most 1, and a list of numerals if it is at most 2. For a
function of one argument, start with the pair of depths for the empty list
and add what one more element, of any depth, can do to a known pair. There
are 16 pairs, so this ends. By induction on the spine every completed call
has a pair in the closed set. If the body does anything that depths cannot
follow, there is no summary.

### Looking inside a call

On known arguments `summarize` can evaluate a callee. It follows a choice
only if the facts decide the test, and gives up after 96 steps. Everything it
returns is a value of the caller. It skips proof statements, which are proved
in the callee.

For a theorem that fails otherwise, `layers` opens one level of the callees
with the same rule. The calls inside stay opaque. Two opaque calls are equal
if they have the same instance and the same argument roots, because
functions are deterministic. The theorem itself is never among the facts.

## Entry invariants

Specialization can turn a captured value into a parameter. The precondition
of a callback then depends on a comparison that only the caller knows. If a
precondition fails, `Verify` tries strict comparisons between parameters and
constants that occur in preconditions of the body.

These rows are assumed on entry to the instance and become goals at **every**
call to it, from outside, from its own body and from proof code. So this is
one more precondition, and the first-failure argument applies. The final pass
proves again every function that has or calls such an instance. If it fails,
the original error is reported.

## Coverage of lists

Local facts can be too weak for a match in a helper that all callers use
with enough elements. If such a claim fails,
[SpineCases](../self-host/SpineCases.tel) runs the whole program on abstract
lengths 0, 1, 2 and "3 or more".

It keeps one row per function and vector of argument lengths, and every
caller of that row receives every result found for it. The search ends when
nothing new can be reached. By induction on the run, each concrete state has
an abstract state in the search. The program is accepted for matches,
nonempty lists and missing cases only if no reachable state violates such a
claim. All other claims still need their own proofs. The search fails after
24,000 steps.

This result only speaks about calls reachable from the entry of the program
being checked. That is enough, since a separate program is checked for each
[declaration with its own promise](#declarations).

## Runs without inputs

A closed theorem such as `sum [1,2,3] == 6` can simply be run.
[Compute](../self-host/Compute.tel) evaluates the block and checks every
obligation, assumption and proof-only expression it meets. If the run ends,
it was the only run there is. If it takes more than 32,768 steps, the
ordinary proof decides.

## Declarations

A function without a signature or contract is checked where it is used.
[ProofRoots](../self-host/ProofRoots.tel) lists the declarations that
promise something by themselves: laws, methods, signatures, contracts and
constants. [Promises](../self-host/Promises.tel) checks each one as a program
of its own, whose inputs are arbitrary.

* A data input is a new unknown tree. It is a numeral if its type is `Nat`,
  at most 1 if it is `Bool`, and a pair of independent inputs if it is a product.
* A function input is an opaque operation. The same arguments give the same
  result. Nothing else is known about it.
* A dictionary input has one opaque operation per method, with the
  [laws](#laws) of its interface.

If a law fails, each constructor of its first data argument is tried
separately, with arbitrary fields, and then one level deeper. Every case has
to succeed. The compiler stops at 64 cases.

A module can use laws and definitions of the modules it imports, never of its
siblings or clients. Imports have no cycles, so the evidence is well founded.

### Laws

A client can only receive a dictionary whose implementation has been checked,
so the laws hold for the operations it stands for. The provider's own laws are
proved with the actual methods, and those proofs assume nothing about them.
The abstract values build some laws in:

* The operations of a monoid are words over its inputs. Associativity means
  that only the order of the letters matters, commutativity that not even
  that does. If associativity is not a law of the interface, only the unit is
  removed.
* Maps over a functor compose, and mapping a function that returns its input
  is the identity. The probe that stands for an element is fresh.
* The two conversions between a type and its layer cancel.
* A total order is represented by ranks, one order at a time. Any finitely many
  values of an ordered type can be numbered in order, and the operations of the
  interface see nothing else.
* A function whose types mention a representation that the client cannot see is
  opaque, so no proof depends on private code.

**Structural maps.** A recursive function can be replaced by an abstract map in
the proof of an equation if [Mapping](../self-host/Mapping.tel) recognizes it.
Each clause has to rebuild its own constructor, apply the callback to the
elements, and recurse with the same arguments on exactly the fields of the
recursive type. Other fields are copied, or mapped with a dictionary that has
the laws. By induction on the tree such a function preserves the identity and
composition. Its termination and contracts are checked on the original code.

If the abstract values fail to prove a law, [Rewrite](../self-host/Rewrite.tel)
searches for a chain of equations. It instantiates only variables that a law
quantifies over, matches only terms of the right type, and uses a guarded
law only where its guards are among the known facts. Each step replaces equals
by equals, so a chain that connects both sides proves the equation. The
[guide to equations](../surface-equations.md) has examples.

These interpretations exist only in proof programs. `Abstract` has no
encoding in the output of the compiler, so none can reach a running program.

## The checked program is the one that runs

`verified` returns a `Certified` value with the program and its ranks. Only
Verify can construct one, and the emitters accept nothing else. A failed
proof can lead to a different specialization, which is then proved from the
beginning. Nothing carries over except the list of functions to expand.

Erasure removes `Require`, `Assume` and `SetRank` together with their code.
This is safe because proof code has no effect on the values around it. All
calls in it have been part of the check, so an erased assumption cannot have
justified itself.

## Evidence and gaps

The argument has been checked against the code by reading. These tests look
for counterexamples.

* `test/corpus` has about 1,100 generated programs with the expected verdict.
  Accepted ones run in an [independent interpreter](../test/oracle/Oracle.hs)
  that checks every obligation and assumption on small inputs.
* `test/cases/bad_*.tel` and the rejected programs in
  [Typed](../test/compiler/Typed.hs) include false claims that earlier
  versions accepted.
* `build-test --native` compares compiled programs with the interpreter.

```sh
self-host/check.sh corpus cases typed native
```

The verifier is **incomplete**. The corpus marks 66 programs with `gap`. Each
is correct on all inputs tested, and the verifier rejects it. The usual
reasons are

* a fact about a result that is not one of the summaries above. Examples are
  that `any p xs` is false for an empty list, that `drop n xs` is no longer
  than `xs`, or that a result is twice as long as an argument;
* an invariant of a loop that no precondition states, such as x < y when both
  grow by one;
* arithmetic that the linear solver does not refute;
* the sizes that `step` receives, which the proof treats as unrelated to the
  trees they describe.

A contract usually closes the gap. An unproved obligation is always reported
and never guessed.
