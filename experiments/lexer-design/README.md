# What limits the self-hosted lexer?

The [lexer](../../self-host/README.md) exposed two separate limits.
Constructor order used to exhaust the compiler's proof budget. In the arena,
most instructions on the original prelude run went to checking raw code points. Both
have remedies that keep the existing language and resource limits.

The [follow-up study](../proof-search/README.md) found a regression in
removing coverage during elaboration. The compiler now keeps those
checks available for retry and accepts both token orders. The proof
comparison below reconstructs the previous prover in a temporary copy.

The [current lexer](../../self-host/README.md) validates the whole request
using its exact size, builds classified points while decoding, and uses
the [two-level index](#choosing-an-index). It keeps the ordinary typed
entry for callers that already have text. The scripts reverse
[the integration](lexer.patch) in temporary files and flatten the pinned
data to reproduce the prototypes measured below.

## Constructor order

[Order.surface](Order.surface) reproduces the earlier proof failure without
the lexer. With `Hit` last, checking `count` ran out of cases. Moving
`Hit` first lets the same program pass. The type uses a right-associated
sum. Later alternatives require more tests. The four independent matches
in `count` multiply the number of paths explored during verification.
The extra tests also affect execution. With the prototype, the two
versions produce 3,436 and 1,006 Core tree nodes respectively.

The [seed-order variant](order.patch) puts the lexer's token constructors
in the Haskell order. Its error names the synthetic step used to verify
`Layout.walk`. Inspecting that proof program showed 56 implicit clause
coverage obligations, including 38 for `equalBy`. The matches have
fallbacks, yet the prover explores the alternatives in the recursive
body. When independent verification exceeds the budget, the prover
tries to establish safety using facts from the caller.

The [trial patch](proof.patch) makes two changes.

1. Skip the implicit coverage condition if a clause consists entirely of
   variables and wildcards. This includes the wildcard row emitted for a
   complete typed match. The actual match still selects the first
   applicable clause. This change alone still exhausted the budget.
2. During independent verification, skip symbolic execution of an instance
   with no obligations, unreachable cases or measure decreases anywhere
   in its body. Search both branches and nested assumptions for these
   statements. Still check every callee independently and classify every
   recursive group for termination. If any callee needs caller facts,
   retain the original second pass.

That last condition matters. In [Caller.surface](Caller.surface), `outer`
has no local assertion and calls `unsafe`, which requires proof of
`n < 4`. Both compilers reject the program. A shortcut that ignored
callee requirements on the second pass could accept it.

The trial accepts both token orders at the existing 400,000-statement
budget. The [integrated version](../proof-search/README.md) also limits
work in functions with real proof goals. The [caller facts study](../caller-facts/README.md)
examines calls through several recursive helpers.

## Where arena instructions go

These figures count scheduled arena instructions for one input at zero
state. The first four rows are cumulative probes that return the indicated
intermediate result. They compile separately, so subtraction gives an
estimate of a pass's contribution.

| Last operation | Counter | Tic-tac-toe | Prelude |
| --- | ---: | ---: | ---: |
| Decode and validate | 95,076 | 4,474,124 | 14,451,625 |
| Classify characters | 105,083 | 4,783,703 | 15,400,364 |
| Scan tokens | 123,513 | 5,812,348 | 19,518,906 |
| Apply layout | 127,230 | 6,028,669 | 20,260,440 |
| Encode the reply | 129,030 | 6,126,554 | 20,600,288 |

`readNat` checks every head on the logical right spine. A compressed
numeral still takes one recursive step per unit. The existing
[boundary contract](../../spec.txt) in §8.4 offers a cheaper check.

For a raw tree `x`, its node count is its spine length plus the node
counts of all heads along that spine. The difference is nonnegative
and vanishes exactly when `x` is a numeral. For a request pair, require
the version's spine length to equal one. Then the expected node count is

```text
2 + sum [1 + spine(x) for each element x in the source list]
```

The two nodes are the outer pair and the version. Any nonzero head in
the version or any element makes the host's exact count larger. No
malformed element can cancel another's excess. Also check each decoded
value with `isChar`. The size must cover the entire request, including
shared occurrences. A subfield of a future source bundle cannot reuse
the bundle's size without accounting for the other fields.

| Complete lexer | Counter | Tic-tac-toe | Prelude |
| --- | ---: | ---: | ---: |
| Original decoder | 129,030 | 6,126,554 | 20,600,288 |
| [Size check](Sized.surface) | 44,516 | 2,158,088 | 7,709,683 |
| [Validate while building points](Points.surface) | 39,144 | 1,900,116 | 6,913,261 |
| Build points with [indexed classes](buckets.patch) | 38,725 | 1,894,795 | 6,891,396 |

The last two variants fit tic-tac-toe under the default two million
instructions. The prelude still needs a larger explicit limit.
These counts exclude host work and do not bound arbitrary source files.

## Unicode lookup

The lexer classifies even the contents of comments. Each sample below
is `--` followed by 32 copies of the given character. The counts come
from the arena forecast.

| Character | Original | Build points | Build points with index |
| --- | ---: | ---: | ---: |
| a | 43,522 | 10,489 | 10,162 |
| λ | 524,706 | 217,113 | 28,946 |
| 中 | 7,399,682 | 993,529 | 51,442 |
| 😀 | 42,817,122 | 1,691,225 | 70,610 |

The index stores the total width of each group of 32 consecutive runs.
Lookup checks at most 87 groups and 32 runs instead of walking up to
2,782 runs. It uses the same pinned character data. The cost is a larger
Core tree, from 375,613 to 398,495 nodes. The block size is a trial value.

## Choosing an index

Run `sh experiments/lexer-design/compare.sh` for the follow-up using
the current compiler. Every variant uses the [same size check](Points.surface).
The last two columns count forecast instructions for a comment starting
with `--` and containing 32 identical characters. The file columns count
instructions for the entire step, including layout and the reply.

| Lookup strategy | Core nodes | Counter | Tic-tac-toe | Prelude | λ | 😀 |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| Groups of 32 | 398,495 | 38,725 | 1,894,795 | 6,891,396 | 28,946 | 70,610 |
| [12 groups of 24 per block](two.patch) | 406,455 | 38,704 | 1,894,065 | 6,886,784 | 15,607 | 23,831 |
| [On demand, groups of 32](on-demand.sed) | 423,404 | 39,770 | 2,039,400 | 7,520,212 | 9,488 | 9,872 |
| [Balanced tree with up to 32 runs per leaf](tree.patch) | 838,669 | 46,538 | 1,918,097 | 6,946,786 | 34,210 | 27,938 |

The two-level index adds about 2% to the single-level Core tree.
Each of the 2,782 pinned runs belongs to one group. Group widths and
block widths let lookup skip an entire list with a comparison and
subtraction. At most ten blocks, twelve groups and 24 runs are visited.
This bound counts list entries, not instructions. The parameters are
an empirical choice. Recheck them when changing the Unicode version.

On-demand lookup skips classification inside comments and strings but
can classify the same character again while scanning a token. It puts
tic-tac-toe over the default limit. The balanced tree more than doubles
Core size. For this bootstrap lexer, prefer classifying once per character.
Keep the arena limits explicit for compiler workloads. Even the best
prelude run exceeds the default two million instructions.

The [driver](Compare.hs) checks all four variants against the seed on
the current 163 files, checks 5,566 range endpoints and 1,252 raw
boundary cases per variant, and runs each file benchmark in the arena
at its forecast count. The test includes the exact sizes of shared
occurrences and nonzero old state.

## Extending validation to a bundle

[Bundle.surface](Bundle.surface) tries the shape `(1, [(name, source)])`.
It decodes and returns the files in order. This tests the representation
only. Name resolution and duplicate checks belong to later passes.

Start at two nodes for the request pair and version, after checking the
version spine equals one. Each file adds two nodes for its list cell and
pair. Require the pair to exist. Add one plus the code point's spine
length for every character of both fields, rejecting non-scalars.
Only accept the result if the final sum equals the host's whole-input
count. An empty text contributes zero. Any nonzero head inside a
purported numeral adds a strictly positive discrepancy. Occurrences
of a shared text each contribute their own size, just as in §8.4.

The same driver compares Core and the IR interpreter against a
structural validator on 5,022 inputs. It places every tree through
seven nodes in eight positions, then checks scalar boundaries, repeated
files and empty fields. Future fields need their own contribution to
the sum. An arbitrary raw extension with unknown size would invalidate
this check. Keep scanning downstream of successful validation so a
source diagnostic cannot hide a malformed request.

## Reproduce

Run `sh experiments/lexer-design/run.sh` from the repository root with
GHC and `patch` available. The script builds the compiler twice in a
temporary directory and assembles the experimental modules there.
The initial proof-budget diagnostic is expected.

[Study.hs](Study.hs) checks both orders of `Flag` and verifies that both
compilers reject the unsafe call in `Caller.surface`. It also checks
the diagnostic for each of 35 negative
programs, compares Core IDs for 52 positive programs and the original
lexer, and runs the [lexer oracle](../../self-host/Check.hs) on every
complete variant. It exercises each of the three file benchmarks in
the arena at its forecast instruction count and compares the result with
Core. It checks both ends of every stored Unicode run plus the remaining
suffix. The 1,252 extra boundary cases cover every tree through seven
nodes, both as a request and as an element between two valid characters.
