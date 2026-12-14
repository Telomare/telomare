# Extending the numeric head survey

**Use FreeHeads for the next experiment.** On reverse of 1 through
128 it reduced predictor dispatch from 260,789 to 61,832 instructions.
That matches the cost of reversing 128 ones. The improvement comes
from avoiding a second traversal at entry and skipping redundant width
calculations in the loop. Production is unchanged.

## What 64 meant

[LinkFuel](LinkStudy.md) uses a quick survey that gives up on encountering
a head of spine length 64. The arena stores numerals below 2^63 directly.
The cheap test was sufficient to establish that a head needed no limb
storage, but conservative enough to miss common inputs.

For loop seeds already selected by the [planner](../arena/Backend/Arena/Planner/JoinPlan.hs), the
[generator](BlockPrediction.hs) only needs the ordinary prefix length,
storage and a nested-head flag. It can omit individual head totals and
fall back to the tagged survey. The old projection path still requests
individual totals and keeps its original survey.

All four variants start with the exact logical node count minus the
root spine length. Each examined nonzero head contributes its spine
length. Zero remainder proves every examined head is numeric and the
remaining suffix is numeric. A hidden nested pair would leave some
nodes unaccounted for. Until this check succeeds, width estimates are
speculative. A zero head or visibly nested head stops the attempt.
This avoids stepping through a potentially enormous compressed suffix.
If any gap remains, the tagged survey starts from the original input.

* LargerHeads raises the cutoff to 4,096 using one multiplication.
  It is fast for small heads but moves the restart to a larger value.
* MaxHeads tracks the largest spine length and checks its width once.
  A positive width requires a restart because the maximum alone cannot
  determine the total number of limb cells.
* SumHeads accumulates actual limb charges, using the existing width
  calculation for lengths at or above 4,096. A wide numeral alone
  no longer triggers a restart. The final numeric suffix is charged
  separately in every variant.
* FreeHeads uses the SumHeads survey. When splitting a list with loop
  evidence, it first compares storage with ordinary prefix length.
  Equality leaves no cells for a nested pair or wide head, so the head
  has zero storage. Otherwise the numeric proof or exact split still
  applies. This check can succeed partway through a mixed list.

## Measurements

The [scaling profiles](FrontScale.csv) count generated predictor
instructions at capacity 65,536 and allowance 32. Ascending inputs
start at one. The repeated-value probes use 16 identical heads.

| Input | LinkFuel | LargerHeads | MaxHeads | SumHeads | FreeHeads |
|---|---:|---:|---:|---:|---:|
| Ascending 32 | 16,091 | 16,161 | 16,199 | 16,257 | 15,907 |
| Ascending 63 | 31,100 | 31,232 | 31,301 | 31,421 | 30,733 |
| Ascending 64 | 82,163 | 31,799 | 31,869 | 31,991 | 31,206 |
| Ascending 96 | 160,457 | 50,117 | 50,219 | 50,405 | 46,519 |
| Ascending 128 | 260,789 | 68,446 | 68,580 | 68,830 | 61,832 |
| Repeated 4,095 | 19,345 | 10,649 | 10,671 | 10,697 | 8,266 |
| Repeated 4,096 | 19,697 | 20,279 | 11,008 | 13,449 | 10,842 |
| Repeated 2^63 − 1 | 37,297 | 37,879 | 20,358 | 31,049 | 19,642 |
| Repeated 2^63 | 37,817 | 38,391 | 39,617 | 31,561 | 31,610 |

On ascending 128, the 194,472-instruction restart disappeared, as did
65 body width calculations costing 5,081 instructions. The entry
attempt grew from 1,849 to 4,353 instructions.

The [mixed-list profile](FrontProfile.csv) shows a cost of speculation.
On a wide head followed by zero, a nested pair and one, FreeHeads pays
for width before the zero forces a restart. Entry speculation grew
from 22 to 786 instructions. Total dispatch rose from 5,521 to 6,218.
In contrast, a single wide head at the end of 31 ascending elements
fell from 33,169 to 19,230 instructions.

Across the 112 [benchmark rows per mode](FrontStudy.csv), including
the scaling series, FreeHeads improved 44, tied 65 and regressed on
three. The other losses were 5.1% on an independent short fuel with
a long list and 0.6% on a nested final element. The scaling series
repeats the two length-32 inputs from the main suite.

On ascending 128, fresh cells fell from 60,208 to 16,272 and collections
at capacity 4,096 fell from 15 to four. [Peak cells](FrontSpace.csv)
with collection at every allocation stayed at 386. The prepared tape
shrank from 3,851 to 3,798 instructions. In the [local timing sample](FrontTiming.csv)
warm arena prediction fell from 3.30 to 0.98 ms. Generation through
preparation took about 38 ms for both. These are predictor costs,
separate from running the source program.

## Verification and next investigation

The [driver](FrontStudy.hs) passed 8,596 direct survey checks and
21,588 serialized repeat comparisons across three window settings.
Direct cases include trees through eight nodes, hidden nesting,
compressed suffixes, and values around 2^63, 2^64, 2^127 and 2^128.
All 91 shared LinkFuel rows reproduced exactly. All 540 profiled
instruction totals matched the benchmark.

Next, test counting width in chunks. For 16 heads equal to 2^63,
FreeHeads spends 12,177 instructions in the entry attempt and another
11,280 on 16 width calculations in the loop. The current width term
divides by two once per bit. A cheaper exact width calculation could
help both sites and reduce the penalty for failed speculation. Check
the immediate boundary separately from the 64-bit limb boundaries and
include small inputs to measure setup overhead.
The [numeral width study](WidthStudy.md) tests this approach.

~~~sh
sh experiments/run-front-study.sh > /tmp/front.csv
diff -u experiments/FrontStudy.csv /tmp/front.csv
sh experiments/run-front-study.sh profile > /tmp/front-profile.csv
sh experiments/run-front-study.sh scale > /tmp/front-scale.csv
sh experiments/run-front-study.sh space > /tmp/front-space.csv
sh experiments/run-front-study.sh timing > /tmp/front-timing.csv
~~~
