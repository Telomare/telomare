# A stateful arena host

[Session.hs](../arena/Backend/Arena/Session.hs) runs a sequence of steps in a single fixed
arena. State starts at zero. The host supplies exact logical sizes and
retains the committed state and its size annotation. The next state
becomes current only after the sink acknowledges the whole output.

## Try it

From the repository root in the GHC environment, run a source program or
a saved step term. This example uses a four-byte input limit.

```sh
printf '1\n2\n1234567890123\n4\n' |
  sh experiments/run-host-study.sh run examples/counter.surface 32 2 4 10 8 1000
```

Standard output contains 1, 3 and 7 on separate lines. The third input
is rejected on stderr. The last addition starts from 3.

| Argument after the filename | Unit and scope |
|---|---|
| 32 | Arena cells shared by state, input, annotations, execution and output |
| 2 | 64-bit words per arithmetic bank, at least one |
| 4 | UTF-8 input bytes per record |
| 10 | Parser slots per record |
| 8 | ASCII bytes in the formatted output |
| 1000 | Flat instructions per step, including tests, moves, loop control and halt |

The command consumes one value per line. Line feeds used for framing are
outside both byte limits. An empty record is a syntax error. The CLI
discards any unread suffix of a rejected line before trying the next
record. A source that never terminates its line can still block the CLI.
Input and output devices are outside the execution budget.

## Commit and recovery

1. Pin the old state and size so precise collections cannot discard them
   even after their final use by the step.
2. Parse directly into the arena. Measure the input and assemble
   `((|s|, |i|), (s, i))` with canonical pair construction.
3. Run the prepared flat program under the instruction limit. Split its
   result with the logical projections, including for zero and compressed
   numerals. State and output may share arbitrary subgraphs.
4. Compute the candidate state's exact size, then check the entire
   formatted output before emitting a character.
5. Call the sink's completion callback. The CLI writes a line feed and
   flushes stdout. After successful completion, replace the two host
   roots and reclaim everything unreachable from them.

A syntax, storage, scratch, instruction or output refusal returns a typed
failure without sending output. An exception from a source, sink or
completion callback restores the old state and propagates. External bytes
already accepted by a sink cannot be recalled. The CLI stops on I/O
exceptions. The library never retries automatically. This is an in-memory
commit policy, with no crash recovery or exactly-once delivery guarantee.

The Haskell API opens a session with `open mode limits steps flat`.
Supply `advance session source sink finish` with callbacks for one record.
Calls on one session are serialized. Callbacks must not re-enter the same
session. The report includes parser and execution measurements, retained
cells, and ordinary pairs visited while computing each size.

## Counting shared state

A numeral contributes its numeric value. A pair contributes one plus
the sizes of both children. The host uses an explicit postorder traversal
and a bounded memo table indexed by arena address. Each distinct pair is
visited once, and a repeated child contributes its full size at each use.
The arithmetic workspace handles large counts. An unrepresentable count
rejects the attempt instead of rounding the annotation.

The previous state is immutable and pinned throughout the attempt. An
edge pointing to that exact root can reuse its verified count. This
shortcut requires no structural comparison. With repeated doubling, the
256th step peaked at 836 cells in the initial full recount experiment.
Reusing the previous count reduced the peak to 263. Both retained 259 cells.
The 255 pairs represent a state with 2^256 − 1 logical nodes. The extra
four cells hold its cached size. The next doubling exceeded four words
per bank. A subsequent reset read the previous exact size and released
all retained cells.

| Stress case | Counted state pairs | Peak cells | Retained cells |
|---|---:|---:|---:|
| Doubling, step 64 | 1 | 67 | 64 |
| Doubling, step 128 | 1 | 133 | 129 |
| Doubling, step 256 | 1 | 263 | 259 |
| Reset after refused doubling | 0 | 264 | 0 |
| 127 shared pairs built in one step | 127 | 256 | 129 |
| Replacement, step 10,000 | 5 | 14 | 5 |

The fresh case starts from one and builds the whole shared graph within
one step. The next step observed 2^128 − 1. The replacement case returns
the same five-element input as both state and output. It used a 16-cell
arena and retained exactly five cells after every step.

## Scope and verification

Run `sh experiments/run-host-study.sh` for the [driver](HostStudy.hs) and
[recorded rows](HostStudy.csv). The tests compared 504 sequential results
with the existing evaluator under ordinary collection and collection at
every execution allocation. They also injected read, partial write and
flush failures, tested the instruction cutoff, and checked state recovery
after malformed input and resource refusals. The control study passed
again, including 36,960 small comparisons.

The host reuses the arena, arithmetic banks, frame and bounded control
storage. The size memo array needs eight bytes per arena cell per active
traversal. Temporary large counts use arena cells. A fresh graph can need
considerable staging space while intermediate annotations are live.
An accepted state may still leave insufficient space for the next input.
Rollback keeps the prior state intact in that case as well.

This first implementation clears traversal marks and sweeps the full
arena at five boundaries on a successful step, plus any collections
inside dispatch. The [reclamation study](ReclaimStudy.md) reduces those passes
and measures throughput with large mostly empty arenas. The instruction
limit counts dispatches only. It does not bound elapsed time, work inside
one primitive, host processing, device latency or total process memory.
It is independent of the published reference and digits reports.
The production CLI and cost models are unchanged.
