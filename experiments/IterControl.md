# Branching and early exit with one iterator

This study predates integration. Its measurements use the Repeat-based
core at `6c65588`. See [§§3 and 6](../spec.txt) for the adopted rules.

The [Form comparison](TelomareForm.md) retained Repeat. This experiment
uses only Same, Drop, Both, Left, Right, Then and **counted** Iter as
source forms. It keeps today's Term as the execution and costing target.
This Iter is f applied once per right-spine node of fuel to the initial
state. It differs from the legacy two-argument iter in spec §3.6.

## Two consequences of one law

If f(y) = y, every remaining application of f to y can be skipped.
A sufficient condition known to the compiler is enough. No runtime
equality on trees is required.

1. Drop always produces zero, a fixed point of Drop. Thus
   `Iter Drop (n,x)` returns x for zero n and zero otherwise. Only the
   outer tag of n matters. In particular, `z(t) = <t,one> ; Iter Drop`
   gives a canonical zero test.
2. Let `b = If p f Same`, with a pair selecting f. Every y with
   `p y = 0` is a fixed point of b. If the initial state is inactive,
   return it. Otherwise run f and test the **new** state before taking
   the tail of the fuel. A zero test result exits with that new state.
   This holds for arbitrary p, but an expensive p could add work on
   exhaustion. The prototype specializes to the cheap projection Left.

The second rule uses a derived conditional. These are the full source
abbreviations, with L and R denoting Left and Right.

    one          = <Drop,Drop>
    If t yes no  = <z(t), <one,Same>> ; Iter <Drop, R ; no> ; Iter yes
    Early h      = <L, <one,R>> ; Iter (If L (R ; h) Same) ; R

If t returns zero, the middle iterator runs once and puts (0,no x)
into the last iterator. Otherwise the last iterator gets (1,x).

In Early, the initial state is (1,s). Each active step replaces the
entire tagged state with h s. An inactive state stays unchanged, so R
extracts the payload both on exhaustion and on early exit. This works
even if h returns an atom, since both projections of zero give zero.
The fused rule can pass h directly to today's Repeat.

## Why a literal counted loop cannot give cheap branching

Suppose every requested iteration must execute. Consider any seven-form
zero test on a numeral N. Trace the run at N = 0, keeping the input
symbolic. Until a loop's trip count depends on N, intermediate values
are constructed from pairs, zero and suffixes of N. Left of any such
suffix is zero, and Right gives another suffix.

A loop must eventually use a suffix of N on its fuel's right spine.
Otherwise the trace would be identical for every N, and an output with
a pair at the root for N = 0 would still have a pair there for N > 0.
The first such loop has a fixed prefix followed by N with some fixed k
tails removed. For N > k it runs at least N-k times. Thus even a
zero test requires unbounded work under literal strict iteration.
The shortcut is a real change to execution cost.

## Measurements

Run `runghc -XGHC2021 -Wall -isrc experiments/IterControl.hs`.
The [prototype](IterControl.hs) tests 1,354 cases on each of 197 trees
through six pairs under four lowering plans. All agreed. Both early
exit plans also handled fuel 2^256 with a stop on the first and seventh
steps, and a zero test on that numeral.

The body `<Drop,<Drop,Same>>` stops on its first application, changing 1 to 2.
Numbers are Reference time units for **the resulting newlang terms**,
including the cost of representing plain Iter f as Repeat (go f).

| Fuel | Plain | Recognize tests and If | Also recognize guarded iteration | Fuse Early |
| ---: | ---: | ---: | ---: | ---: |
| 0 | 9 | 9 | 23 | 2 |
| 1 | 60 | 50 | 46 | 9 |
| 8 | 357 | 207 | 46 | 9 |
| 64 | 2,901 | 1,631 | 46 | 9 |
| 1,024 | 50,197 | 29,727 | 46 | 9 |
| 2^256 | unrun | unrun | 46 | 9 |

The general rule adds a guard even at zero fuel. Prefer the fused rule
where it applies. These are example costs, not bounds for arbitrary h.

## Integration

Recognize the templates before composition reassociation or let
simplification can obscure them. The patterns inspect a bounded number
of constructors per visited node, giving linear work in tree size.
For shared code, memoize by node ID to avoid revisiting shared subtrees.
The experiment measures execution costs only.

For compiler-generated code, retain If and Early as builder operations
with these expansions as their meanings. Lower directly to cond and
Repeat when possible. A reader of the seven-form representation can
recover them with the same rules. A missed match is safe for values but
can make execution infeasible. If early exit is a performance promise,
specify the canonical encodings and require the shortcuts for them.

Generate both execution and prediction from the selected plan (spec §7.6).
The same fixed-point proof does not apply to a state extended with a
running cost counter. Deriving a predictor for a full counted loop and
then optimizing only execution can leave the predictor walking the
entire fuel. No production compiler or predictor was changed here.
