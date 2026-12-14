# Precise roots for structured graphs

**Keep last-use slot reuse and supply a root map at each allocation site.**
The collector matched eager clearing's peak pair occupancy on all 14 test
cases without emitting any clearing instructions. On eight recursive
predictors it examined 22–41% fewer root entries and used 13–18% less CPU
than eager clearing in this experimental runtime.

## Results

The [lifetime study](LifetimeStudy.md) showed how a dead branch condition
can stay reachable in an unused slot. Here we control which slots a tracing
collector scans. The table reports maximum occupied ordinary pair cells,
including garbage awaiting the next collection.

| Program | Reuse, full scan | Boundary clears | Eager clears | Reuse, maps |
|---|---:|---:|---:|---:|
| Stale branch condition | 200,047 | 114,688 | 114,688 | 114,688 |
| Twelve consecutive expansions | 115,754 | 115,754 | 115,754 | 115,754 |
| Reverse 64, digits | 548 | 548 | 544 | 544 |
| Sum 32, reference | 592 | 590 | 588 | 588 |
| GCD index 8, reference | 619 | 619 | 598 | 598 |
| Fibonacci 7, reference | 586 | 586 | 552 | 552 |

The stale condition survived into a second expansion with full scanning.
Maps reduced peak occupancy by 43%. On the consecutive expansions, slot
reuse alone already overwrote the old references. The earlier study's MB
figures measured the Haskell runtime and cannot be converted directly to
these cell counts.

For reference Fibonacci, collections examined 135,651 root entries with
maps versus 198,513 under full scanning. Median CPU per report was 122 ms
with maps, 129 ms with reuse alone and 148 ms with eager clearing. Across
all eight predictors, CPU with maps was within 6% of reuse alone. Small
timing differences can be noise. This interpreter uses persistent maps and
a separate tracing heap. Its absolute times do not predict native execution
speed or warrant replacing the faster existing graph interpreter.

## How the collector works

[Roots.hs](../arena/Backend/Arena/Roots.hs) runs a backward pass over the physical slot
layout from [Graph.hs](../arena/Backend/Arena/Graph.hs). A result kills its destination before
the pass adds the instruction's operands. This order covers an operand that
shares its slot with the result.

* At a choice, the test and both arms' captures are required before
  dispatch. The selected arm inherits the join's live slots and uses its
  own local liveness. Untaken-arm captures can die immediately.
* A repeat body inherits live caller slots and all external body captures.
  A capture needed on the next iteration stays live after its last local
  read. The state parameter is rebound on entry. The driver roots each
  active loop's fuel separately, including all enclosing drivers.
* The only possible pair allocation sites are pair construction, addition
  and divmod. The frame map describes the live slots on instruction entry.
  The allocator also roots its two operands. This protects a partially
  constructed spine across collections inside addition. No collection
  occurs between producing a result and installing it in the frame.

The nonmoving heap uses monotone cell identifiers and traces reachable
pairs into a fresh table. An invalid dereference fails instead of silently
aliasing a newer cell. Numerals are immediate in this model. The experiment
excludes arbitrary-precision integer storage, host stack, heap table
overhead, collector workspace and map storage from pair occupancy. Input
loading finishes before the first collection. It would need its own roots
if loading could trigger collection. The current structured code uses one
frame with nested blocks. A future call stack would also need maps for
suspended frames.

## Metadata cost

The prototype uses integer sets. A fixed bitmap for a 163-slot reference
Fibonacci frame would take 21 bytes per site. Its 13,477 sites use 3,510
distinct maps. Storing each bitmap once and using two-byte indices would
take 100,664 bytes versus 283,017 bytes for independent bitmaps. This
estimate excludes instruction addresses, alignment and lookup structures.
Compute both sizes per program before choosing an encoding. On small
frames even a two-byte index can exceed the bitmap itself.

## Reproduction

Run `sh experiments/run-root-study.sh > roots.csv` from the repository root.
[RootStudy.hs](RootStudy.hs) reuses the six lifetime stress cases and
eight recursive standard predictors. The [recorded CSV](RootStudy.csv)
includes the candidate map statistics for each layout. Full scans visit
every initialized frame binding, including cleared slots. The root count
also includes driver fuel and temporary allocator operands, with duplicates.
The collector runs before the first post-load pair allocation and every
16,384 allocations on stress cases or 256 on predictors. Max survivors
counts cells immediately after tracing. CPU uses the prior five-batch
median harness on predictors only, excluding graph and map construction.

All measured outputs matched Core.Eval.run. A separate check discards
unmapped frame bindings at every potential allocation site and collects
before every ordinary pair allocation. It passed 36,962 small and nested
loop comparisons, plus checks on the four steps and both models' extended
reports. A temporary negative control omitting the loop driver's fuel root
failed with a missing cell. These tests provide finite evidence of coverage.

## Next experiment

Test an indexed arena with packed root bitmaps and a fixed heap limit.
Measure collector workspace, allocation failure behavior and large numeral
storage before using this architecture for a backend resource guarantee.
In particular, a bound must cover the time between collections and storage
used by the collector itself. No published cost model changed.
