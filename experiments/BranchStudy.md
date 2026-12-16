# Predicting conditional steps in core

**Use Pruned as the next experimental baseline for loop-free steps.**
It handles nested and consecutive choices. When only the untaken
arm would retain eight tails, the predictor took 76 arena instructions
on both dense and nested states. Shared took 1,219 and 7,902 respectively.
Choosing the expensive arm on the nested state took 8,484 instructions
with Pruned. A continuation that projects the selected result again
can still spend most of its time rediscovering its children.

## What a join carries

The [generator](BlockPrediction.hs) walks the same Reuse schedule and
entry root maps as the Haskell predictors. Each block adds its ordinary
instructions plus Test and Move for each immediate choice. Only the
chosen arm contributes its internal instructions, work, arithmetic bank
requirements and window updates. The top level counts Halt once.

A full join returns the value, spine length, ordinary prefix, storage
and logical node count alongside the resource totals. Both arms start
from the same incoming frame. The allocator reserves slots needed by
the continuation across both arms. The join replaces only its destination
in the parent frame. Temporary slot assignments stay inside the arm.
The continuation appears once in generated code. Projecting a joined
result can use its counts, but the child and tail caches are discarded.

The initial survey plan merges demands from both arms using the
[previous head limits](HeadStudy.md). When both arms need a survey
of the same value, they share the larger request. For example, choosing
two tails when the other arm asks for eight still took 7,995 instructions.
Local placement moves a computation only when its uses are exclusive
to one arm.

## Which changes helped?

[Predictor dispatch counts](BranchStudy.csv) for the same original
step and input across six translations. State is a list of sixteen
copies of (1, 7) except in the dense case, which uses 32 ones.

| Case | Shared | Local | Trim | Direct | Scoped | Pruned |
|---|---:|---:|---:|---:|---:|---:|
| Skip eight tails | 7,902 | 7,902 | 7,896 | 7,825 | 76 | 76 |
| Keep eight tails | 50,169 | 50,169 | 8,555 | 8,484 | 8,484 | 8,484 |
| Keep eight dense tails | 22,606 | 22,606 | 1,872 | 1,801 | 1,801 | 1,801 |
| Keep four tails alongside state | 28,998 | 28,998 | 28,998 | 28,957 | 28,955 | 7,994 |
| Project the joined state | 34,884 | 34,884 | 34,884 | 34,813 | 34,813 | 34,813 |

* **Shared** prepares common descriptions before the choice and
  returns all fields from both arms.
* **Local** adds [binding placement](../arena/Backend/Arena/Planner/BranchPlacement.hs). It works
  backwards from the choice, moving dependencies into an arm only if
  the predicate, other arm and continuation do not use them. Alone it
  saved little because evaluating the predicate forced shared metadata.
* **Trim** adds a smaller terminal result. A final choice needs the
  value and resource totals. Computing exact node counts for every
  retained suffix just to discard them was particularly expensive.
* **Direct** uses terminal trimming and specializes boundary projections
  with placement disabled. The outer pair always has a nonzero left
  child. Projecting its tail is free. The values pair can be numeric
  only if the state is zero and the input is numeric. Exact node count
  and spine length suffice for this test. The numeric case still charges
  bank width, work and allocation, including transitions to immediate
  values. Pinned storage is zero on this allocating path.
* **Scoped** combines Direct and local placement. The specialized
  predicate no longer forces the full state survey on a skipped arm.
* **Pruned** also checks projection paths in the continuation. Both
  arms use zero placeholders for unused description fields, keeping
  positions stable. A use of a whole subtree conservatively preserves
  every field below it. Dead binding elimination runs before placement.

## Execution and space

[Warmed arena CPU time](BranchTiming.csv) fell from 100.5 to 6.9 µs
on the skipped eight-tail case and from 607.9 to 113.3 µs on the taken
one. The same generated tape handles both. The tape shrank from 4,318
to 3,145 instructions. [Peak occupied cells](BranchSpace.csv) fell from
97 to 36 on the skipped arm, including 35 input cells. The taken arm
peaked at 95. For the post-join projection the peak rose from 88 to 89.
Timing uses collection on exhaustion and includes setup, loading and
decoding. Peak runs force collection before each dispatch allocation.
The [block protocol](BlockStudy.md) uses five warmed batches in fixed
order. These CPU samples do not establish host time or memory bounds.

On one, two, four and eight successive choices the Pruned tapes had
1,116, 2,582, 5,508 and 11,360 instructions. Those steps either return
the input or reconstruct it from its two projections. Code grew roughly
linearly in this sample. With nested state, four reconstructions still
took 64,380 dispatches, just below Shared at 64,408. The current join
loses the information that the next projections could reuse.

## Checks and next experiment

The [driver](BranchStudy.hs) compared 14,976 serialized cases across
six modes, 13 steps including a [compiled surface step](BranchStep.surface),
64 boundaries and three capacity and allowance settings. It checks the
intrinsic interpreter and flat arena against the Haskell dispatch and
survivor predictions, plus the original step value. Small inputs also
run without intrinsics. The 156 benchmark rows check allocation bounds,
bank sufficiency and success at the predicted dispatch limit with
refusal one below. The forced-collection runs check results separately.

The experiment assumes valid exact boundary counts. It rejects remaining
repeats, including those inside an arm, after intrinsic and conditional
recognition. No production backend or admission behavior changed.

The [join study](JoinStudy.md) tests preserving shared child descriptions
and carrying selected fields through a join. It covers unequal shapes,
zero, compressed numerals and successive choices.

~~~sh
sh experiments/run-branch-study.sh > /tmp/branches.csv
diff -u experiments/BranchStudy.csv /tmp/branches.csv
sh experiments/run-branch-study.sh space > /tmp/branch-space.csv
diff -u experiments/BranchSpace.csv /tmp/branch-space.csv
sh experiments/run-branch-study.sh timing > /tmp/branch-timing.csv
~~~
