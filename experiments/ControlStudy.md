# Bounding control storage

**The maximum nesting of repeats in the lowered graph bounds the number of
saved fuel values.** A flat dispatcher needs one 64-bit slot per level
plus a program counter and fixed temporaries. This bound is independent
of input, trip count and the number of choices. It applies to the graph
after intrinsic selection, choice recognition and dead code removal.

I recommend using this dispatcher for the next backend experiment. Keep
the recursive arena evaluator as a differential check. The static count
can be computed when preparing the program and charged once per run.

## Why the bound holds

[The compiler](../arena/Backend/Arena/Machine.hs) lowers each block to a sequence of instructions.
The program counter determines both the continuation and the active loop
depth. No return address has to be pushed. The depth calculation follows
the structure of the graph.

| Construct | Additional fuel slots |
|---|---:|
| Simple operation or empty block | 0 |
| Sequence | Maximum of its elements |
| Choice | Maximum of its arms |
| Repeat | 1 + depth of its body |

At depth d, slots 0 through d−1 hold the active enclosing fuels. Each
simple operation leaves that prefix intact. A test jumps to one arm, which
copies its result to the join destination before continuing. Both arms
start and finish at d. A zero-fuel loop transfers the initial state directly
to the destination. Otherwise entry saves the fuel at d and writes the
state to the existing graph parameter slot. The body runs at d+1.

On a back edge the dispatcher reads both flag and next state before
overwriting anything. A stop exits at d. Otherwise it decrements the fuel
and either exits at d or overwrites the same fuel and parameter slots before
jumping back to the body. Induction over blocks thus bounds all paths,
including repeated execution and early exits. The state itself is accounted
for in the ordinary graph frame and heap.

During collection the dispatcher scans only the active fuel prefix, from
inner to outer, in addition to the existing root bitmap and temporaries.
While decrementing a large fuel, the old fuel and next state are both roots.
An exited loop's slot may still contain an address that has since been
recycled. That slot must remain outside the active prefix until overwritten.

## Results

The [recorded run](ControlStudy.csv) compared the same prepared arena
program under recursive and flat dispatch. Both used 512 cells and the
default arithmetic workspace. Times below are CPU per predictor call.

| Workload | Step depth | Reference depth | Digits depth | Reference CPU, recursive → flat |
|---|---:|---:|---:|---:|
| Reverse 64 | 1 | 5 | 5 | 2.78 → 2.58 ms |
| Sum 32 | 1 | 7 | 6 | 13.46 → 12.36 ms |
| GCD index 8 | 1 | 10 | 6 | 4.49 → 3.89 ms |
| Fibonacci 7 | 1 | 8 | 7 | 27.13 → 23.72 ms |

Even the 48,245-instruction reference Fibonacci predictor used only 64
bytes of saved fuel. The four ordinary steps each used eight bytes. The
eight recursive predictors used 7–13% less CPU and roughly 5% less
cumulative host allocation in the recorded run. Ordinary step CPU ranged
from essentially unchanged to 9% lower. Treat the timing differences as
experimental. The dispatcher also records the observed high-water depth.

The bound was attained for the timed samples. It can overestimate a path.
A choice between three and seven nested loops needed seven slots statically
and reached only three on the first arm. Sequential groups of five and
three needed five. A single loop ran one million iterations with one slot
under a 64 KiB GHC stack limit. A separate synthetic program reached all
512 levels of its static depth. Preparation was outside the timed region.

## Reproduction and use

Run `sh experiments/run-control-study.sh > control.csv` from the repository
root. [ControlStudy.hs](ControlStudy.hs) uses the five-batch median CPU
harness. Allocation columns report cumulative RTS bytes. The runner uses
the small GHC stack limit only for the separate long-loop test.

To run a saved core program with explicit limits, supply the arena cell
count, file, value, arithmetic words per bank and maximum fuel slots.

```sh
printf 'step = repeat(<<zero, zero>, id>)\n' > /tmp/arena-repeat.core
sh experiments/run-arena-study.sh eval-flat 1 /tmp/arena-repeat.core '(1000000,7)' 0 1
```

The result is 7. Setting the last argument to zero returns
`ControlTooSmall` before loading the boundary into the arena. Preflight
uses the whole-program bound even when a particular path would fit.
A larger limit reserves only the required slots. In Haskell, use
`flatten` once on a prepared arena plan, query `fuelSlots`, then call
`executeFlat mode cells wordsPerBank limit flat input`.

The two dispatchers agreed on results, failures and every arena counter
in the 36,960 small checks and the additional arena boundary tests.
The study also checked both report layouts, nested heap fuels under forced
collection across 75 combinations of heap and scratch limits, and a
22-cell case that requires reclaiming a discarded 20-element fuel list.
Two runs agreed on instruction counts and on static and observed depths.

## Scope

The control bound covers execution of the graph. It excludes preparation,
the immutable instruction array, frame storage, runtime overhead and input
and output adapters. Fuel references can retain large values already
charged to the arena. The 64 KiB test supplies evidence about this Haskell
build, without establishing a general byte bound for its host stack.
The published reference and digits cost models are unchanged.

The next investigation should bound input and output conversion. In
particular a small shared result can expand into a large output tree.
Track traversal storage and emitted bytes separately and define what
happens when either budget runs out.
