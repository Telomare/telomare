# Consecutive tail projections

**Use Selective as the next experimental baseline for chains of two
or more tail projections.** On a list of 32 ones, predicting four
projections took 4,279 arena instructions, down from 21,419 with
[Guarded](ChildStudy.md). At sixteen projections the count grew to
4,794. Retaining every suffix of a nested list is the main regression.

## Results

The [counts](TailStudy.csv) describe dispatch of the generated predictor.
The final two columns give warmed [arena CPU times](TailTiming.csv) in
microseconds. Each depth case pairs the state with its final suffix.
The keep cases return every intermediate suffix.

| Case | Guarded | Cached | Final | Selective | Guarded µs | Selective µs |
|---|---:|---:|---:|---:|---:|---:|
| Depth 2 | 10,466 | 4,215 | 15,389 | 4,210 | 127.7 | 56.1 |
| Depth 4 | 21,419 | 4,305 | 14,985 | 4,279 | 275.5 | 56.6 |
| Depth 8 | 41,065 | 4,517 | 14,179 | 4,437 | 515.2 | 59.0 |
| Depth 16 | 71,278 | 5,030 | 12,566 | 4,794 | 902.9 | 63.4 |
| Keep 8 | 41,449 | 4,895 | 92,978 | 4,836 | 535.2 | 68.6 |
| Nested, depth 4 | 37,101 | 33,315 | 26,385 | 17,553 | 470.1 | 213.9 |
| Nested, keep 4 | 37,268 | 50,034 | 91,117 | 50,018 | 466.9 | 623.4 |
| Wide heads | 42,284 | 21,223 | 30,597 | 21,197 | 2,388.5 | 1,265.8 |
| Cross immediate threshold | 3,983 | 4,811 | 4,777 | 4,799 | 68.5 | 81.2 |

At depth 16, Selective reduced the static tape from 7,981 to 4,234
instructions, fresh allocation from 17,052 to 1,173 cells and collections
from four to zero in the 4,096-cell test arena. Returning all eight
tails grew the tape from 5,460 to 6,076 instructions. Final had the
smallest tape at depth 16 but expanded to 24,207 instructions for
keep 8 because the same size expressions occurred at many root checks.

[Peak occupied cells](TailSpace.csv) include the loaded input and use
collection before every dispatch allocation. They fell from 66 to 54 at
depth 16 and from 95 to 80 for nested keep 4. Crossing from a wide
number into the immediate range raised the peak from 17 to 29.
The timing runs use collection on exhaustion, include loading and
decoding, and report the median of five warmed batches in fixed order.
The [block study](BlockStudy.md) describes the protocol. These are
measurements of the prototype, with no physical time or host memory
guarantee.

## What each translation does

The [generator](BlockPrediction.hs) recognizes a second tail projection
of either boundary value before slot reuse. Other values retain the
Guarded policy. All modes take the same valid, exactly annotated boundary.

* **Guarded** prepares the first split and counts and surveys later tails.
* **Cached** records whether a non-root spine ever exposes a nonzero
  head during the initial survey. If none does, all heads on the root
  spine are numerals. Each ordinary link removed subtracts one pair and
  the removed head's limb count from storage. It subtracts one link and
  the head's numeric value from the node count. For nested trees it
  reconstructs the exact suffix count from the seed and total distance.
* **Final** defers each ordinary suffix size until a consumer needs it.
  A chain that returns only the final value can avoid all intermediate
  surveys. A live intermediate root can still require an exact size.
* **Selective** shares each requested size, keeping the cheap numeric
  recurrence separate from the nested-tree survey. The core builder can
  then discard unused surveys without breaking the recurrence. The
  nested flag applies to the whole seed, even after a nested head drops
  out of the suffix.

Every scheduled projection still contributes its instruction, work,
bank width and window update. Removing a link from an ordinary pair
allocates nothing, including when its tail is a wide numeral. A positive
projection charge implies the source is already numeric. On a refresh
the predictor can therefore use that source's limb count. It reads full
entry sizes for other mapped roots before overwriting the destination.
Once the ordinary prefix runs out, each step recomputes the numeric
width to account for changes at word boundaries.

## Verification and next question

The [driver](TailStudy.hs) checks the survey flag, prefix and storage
independently on 2,060 trees. The three variants passed 5,424 serialized
tail comparisons and 5,766 general block comparisons on the intrinsic
interpreter and the flat arena. Probes include two independent paths,
heads and arithmetic after projections, roots held across allocations,
and both zero and nonzero window allowances. The 56 measured rows also
check dispatch at the predicted limit and one instruction below, bank
and allocation bounds, and results under forced collection.

The [nested head study](HeadStudy.md) tests attributing storage to the
first few dropped heads during the initial traversal. It compares fixed
cache lengths with choosing the length from the planned projections.

~~~sh
sh experiments/run-tail-study.sh > /tmp/tails.csv
diff -u experiments/TailStudy.csv /tmp/tails.csv
sh experiments/run-tail-study.sh space > /tmp/tail-space.csv
diff -u experiments/TailSpace.csv /tmp/tail-space.csv
sh experiments/run-tail-study.sh timing > /tmp/tail-timing.csv
~~~
