# A core cost program for the arena

**Keep the two standard fields and offer a resources schema for provisioning.**
The experiment generates a closed core term for a particular step. The
only argument at runtime is the exact step boundary (§8.2). The term
works on both evaluators after a text round trip. The model remains
experimental. The production registry and budget checks are unchanged.

From the repository root, run the checks or emit a predictor with either
schema. Building uses the local GHC toolchain.

~~~sh
experiments/run-arena-report.sh
experiments/run-arena-report.sh examples/gcd.surface standard > /tmp/gcd-standard.core
experiments/run-arena-report.sh examples/gcd.surface resources > /tmp/gcd-resources.core
~~~

## Contract

The first line identifies the artifact format, model and schema.

~~~text
-- newlang-cost 1 arena-cumulative-draft1 resources
~~~

[The reader](ArenaReport.hs) requires this version and a recognized
schema, rejects duplicate headers and decodes fields by name. An
internal node must be nonzero. A positive numeral represents a pair
whose head is zero, so testing for an ordinary pair would be incorrect.
Leaves must be numerals. The standard layout is (time, space). The
resources layout nests the following fields to the right in table order.

| Field | Unit and meaning |
|---|---|
| time | Dispatch work units from [the native rules](ArenaCost.md), including halt |
| space | Array payload bytes for the profile below, including inherited storage and temporary arrays |
| instructions | Dynamic tape instructions including halt |
| fresh-cells | Cumulative value cells allocated during dispatch |
| capacity-cells | Sufficient value cells including host staging, before profile floors |
| bank-words | Sufficient 64-bit words per arithmetic bank, before profile floors |
| host-gc | Host reclamation work units from [the management study](ManagementStudy.md) |

Use the resources schema to configure a session. The two standard fields
alone cannot determine the individual capacities. Time excludes predictor
execution and host work. Host GC excludes node counting itself, parsing,
rendering and callbacks. There is no input spelling or output length
guarantee in either layout. Keep instruction, parsing and output checks
separate. The [native diagnostic](ArenaCost.md) still gives output length.

## Which execution the report describes

Assume Deferred settlement, OnFull collection, 64-bit array elements
where applicable, and a capacity sufficient to avoid dispatch GC and
staging retries. For each record take C = max(65536, capacity-cells),
W = max(256, bank-words) and P = 65536 parser slots. The floors follow
the current defaults and are fixed by the draft model name. This is
a provisioning calculation with unbounded naturals. It never resizes
a live session. A host must check representability and availability.
A session with smaller limits can still succeed outside this guarantee.

* Fixed bytes are 9 P + 8 (17 + frame slots + fuel slots + tape length)
  plus bitmap and row-index bytes. Charge the entire shared plan's array
  payload to each report.
* Add 49 C + 52 W bytes. The persistent portion is 25 C + 32 W. Allow
  three memo arrays of 8 C bytes each and one digit buffer of 20 W bytes
  even if none of them is reused or freed during the record.
* Allow 8 + 11 C host work units. Input collection costs at most
  5 + 5 C, candidate clearing at most C and settlement at most 3 + 5 C.
  This covers arbitrary inherited address history. The term never reads
  session meters. A sufficiently provisioned dispatch has no GC charge.

For a persistent session provisioned above either floor, recompute these
formulas with the actual capacities where larger. A previous large
record can leave both larger arrays and a high surviving address. The
portable per-record space and host bounds cannot just be carried over
to a larger profile. A production design should bind the configured
profile in static metadata or account for the reservation separately.

## Translation and precision

[BlockPrediction.accounting](BlockPrediction.hs) specializes the Branch
graph with Reuse slot assignment and the earlier [width rules](WidthStudy.md).
It follows the selected arms, repeat fuel and stop flags. In place of
a survivor window it carries a single cumulative allocation count,
including continuing fuel decrements. Terminal arms return a staging
allowance and numeral width. No step value appears in the final report.

For a tree with unshared storage S and node count n, at most S ordinary
nodes can each allocate at most L(n) limbs for their exact counts.
A numeral already supplies its own count. L is the native limb rule.
The generator combines seed, loading and dispatch peaks by maximum,
allowing all dispatch allocations to remain occupied. A compressed
numeric result needs at most L(n) limbs to split its predecessor.
For an ordinary result only the candidate state needs counting. When
its description is still available, use its own storage and node count.
Otherwise use the entire result. The result node count also bounds both
child sizes for the bank calculation. This loses some precision at
width boundaries.

On the initial 164 records using the whole ordinary result for staging
overestimated capacity on 39 records, by up to 55 cells. Keeping the
candidate description reduced those figures to 23 and 18. For example
the wide-14 estimate fell from 77 to 22 cells, matching the native rule.

## Checks and limits

[The harness](ArenaReportStudy.hs) generates, saves and reloads both
schemas, runs each on the intrinsic interpreter and the flat arena,
checks their common fields, and compares against the independent native
forecast and management formulas. It also runs the original flat step
with the reported cell and bank requirements before floors, checking
the result and zero collections. This last check uses raw dispatch.
Host staging is compared to the native estimate.

Across [166 records](ArenaReportStudy.csv) from 39 programs, dispatch
work, instructions and fresh cells agreed exactly. Capacity matched on
143 records and bank width on 159. Maximum excesses were 18 cells and
one word. Both matched for all 59 fixture records. The additional cases
include wide carries, shared results, nested loops, all six intrinsics,
65,541 required cells and a 257-word bank. The CSV's savedBytes and
tape columns measure the resources predictor itself. Fixture tapes
ranged from 2,439 to 88,934 instructions.

The runs check agreement, not universal soundness. The generator and
native estimator share lowering and arithmetic conventions. Before
registration, audit description preservation across joins and loops,
prove the local charges and address the physical conversion obligations
in §15.1. Space excludes boxed objects, GHC overhead, predictor execution
and external buffers. There is no physical latency or RSS guarantee.

For integration I recommend sharing the existing artifact envelope and
schema traversal with Core.Report while dispatching on the model before
selecting legal layouts. Keep arena generation in the arena package to
avoid making the core interpreter depend on the backend. A useful next
experiment is to measure how the fixed default reservation affects space
budgets across profiles and persistent histories.

The [reservation experiment](ReservationStudy.md) tests a separate
requirements model and prices persistent sessions at the host boundary.
