# Fixed-capacity graph evaluator

[Machine.hs](../arena/Backend/Arena/Machine.hs) runs an optimized graph in a nonmoving heap of
interchangeable pair and numeral cells. It collects on demand and returns
a typed failure if the requested cell still cannot be allocated. The
capacity covers **stored values inside the arena**.
The [arithmetic study](WorkspaceStudy.md) covers the separate scratch budget.
The host supplies the control stack, code, input and output storage.
See the [control study](ControlStudy.md) for an alternative dispatcher
with statically bounded loop storage.

## Try it

From the repository root in the GHC environment, apply a saved core term
or cost program to a value. The value is passed directly to the term, so a
step or predictor expects its complete annotated boundary.

```sh
printf 'step = <id, id>\n' > /tmp/arena-pair.core
sh experiments/run-arena-study.sh eval 2 /tmp/arena-pair.core 9223372036854775808
sh experiments/run-arena-study.sh eval 1 /tmp/arena-pair.core 9223372036854775808
```

The first command that evaluates the term prints a pair of equal numerals.
Both fields point to one numeral cell. The second evaluation reports
`Exhausted` and exits unsuccessfully because the new pair needs one more
cell. Statistics go to stderr. The script compiles the experiment in a
temporary directory. The production CLI is unchanged.

In Haskell, prepare a graph once and supply the capacity per evaluation.

```hs
let plan = Arena.prepare (GraphIR.lower GraphIR.Branch (Core.Library.compile True term))
let (result, stats) = Arena.execute Arena.OnFull 2048 plan input
```

Use valid SSA graphs as input. Preparation checks scope and uniqueness,
assigns last-use slots and builds root maps. The pure evaluator creates a
fresh arena per call. A failed run exposes counters and no partial value.
`InputTooLarge` indicates that loading could not finish. Loading unfolds
each occurrence and has no garbage to collect. `InvalidCapacity` covers
negative or unaddressable sizes. The host needs enough memory to reserve
the arrays up front. Host allocation failure falls outside this API.

## Storage

For N cells and F physical frame slots, the following are the fixed array
payload sizes, excluding headers, alignment and host structures.

| Component | Bytes |
|---|---:|
| Two 64-bit fields per cell | 16 N |
| Mark bytes | N |
| Collector worklist of tagged references | 8 N |
| Frame | 8 F |
| Read-only maps, shared across calls | bitmap_bytes + index_bytes in CSV |

Zero through 2^63−1 are immediate. Other words use the two high bits to
distinguish ordinary pairs from numeral references. A large numeral stores
one 64-bit payload and a next link per cell, most significant limb first.
No limb payload is interpreted as a reference. A free cell stores its own
free-list link. Any free slot can satisfy any single allocation. There is
no external fragmentation from contiguous-run requirements. A numeral
pays for one link per limb and any unused bits of its highest limb.

Marking sets the mark before pushing. Even with sharing, each cell can
enter the worklist at most once per collection. Sweeping visits N cells
and rebuilds the free list. With 512 cells the arena and collector arrays
occupy 12,800 bytes before frame and maps. The 8 N worklist is a worst-case
reservation. The largest observed pending depth was 74 in the measured
workloads. A smaller worklist would need a safe overflow strategy.

Each potential allocation gets a packed frame bitmap. The compiler chooses
a flat table or deduplicated rows with a 16-bit index per site, whichever
takes fewer bytes and fits the index range. For reference Fibonacci, 25,352
sites used 4,308 different 21-byte rows. The packed table and indices occupy
141,172 bytes versus 532,392 bytes for flat rows. Program metadata can
exceed the value heap, especially for a small arena.

The [root analysis](../arena/Backend/Arena/Roots.hs) now accepts the evaluator's allocation
sites. Taking a numeral tail and decrementing loop fuel can allocate limbs.
The fuel update uses a back-edge map for live caller slots and captures.
The driver additionally protects the next state and active fuels. Allocation
protects partial limb chains, pair operands and the remainder while building
a quotient. The collector is synchronous. Control never transfers to it
between an instruction returning and storing its result.

## Results

Run `sh experiments/run-arena-study.sh > arena.csv` to repeat the
[study](ArenaStudy.hs). The [recorded data](ArenaStudy.csv) use the
previous workload sizes and median of five CPU batches under GHC -O1.
Times cover arena initialization, input loading, execution and output
conversion. Preparation is outside the timed region. The stress rows
record counters only.

| Reference Fibonacci at 7 | Collections | Marked cells, cumulative | Swept slots, cumulative | CPU |
|---|---:|---:|---:|---:|
| 512 cells | 1,053 | 198,065 | 539,136 | 28.77 ms |
| 2,048 cells | 182 | 32,992 | 372,736 | 26.51 ms |
| 8,192 cells | 42 | 7,767 | 344,064 | 26.26 ms |

All eight recursive predictors ran at 512, 2,048 and 8,192 cells.
Increasing capacity from 2,048 to 8,192 quadrupled the arena reservation
and reduced CPU by less than 4% on each of these cases. This is a local
tradeoff, not a universal sizing rule. Peak occupied cells include garbage
waiting for collection. A full arena does not establish a live-set minimum.

The twelve-expansion chain allocated 1,200,091 pairs in 120,000 slots
with 11 collections. Squaring 2^4096 took exactly 260 cells under the
current instruction-entry rooting policy. Two 65-limb operands and their
pair take 131 cells. The 8,193-bit product takes 129 more. At 259 cells
evaluation failed cleanly during construction.

## Verification and remaining limits

* 36,960 small comparisons used both graph modes and both primitive
  selection settings, collecting before every execution allocation.
* Additional checks covered numeral tag boundaries, all six library
  primitives, mixed trees, nested loops, multi-limb fuel updates, input
  overflow, partial results, and a capacity sweep from zero to 40 cells.
* The four ordinary steps, both predictor models and both report layouts
  were checked against the existing evaluator. Two runs agreed on every
  non-timing CSV field.

The recorded CPU times here predate the fixed arithmetic buffer. The
[workspace study](WorkspaceStudy.md) reproduced all non-timing fields.
Control, conversion of the tree at entry and exit, the compiler and host
runtime are outside the cell limit. The unpacked result can be much
larger than a shared graph. Existing reference and digits reports describe
their original machines. Arena exhaustion does not imply that a step
exceeds either published bound.
