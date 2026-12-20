# A primitive recursor before verification

**Keep the existing specialized blocks in the seed.** A spine recursor
expresses the induction rule very well. For the two analyses tested here,
a smaller change to the input of the length checker recovered every
derived equation and one more. The current prover also uses information that the simple
induction rule loses.

Run `sh experiments/recursors/run.sh` from the repository root. It builds
a temporary compiler, tests small kernel programs, then checks the five
self-hosting entries. The script exposes the original prover and interpreter
internals to the experiment in temporary copies. The seed alone decides
which programs pass. No experimental result authorizes executable code.

## What the representation guarantees

[Recursor.hs](Recursor.hs) takes a singleton recursive component before
erasure. It looks for an argument whose zero case has no self-call and
whose cell case calls only on the immediate right child. Write `z` for
the environment forwarded unchanged at every call, and `s` for the
parameters that can change. With `z` fixed, the fold computes

```
F(0)      = \s -> base(s)
F((h,t))  = \s -> step(h, t, F(t), s)
```

The step can see the original input and its fields. Its only recursive
operation is `Previous newState`. There is no operand for a function
name or a new cursor. The empty body has type `Body Void`, so the
translator cannot construct a previous answer in it. Unchanged arguments
are captures. Without changing arguments, `F(t)` is just a value.
With them, it is a function of the new state. This is a semantic
description. A first-order implementation can store a cursor and state
in a machine, as the seed does now.

The translator checks the actual SSA terms. On a cell, both `snd x` and
`monus x 1` denote its tail, including on nonnumeral trees. The seed can
replace a tested empty child by literal zero, as in
[Scanner.comment](../../self-host/Scanner.surface). Recognizing zero
only on that branch recovered five specializations. A strict suffix
alone is insufficient. Calling on the tail of the tail requires a
different scheme. A projection recorded by the seed can describe a
prefix of the actual path.

The prototype relies on fresh SSA names and a checked dependency graph.
It examines both arms of unknown tests, including tests in proofs.
A call on the original input hidden in an assertion still rules out the
translation. It preserves preconditions, assumptions, failures and
explicit decrease checks. An invalid declared measure must still fail
even when a structural proof exists.

[Execute.hs](Execute.hs) interprets the two cases by a lazy fold of the
actual spine. It delegates ordinary statements to the seed interpreter.
[Study.hs](Study.hs) compared results and failure status on 3,131 inputs
across eleven accepted translations, including invalid programs. Each
parameter ranged over the 31 lists of zeros and ones of length at most
four. There were no differences. Five more examples had to stay outside
the fragment, including a zero-case cycle and mutual recursion.

## Does it simplify the body proof?

[Compare.hs](Compare.hs) compares the existing direct body check, a
version that replaces every self-call by a fresh unknown, and the two
cases of the recursor. The last shares a single arbitrary previous answer
when there is no changing state. Otherwise it conservatively forgets
equalities between uses. Explicit assumptions about a result remain
after the corresponding call. The comparison uses the original loop
membership for decrease checks. It measures independent safety goals
only. The caller proof, linear fuel, termination and code generation
remain separate.

| Self-hosting inputs | Singleton recursive bodies | Recognized | No changing state | With a measure | With direct goals | Passed by all three |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| Five entries | 457 | 418 | 219 | 6 | 20 | 20 |
| 442 successful interface checks | 1,561 | 1,407 | 703 | 29 | 76 | 76 |

