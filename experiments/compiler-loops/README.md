# Can the arena run the self-hosted compiler?

**Share loop bodies and cache spine lengths.** Sharing made preparation
feasible. The register prototype was the faster interpreter. The C arena
used less memory and already has multiword arithmetic. A [follow-up
experiment](Native.md) used the same arena with native x86-64 code and
beat both interpreters on a full rebuild.

This study at `2fec4c9` changes only temporary copies of the backend.
To reproduce these historical comparisons, copy this study directory
into a checkout of that revision. The current [native compiler](../../docs/compiler.md#native-loop-bodies)
already supports sharing and has different graph and runtime definitions.
The CLI now runs native compiler executables as well as saved Core.
The [stage 1 and stage 2 comparison](StageGap.md) uses the integrated
backend and traces the remaining cost of list matching and pair creation.

## How much code do we need?

Both the arena and x86 backends start by lowering a Core term to
[structured SSA](../../src/Backend/Arena/Graph.hs). The original lowering
opens the body at every loop site. Compiling the saved stage 2 BuildMain
ran out of a 5 GiB GHC heap after 94 seconds while counting operations,
before register scheduling or native code generation.

[The graph patch](graph.patch) gives each distinct loop body one entry
keyed by its Core plan ID. A body receives the state in register zero.
Each caller owns its fuel and continuation. References point into an
acyclic graph, so a call never needs a second active frame for the same
body. This uses the existing pruning, last-use scheduling, root maps and
flat tape generation independently for each body.

The resulting graph had 716 bodies including the entry, 13,975 call
sites and 1,125,214 SSA operations. Recursively summing the size of each
callee at every use gives 45,287,393,797 operations. This is a count of
literal copies of the shared graph. The stock lowering can also eliminate
projections across a loop boundary, so its final size remains unknown.

Reading and identifying the Core file took 2.1 seconds. Lowering brought
the total to 9.6 seconds and preparing and saving the tape to 23.5
seconds, with 811 MiB peak RSS. The tape occupies 45,667,934 bytes.
**Prepare it once per compiler version.** Preparing on every invocation
would consume most of the savings.

## Execution

The [69 measurements](results.csv) use fresh processes pinned to one CPU.
These are median execution seconds over three rounds, reversing order in
round two. The CSV also includes process elapsed time and peak resident
memory. Execution starts after tape loading and input decoding and ends
before serializing the reply. Other tests ran concurrently on this host.

| Runner | Check `step = snd` | Lexer inline | Lexer shared |
| --- | ---: | ---: | ---: |
| Arena | 10.079 | 0.062 | 0.095 |
| Arena with cache | 7.248 | 0.065 | 0.098 |
| Arena with helpers inlined | 4.944 | 0.021 | 0.028 |
| Arena with both changes | 1.879 | 0.023 | 0.030 |
| Register prototype | 1.182 | — | 0.024 |

Every BuildMain run shares loop bodies. We can measure the effect of
sharing on preparation and on the lexer, but the full compiler never
reached execution with inline bodies.

| Request to BuildMain | Arena with both changes | Register prototype |
| --- | ---: | ---: |
| Check with an empty Prelude | 0.003 | 0.002 |
| Check with the shipped library | 1.879 | 1.182 |
| Build CheckedCounter and its predictor | 2.061 | 1.298 |
| Reject bad_cyclic | 1.992 | 1.258 |

For context, a separate CLI run checking the same tiny source with the
saved stage 2 compiler took 33.76 seconds including loading. The prepared
arena process took 1.91 seconds including binary I/O. It still needs
source bundling and a CLI adapter. The empty Prelude control suggests
measuring reuse of verified library work next.

The [runtime patch](runtime.patch) adds a call instruction to the C
dispatcher and visits suspended callers' live registers and fuel during
collection. Both interpreter variants consume the same scheduled bodies.
[Prototype.c](Prototype.c) adapts the temporary register runner's loader
to this format and repacks its opcodes. It retains its own dispatcher,
cached lengths, 128-bit arithmetic, copying collector and register scanning.
The remaining timing difference includes all those choices.

* **Helpers** forces GCC to inline the arena's allocation, word, pair
  and tail helpers. The baseline assembly copies the allocation context
  by value even for common projections. This change keeps the existing
  slow paths and checks. Compiler flags and toolchain can affect the gain.
* **Cache** saves the ordinary prefix length and last pair index in
  one word per pair during allocation. The last pair gives access to the
  terminal numeral, including wide numerals. The trace counted
  1,173,878,104 ordinary pair visits in `spine_of` for the tiny check.
  The study owns the arena's memo array for the entire request. A stream
  session also uses it for node counts and formatting, so reusing this
  patch unchanged there would invalidate the cache.

The small control runs the seed-built [lexer](../../self-host/Main.surface)
on Prelude. Inlining allows the caller to consume a loop result directly.
Sharing materializes the flag and state as a pair, adding work. The
inline version executed 7,733,815 dispatches and the shared version
9,585,555. Keep the existing path for small programs.

## A complete rebuild

Both interpreters ran the same stage 2 compiler on its own frozen source
bundle. Each independently reproduced the saved 104,420,248-byte reply,
including the predictor. The Haskell decoder checked the step identity.
These are single runs on prepared instructions.

| Runner | Execution | Process | Peak RSS |
| --- | ---: | ---: | ---: |
| Arena with both changes | 135.73 s | 136.36 s | 5.64 GiB |
| Register prototype | 82.37 s | 82.68 s | 9.85 GiB |

| Artifact | Canonical ID |
| --- | --- |
| Input and rebuilt step | `12532272d3657b7949172d843ef5c3c326d7065554e1c673860fa050d9ac76ac` |
| Rebuilt standard digits predictor | `e9ddaf2777855c2cfe41e99b8cbeb3d70cb418ec3d0cf0d610437d24c1d1b6a1` |

The arena used 240 million cells and collected 46 times. For small
requests we used 10 million cells and for the lexer one million. A
separate CheckedCounter build exhausted 500,000 cells. One, two and five
million cells succeeded with 400, 126 and 43 collections respectively.
Each successful run returned the same bytes.

## Reproduce

Use x86-64 Linux, Cabal, GHC, GCC, GNU time and patch. We used a Ryzen 9
9950X, GHC 9.12.4.20261102 and GCC 16.2.0 with `-O3`. Use a fresh work
directory and a trusted stage 2 step from the
[self-build](../../self-host/README.md#bundle-checks). Run from the repo root.

```sh
work=$(mktemp -d)
study=experiments/compiler-loops/run.sh
compiler=/path/to/stages/two.core
"$study" "$work" "$compiler" prepare
"$study" "$work" "$compiler" reference
taskset -c 3 "$study" "$work" "$compiler" bench > "$work/results.csv"
"$study" "$work" "$compiler" trace
"$study" "$work" "$compiler" self
```

The optional `inline` command attempts ordinary lowering with a 5 GiB
heap and 120-second timeout. Expect failure on this compiler. The
`reference` command runs the Haskell Core evaluator. Each measured
process must reproduce its entire output, including compiler state,
diagnostics and both build artifacts. The `self` command instead compares
both large replies directly and requires the step to reproduce itself.
Use a compiler built from exactly the source tree being tested.

## Limits and next step

This is a single-request experiment using trusted binary inputs and
native layouts. Its call instruction reuses a placeholder loop's
continuation map. For integration, represent calls explicitly in the
graph and tape, validate the body table, and bound the stack from the
call graph. Make frames session-local. Keep the compiler tape separate
from application tapes until instruction accounting, forecasting and
the checked arena support calls. Test collection in nested calls and
wide arithmetic before exposing this to arbitrary compiler requests.
The checks here establish agreement on these inputs only.
