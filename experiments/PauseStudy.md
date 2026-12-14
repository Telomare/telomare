# Collection pauses and prediction

Keep Deferred as the candidate for further experiments. The next useful
backend analysis is a bound on cell allocation attempts and reachable cells
at allocation sites. A larger arena can reduce collection frequency, but
it also increases the worst-case sweep. A step instruction limit alone
says little about either cost.

## One pause and many pauses

In a 65,536-cell arena, the [timing run](PauseStudy.csv) measured these
synchronous Deferred collections in microseconds. The first four rows
reclaimed a compact pinned list at a host boundary. The last row kept
one free cell after each collection during dispatch.

| Phase | Pinned cells | Median | p99 | Largest observed |
| --- | ---: | ---: | ---: | ---: |
| Boundary | 64 | 0.53 | 0.58 | 0.59 |
| Boundary | 1,024 | 7.74 | 12.59 | 16.80 |
| Boundary | 8,192 | 60.57 | 71.61 | 221.95 |
| Boundary | 65,535 | 491.93 | 511.95 | 526.99 |
| Dispatch | 65,535 | 474.33 | 491.52 | 495.09 |

At 65,535 retained cells the boundary medians for Full and Indexed
were 477 and 624 microseconds. All three policies have to trace the list.
The [earlier sparse test](ReclaimStudy.md) still matters for cases where
a small state survives at a high address.

A separate dispatch loop allocates one temporary pair per iteration,
multiplies its fields to get zero and discards the pair. One input cell
is initially occupied in addition to the pinned list. With 1,024 attempts
in 256 cells the collection counts were exact under the rule below.

| Pinned | Free after collection | Collections | Total work units |
| ---: | ---: | ---: | ---: |
| 0 | 256 | 4 | 1,060 |
| 128 | 128 | 8 | 5,192 |
| 240 | 16 | 64 | 63,040 |
| 254 | 2 | 512 | 525,824 |
| 255 | 1 | 1,024 | 1,054,720 |

The last two runs have almost identical work per collection. One extra
retained cell doubles the number of collections.

## Conditional bound for flat dispatch

[CollectionBound.hs](CollectionBound.hs) implements the following rule in
Haskell and portable core arithmetic. It applies to OnFull, with no
explicit releases or host collections inside dispatch. Use arena capacity
C, initial occupancy upper bound U (including garbage), attempted cell
allocation bound A, survivor bound L at every possible collection,
frame slot count F and maximum active fuel depth D. Include pinned state,
its size, saved fuel, frame roots and temporary operands in reachability.
Count physical pair and limb cells once even when shared.

~~~
free = C - min(C,U)
live = min(C,L)
gap  = max(1,C-live)
G    = ceil(max(0,A-free) / gap)
P    = 5 + F + D + ceil(F/8) + 3*live + C
dispatch collection work <= G * P
~~~

At least the first free attempts fit. Each successful collection supplies
at least gap slots including the triggering allocation. If all cells
survive, the triggering attempt fails and dispatch stops. Include that
attempt in A even though the successful allocation counters omit it.
G bounds collections, with no guarantee of successful completion.

Work units count a collection entry, root tests, bitmap bytes, popped
cells, two potential child checks per popped cell and swept slots.
The constant five covers entry, two pinned roots and up to two temporary
roots. A pair protects both operands. A limb protects its link and may
also protect the remainder or next loop state. The bitmap selects at
most F slots. Each reachable cell enters the worklist once, and at most
C slots are swept.

Host collections also clear marks before tracing. With up to three extra
roots each costs at most 6 + 5C. In [advance](../arena/Backend/Arena/Session.hs), Deferred and
Indexed allow one pass after input counting, one retry each for splitting
and counting, and one commit or rollback pass. Adding two standalone mark
clears gives a conservative 4(6 + 5C) + 2C. Full and Prefix use at most
5(6 + 5C). These terms cover collection and mark clearing only. Parsing,
size traversal, staging, output and ordinary dispatch need separate charges.

## Generated predictors

The [profile run](PredictorGC.csv) used 512 cells and four words per
scratch bank. For each generated Standard predictor a separate
EveryAllocation dispatch supplied A and L by collecting before every
allocation. A fresh OnFull run used the same serialized input. Both
outputs matched core evaluation and both runs allocated the same
number of cells. The last column keeps the measured A and replaces L
with C.

| Predictor | Model | Observed passes | Bound using profile | Bound with L = C |
| --- | --- | ---: | ---: | ---: |
| reverse 64 | reference | 115 | 161 | 35,011 |
| reverse 64 | digits | 111 | 155 | 33,700 |
| sum 32 | reference | 626 | 1,022 | 168,490 |
| sum 32 | digits | 226 | 380 | 62,284 |
| gcd 8 | reference | 195 | 305 | 50,569 |
| gcd 8 | digits | 16 | 19 | 5,595 |
| fib 7 | reference | 1,053 | 1,656 | 341,033 |
| fib 7 | digits | 325 | 477 | 97,156 |

These are hindsight checks. A usable pre-step predictor must derive A
and L from the selected plan and permitted boundary information. Existing
reference and digits reports have no established conversion to arena cells.
Start with allocation counts per instruction, then combine live frame
maps with representation sizes, including partially built limb chains.
Even a conservative proof of spare capacity after tracing can improve G
substantially.

A coarse fallback for the current flat dispatcher with instruction limit
I and bank width W >= 1 is U = L = C and A = I * max(C,2W+1).
Prefix construction rejects lengths above C before allocation. Products
fit two banks, division saves at most two banks plus a pair, and a fuel
decrement saves at most one bank. This fallback permits one collection
per attempt. It is useful for auditing the rule but too loose for typical
admission decisions.

The structural units still need implementation-specific costs before
they can support a time contract. A storage contract must separately
include the arena reservation, delayed reclamation, tracing stack, maps,
scratch and host workspace. Neither contract establishes a physical
pause deadline. No production model or evaluator default changed.

## Reproduction

Run from the project root.

~~~sh
sh experiments/run-pause-study.sh > pauses.csv
sh experiments/run-pause-study.sh profile > profiles.csv
sh experiments/run-reclaim-study.sh > reclaim.csv
~~~

[The driver](PauseStudy.hs) checks 1,200 arithmetic cases including
oversized inputs and an attempt count of 2^96. The timing suite includes
a fully pinned failed allocation and thresholds around the first two
collections. Boundary rows aggregate 201 calls after four warmups.
Dispatch rows include every collection in one call. Zero samples use
zero timing fields. Percentiles use nearest rank.

The optional [arena probe](../arena/Backend/Arena/Machine.hs) reads a monotonic clock around each
collection, including boundary mark clearing. Event recording and the
diagnostic bitmap recount follow the second clock read. The timed interval
can include scheduling delays and GHC garbage collection. Small samples
and clock overhead limit precision. The maximum is only the largest
observed interval on this machine.