Counts include repeated specializations and imports. The last four
columns concern recognized bodies. The measurement runs after ordinary
proof and termination checks, so it excludes nine unsuccessful attempts
at bounding recursion in the earlier [456-program study](../ProveCore.md#how-much-search-does-the-self-hosted-compiler-need).
The 39 entry misses comprise 23 tree descents, 14 other spine descents
and two specializations of [digits](../../self-host/Lower.surface),
which divides its argument by 16.

The small controls are more informative than the identical pass counts.

* The original [Boolean postcondition](../../docs/self-hosting.md#slow-check-of-a-recursive-boolean-postcondition)
  succeeds under all three checks. The assumption at the recursive
  call already states the needed fact. All three reject a false base.
* Two calls on the same tail agree. Independent unknowns lose this
  fact. Sharing one previous answer proves it. But `f n xs` and
  `f (n+1) xs` can differ when `f n [] = n`. Sharing an answer
  unconditionally would be unsound.
* If `f [] = 7`, testing that the tail is empty can establish
  `f tail == 7`. An arbitrary previous answer loses the defining
  equation at zero. Only the original direct proof passed this case.

A more complete recursor prover would need result sharing by state
and a computation rule when the predecessor becomes known. Those are
two of the duties already performed by folded calls in the seed.

## A task where the recursor helps

[Lengths.hs](Lengths.hs) derives exact affine spine lengths without
running a recursive example or searching through possible coefficients.
Suppose the base returns length `B(s)` and each cell contributes a
constant `d`. Represent the unknown `d * length(t)` by a fresh natural
`q`. At a use of the previous answer with state `s'`, substitute
`B(s') + q`. If the step simplifies to `B(s) + q + d` for a nonnegative
constant `d`, induction proves the equation. A step equal to the base
also works with zero contribution. Unknown operations yield no answer
unless their results are irrelevant to spine length.

For example, `f n [] = n` and `f n (_:xs) = f (n+2) xs` give
`B(n) = n`. The step returns `n + 2 + q`. Hence the length of the
result is `length(n) + 2 * length(xs)`. No search over possible
accumulator invariants is needed for this case.

The control uses the seed's existing exact-equation candidates and
one-step checker on isolated bodies. It disables summaries of helpers
for comparability. These counts measure equalities in the experiment,
not programs that the compiler would otherwise reject.

| Recognized bodies | Seed checker | Slice for spine length | Also retain arbitrary inputs | Recursor algebra |
| --- | ---: | ---: | ---: | ---: |
| Entries | 98 | 109 | 109 | 109 |
| Interfaces | 368 | 393 | 396 | 395 |

For the entries all eleven additional results concerned `map`. Its
callback may be large, but only the tail contributes to the output
length. The existing backwards slice can discard computations of the
head in the length proof. It must keep all safety checks in the
independent verification of the original program.

Two interface checks concern `scanl`. An arbitrary callback result
becomes the next accumulator. Runtime erasure removes the arbitrary
input binder. The one-step checker correctly refuses to use the open
body. Keeping `SUniversal` in scope during proof projection lets the
checker establish `length(result) = 1 + length(input)` for every
accumulator. Every derived equation passed the scoped check.

The one difference in the final two columns is
[`insertBy`](../../lib/Prelude.surface). One branch returns
`x : y : ys` immediately. The other returns `y : insertBy cmp x ys`.
The algebra sees lengths `2 + length(ys)` and `2 + q`. It treats
`q` as independent until the two branches agree, so it cannot derive
the coefficient. The existing checker tries the equation
`length(result) = 1 + length(input)` first, which makes the two
branches agree. Trying a coefficient and then checking it would bring
the recursor closer to the algorithm already present in the seed.

## Recommendation

For the seed, investigate a **proof-only projection for result length**
before adopting another general IR. Keep arbitrary inputs bound, remove
irrelevant computations and retain the ordinary body as a fallback.
Test that against the existing one-sided and mutual bounds, which this
experiment did not change. Never use this projection as executable code.

For the bootstrap compiler the recursor offers a small, explicit rule
for non-tail uses of a fixed previous answer. Start there if those uses
block self-hosting. Changing state requires a whole family of answers,
and two recursive uses can still require exponential work. The fold
interpreter establishes neither a cheap implementation nor a fuel bound.
Keep the seed's general descent, caller safety and fuel checks until
their replacements cover those duties.
