# Chunked UTF-8 input for the arena CLI

The arena CLI now uses [the standalone reader](Reader-chunk.patch).
It speeds up input-heavy programs across the tested layouts, works on
open pipes and retains a bounded amount of input. It adds the text
dependency to the executable. It leaves the arena API, interpreter,
state ownership and division implementation alone.

## Direct comparison

Median microseconds per record in the [standalone trial](ReaderStandaloneSummary.csv),
including startup, file input, execution, output and per-record flushing.
Each binary processed six batches per workload with order reversed
between seeds. All 84 batches produced the expected output.

| Program | Original | Buffered | Time saved |
|---|---:|---:|---:|
| Discard 32 wide numbers | 411.71 | 282.55 | 31.4% |
| Sum 32 × 256 bits | 120.89 | 87.31 | 27.8% |
| Sum 32 × 1024 bits | 474.90 | 344.21 | 27.5% |
| GCD 256 bits | 49.57 | 47.28 | 4.6% |
| GCD 1024 bits | 393.88 | 383.97 | 2.5% |
| Running counter | 1.189 | 1.116 | 6.1% |
| Discard quoted UTF-8 with CRLF | 41.72 | 33.68 | 19.3% |

The buffered build won 41 of 42 paired batches. The one loss was on
1024-bit GCD. The input-heavy workload benefits most. Computation still
dominates GCD.

## Controlling for code placement

The [test-only reader](Reader.patch) selects getChar, hGetChunk or
strict whole-input hGetContents at runtime in one binary. The latter
two share a Text cursor. The memory control includes loading the whole
file, requires EOF and scales with file size. It is only a timing control.

In the [same-binary trials](ReaderCLISummary.csv) buffering cut 1024-bit
sum time by 29.0% on base and 28.4% with [division rotation](Reuse.md).
Buffered and whole-file times were close. With buffering, rotation took
348.29 versus 344.92 µs for sums and 300.34 versus 377.09 µs for GCD.
The residual sum difference is small and does not settle the cause of
the [earlier layout sensitivity](ParseCost.md).

The [layout trial](ReaderLayoutSummary.csv) added 0, 16, 32 or 48 unused
bytes after the last application object. [Symbol addresses](ReaderOffsets.csv)
confirm the parser and host stayed fixed within each build while library
code moved. Across both builds and all four layouts the buffered reader
saved 28.0–29.1% on 1024-bit sums and 2.2–3.5% on 1024-bit GCD. It won
all 96 paired batches. These numbers cover one machine and compiler.
The same-binary and layout trials checked 252 and 288 outputs respectively.

## Streaming and memory

The original Handle already buffers bytes. The new reader amortizes the
cost of calling the Handle over a chunk of decoded characters. One cursor
per session holds the unread suffix, including any later records in that
chunk. Scanning, parsing and draining all use this cursor. The Handle
still decodes UTF-8. With text 2.1.4 the first prototype could repeat a
lone final carriage return indefinitely with universalNewlineMode on
input consisting of 1 followed by CR. The candidate disables automatic
newline translation, consumes CRLF as LF and preserves a lone CR, looking
ahead across a chunk boundary only when needed.

[RTS maximum residency](ReaderMemory.csv) for 1, 8 and 32 MiB streams
of 8 KiB records stayed at 2,319,040 bytes with chunks and 2,316,920
with getChar. The whole-file control grew from 3,357,000 to 35,853,040
bytes. In [standalone rejection trials](ReaderRejected.csv) a single
1, 8 or 32 MiB numeral exceeded a four-byte limit. Buffered maximum
residency stayed at 2,336,736 bytes. The CLI reported line 2, preserved
state and emitted the correct running total on line 3. These measurements
are sampled live Haskell heap, not a bound on process RSS. Cumulative
allocation still grows with bytes consumed.

The existing CLI suite passed on the standalone binaries and both
switchable builds using chunks. [Differential checks](ReaderChecks.py)
matched 159 streams per comparison, including split CRLF, UTF-8 sequences,
malformed input, unterminated lines, limits and rollback. Invalid UTF-8
still causes an IO exception. The tests compare exit status, prior output
and decode failure class because GHC's IO function name and traceback
change. Separate pipe checks required output before EOF and paused between
writes within CRLF and a multibyte character.

## Reproduce

From the repository root on x86-64 Linux with GHC 9.12.4.20261102,
text 2.1.4, GNU binutils and Python 3. Set PYTHON if needed.

~~~sh
READER_CPU=3 bash experiments/run-reader.sh /tmp/reader-results
~~~

The [runner](run-reader.sh) reverses the integration patch in temporary
copies for the original reader and builds at -O1. The optional
CPU setting pins timings. The layout controls depend on GHC's verbose
link format and symbol names. Raw timings and [summary code](Reader.py)
are included next to this report.

[The rotation follow-up](BufferedRotation.md) compares division with the integrated reader in both builds.
