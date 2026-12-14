# Bounded input and streaming output

[Boundary.hs](../arena/Backend/Arena/Boundary.hs) applies a prepared flat core program to one
UTF-8 value. It parses directly into the arena, measures the exact size
of the formatted result and emits one ASCII character at a time.
**The output sink receives nothing if a resource check fails.** A sink
that fails during writing can still leave a partial external result.

## Try it

Run from the repository root with the project's GHC environment.

```sh
printf 'step = id\n' > /tmp/arena-id.core
printf '[1,2]' | sh experiments/run-boundary-study.sh eval /tmp/arena-id.core 2 1 5 3 6
```

The limits in order are arena cells, 64-bit words per arithmetic bank,
UTF-8 input bytes, parser slots and output bytes. The example consumes
five bytes and emits six, `[1, 2]`, without a trailing newline. Lowering
the final limit to five yields `OutputLimit` and empty stdout. Diagnostics
go to stderr. Standard input contains a single value through EOF.
Whitespace and any input newline count toward the input limit.

The experimental command follows `newlang eval` semantics. A saved step or
predictor expects its full annotated boundary. The production host and
its cost reports are unchanged.

## How the limits work

The parser accepts numerals, right-nested tuples, lists and quoted text
with the same escapes as Core.Value.parseVal. It counts UTF-8 bytes as
decoded characters arrive. It may read one additional character to detect
a limit violation. Invalid UTF-8 and device errors are host I/O failures.
Open delimiters and completed values occupy one slot each. At a closing
delimiter the parser reduces those values from right to left. Width and
nesting both matter. Even a list of zeros that becomes a small numeral
needs space for its pending elements under this strategy.

A leading zero on a large numeral replaces the suffix. Input subtrees
have a single owner at this point, so the parser copies the suffix digits
to scratch and recycles the old limb cells before storing the successor.
The evaluator's general pair operation cannot assume that ownership.

After dispatch, the collector is idle and the value graph is immutable.
The adapter reuses its mark bytes and worklist for two iterative passes.

1. A postorder walk caches the formatted length of each reachable pair
   by address. A repeated reference adds its cached length every time,
   while its children are visited once. Addition checks the remaining
   output budget before performing machine arithmetic. The walk can
   stop on the first oversized subtree.
2. A forward traversal reproduces Core.Value.showVal, flattening right
   spines and visiting each output occurrence. The sink sees only the
   final text. This pass takes time proportional to expanded output
   plus decimal conversion work.

The formatting rule matters. Let x and y be the two child lengths.
With a numeric right child, the parent needs x + y + 4 characters. A
pair as the right child usually gives x + y + 2. When that pair is a
singleton list, its final comma, space and zero disappear as the parent
becomes a list. The length is then (x − 1) + y. All three expressions
are at least as large as either child, so early rejection is sound.
The preflight also exercises decimal conversion for large numerals.
An output value wider than bank A can cause `ScratchExhausted` even if
the preceding double-width multiplication succeeded.

### Additional array payloads

| Component | Storage on a 64-bit host |
|---|---:|
| Parser tags and values | 9 bytes per parser slot |
| Cached formatted lengths | 8 bytes per arena cell |
| Reversed digits of one numeral | 20 bytes per word of bank width |
| Traversal stack and marks | Reused from the arena collector |

The adapter requires at least one word per bank. Decimal conversion uses
bank A and a digit buffer large enough for any value fitting that bank.
The output byte budget does not reserve an output-sized array. The table
excludes Haskell runtime objects, callback storage, device buffers and
program preparation. The adapter controls its explicit buffers, without
claiming a bound on whole-process memory.

## Checks and measurements

Run `sh experiments/run-boundary-study.sh` for the [checks](../test/arena/BoundaryChecks.hs)
and [stress data](BoundaryStudy.csv). The test harness runs with a 64 KiB
GHC stack limit. The following cases stream into a counting sink.

| Case | Input bytes | Peak parser slots | Reachable pairs visited | Output bytes |
|---|---:|---:|---:|---:|
| 20,000 nested pairs | 80,001 | 20,002 | 20,000 | 100,001 |
| List of 20,000 zeros | 40,002 | 20,001 | 0 | 5 |
| Sixteen rounds of duplication | 6 | 3 | 16 | 262,142 |

Starting at 1, each duplication pairs the previous value with itself.
After k positive rounds there are k distinct pairs and the canonical
output has 4 × 2^k − 2 bytes. Sixty rounds exceeded a million-byte limit.
One thousand rounds exceeded the maximum positive Int limit. Both failed
before emitting any byte. These cases exercise shared subtrees and checked
addition without recursively unfolding the result.

All 11,050 reference comparisons matched the canonical text and length.
Each case was repeated with a one-byte-short output budget and produced
no output. Further tests cover syntax, Unicode accounting, parser capacity,
input heap exhaustion, recycled numeral limbs and scratch failures.
The control study passed again with unchanged depth and instruction counts.

## Stateful follow-up

The [stateful host](HostStudy.md) uses this parser and serializer for
successive steps. It restores collector metadata between traversals,
keeps the prior state alive for rollback and commits after sink completion.
