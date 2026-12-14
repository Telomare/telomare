# Tracking loop fields in the arena

**Field information proved spare capacity for the compiled reverse step.**
In a 512-cell arena the new survivor bound was 162 cells, with 130
observed. The previous analysis allowed all 512. The largest improvement
came from keeping the value returned at termination separate from the
tuple used in the next iteration.

The same improvement did not carry through to the generated predictors.
Keep this experiment separate from admission decisions. My next step
would be to identify the first loss of a useful bound in each nested loop,
starting with reverse and its generated predictor. Distinguish unknown
fuel, growing state and double counting of shared roots before adding
more analysis passes.

## Results

[The CSV](FieldStudy.csv) compares the [previous analysis](StaticStudy.md),
a version that tracks fields using only the graph and arena parameters,
and one that also reads a bounded description of the dispatch argument.
All use the same initial occupancy. The controls have a 10,000 instruction
budget. The four source steps and eight predictors have two million.
All use four 64-bit words per scratch bank.

| Program | Previous live bound | Graph with fields | With argument | Observed peak |
|---|---:|---:|---:|---:|
| Swap two fields 1,024 times | 512 | 22 | 22 | 0 |
| Transfer 32 elements | 512 | 512 | 91 | 33 |
| Transfer 64 elements | 512 | 512 | 155 | 65 |
| Transfer 128 elements | 512 | 512 | 283 | 129 |
| Transfer 129 elements | 512 | 512 | 512 | 130 |
| Compiled reverse, 64 elements | 512 | 512 | 162 | 130 |
| Compiled sum, 32 elements | 512 | 512 | 512 | 34 |
| Compiled gcd, size 8 | 512 | 512 | 512 | 1 |
| Compiled Fibonacci, size 7 | 512 | 512 | 512 | 14 |

The observed peak counts survivors immediately before allocation.
The swap control can have zero survivors because its fields are immediate
and its previous container can die before allocating the next one.
The jump at 129 is an analysis cutoff. Runtime behavior changes smoothly
across those two samples.

For compiled reverse the attempt bound fell from 4,929,691 to 2,100.
The resulting collection bound was five. Dispatch allocated 196 cells
and never collected. For the eight predictors, field tracking with the
argument lowered the attempt ceilings to 58–65 million. All eight still
allowed 512 survivors, with 207–348 observed. Only one of four source
steps and none of the generated predictors proved spare capacity.

## How the experiment works

[FieldGC.hs](FieldGC.hs) tracks the maximum fresh reach of each SSA value
and facts about its fields, numeral representation and input origins.
The initial occupancy covers inherited cells once. Some values have the
stronger property that every head along their right spine reaches only
inherited cells. Projecting a head then adds no fresh reach. A newly
allocated numeric tail still has that property because all its heads
are zero. Newly allocated spine cells are charged to the whole value.
Accumulating a fresh element requires accounting for its reach too.

The optional input description reads six levels of pair structure,
retains numeric literals and checks short right spines at the cutoff
up to 128 links. The driver uses the same value it serializes into the
arena. These are additional pre-dispatch facts. A backend would have to
produce them from trusted boundary data and charge their acquisition.
The graph-only mode uses no such description.

For an unknown trip count the analysis joins initial and returning
states field by field until another body pass fits the candidate.
It keeps six levels of fields at joins and tries six refinements at
each of the first two loop depths. On failure it reruns the body with
an unknown state that may occupy the whole arena. Deeper loops start
with that fallback. Only the accepted pass supplies allocation charges.

For a loop without nested repeats and a known fuel ceiling up to 128
at either of those depths, the analysis propagates abstract states
through that many iterations. It includes zero trips and all early exits.
When a final choice supplies the flag and next state through projections,
it analyzes each arm separately to exclude a proven stop from the next
iteration. Both arms still count toward the current iteration's peak,
work and possible results. Without this separation the compiled reverse
loop mixed its returned list with its working tuple and reached 512.

The analysis uses the existing logical root maps, maximum instruction
charges across visits and the [path bound](StaticGC.hs). When all loops
have finite summaries it can also cap attempts by the sum of those
charges along the most expensive branches. The resulting estimates feed
the [collection rule](CollectionBound.hs). The reported work covers the
dispatcher's collector. Analysis overhead and the host's own collections
remain separate. The experiment changes no production evaluator or model.

## Verification

Run the following from the repository root.

~~~sh
sh experiments/run-field-study.sh > fields.csv
sh experiments/run-static-study.sh > baseline.csv
~~~

[The driver](FieldStudy.hs) checks 5,152 paired runs per mode and 1,140
additional transfer cases. Each pair compares collection before every
attempt against collection only when full. Checks cover attempted
allocations, survivor peaks, collection work, failure status and
successful allocation counts. The transfer cases include both directions
of the stop branch, newly created heads, numeric tails, mixed elements,
multi-limb values, short budgets and tight arenas. The original 4,256
paired checks and baseline CSV remain reproducible. These tests support
the implementation but do not establish backend conformance.
