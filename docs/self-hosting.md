# Self-hosting newlang

The compiler in [self-host](../self-host/README.md) is written in ordinary
`.surface` modules. It can rebuild its [Core step and predictor](#core-self-build)
from source and [emit its own native object](#reproducing-the-native-self-build).
The CLI uses it by default for native compilation of `.surface` files.
The Haskell compiler remains the bootstrap seed and independent reference.

For everyday use, see [CLI examples, request formats and test commands](../self-host/README.md).
For changes to the compiler, start with the [module front end](#the-module-front-end)
and follow the verified program into [Core](#from-verified-calls-to-core)
or [native code](#native-loop-sharing).

## How the CLI gets its compiler

When Cabal builds the CLI, [BundledCompiler](../app/BundledCompiler.hs)
asks the seed to check `self-host/BuildMain.surface` and embeds its
erased program. GHC tracks the compiler and library sources as build
dependencies. The installed CLI needs no compiler files in the working
directory. A broken BuildMain can now prevent the CLI from building.

[CompilerImage](../app/CompilerImage.hs) resolves local names to slots
at build time and evaluates this private image in the CLI process.
In a local trial, running BuildMain in the seed's test interpreter to
compile `step (_, (s,i)) = (i,s)` took about 43 seconds. A prototype
with resolved slots took about 3 seconds on the same request. Both
times exclude loading the compiler. Embedding the erased program also avoids
building a native first stage on every clean build. BuildMain itself
handles the source bundle, verification, machine plan, forecast and
x86-64 emission. The host packages the reply as ELF and links the runtime.

The main cost for users is compilation time and memory. In one local
run on x86-64 Linux, compiling `step (_, (s,i)) = (s,i)` to an object
took 3.27 seconds with the bundled compiler and 0.12 seconds with
`--seed`. GHC reported 482 MiB and 11 MiB of total memory in use,
respectively. These figures describe the compiler process. The generated
program runs independently of GHC.

Use `compile --seed` for the previous native backend or
[`--compiler PATH`](../self-host/README.md#using-the-cli) to choose
a trusted executable or saved Core compiler. A compiler failure ends
the command. The CLI never retries with another compiler. Saved Core
input, Core and assembly listings, `check`, `build` and `stream` keep
their previous defaults.

## What counts as success?

Freeze a source bundle `S` containing the compiler, its libraries and
the language definitions it needs. Fix the entry module, options and
work limits. Run each build in a fresh process with the store disabled.

| Stage | How to produce it |
| --- | --- |
| 0 | Build today's Haskell compiler from a recorded revision. |
| 1 | Compile the compiler sources with stage 0. |
| 2 | Run the stage 1 Core step on `S`. Save the compiler it emits. |
| 3 | Run the stage 2 Core step on the same `S`. Save its output independently. |

For the **first self-build**, stages 2 and 3 must have the same canonical step
ID. Both must also compile other programs correctly and reject bad ones.
Change a compiler diagnostic in `S`, rebuild with stage 2 and exercise
the changed diagnostic. This checks that the source actually drives the
build. Stage 1 may differ because the seed can lower the same program
differently.

For **build parity**, repeat with the full checked prelude and both emitted
artifacts. Compare the stage 2 and 3 step IDs, predictor IDs, model and
schema. [Core.Content](../src/Core/Content.hs) ignores printer names and
temporary node numbers. [Core.Report](../src/Core/Report.hs) carries the
metadata separately. A stable compiler can still miscompile programs, so
keep the independent tests below.

The host can read files, supply exact boundary sizes, run Core, validate
the output format and write files. All decisions about source meaning,
acceptance and emitted terms belong in newlang. Once testing a self-build,
disable any Haskell fallback for those decisions. Native code generation,
the arena, terminal UI, bindings, proof-directed plan search, certification
and cache reuse can stay separate. A future distribution could ship the
compiler Core and a runner to avoid building the Haskell seed on every
installation.

## Core self-build

With seed `b6c430d`, the [bundle driver](../self-host/README.md#building-a-source-bundle)
protocol and entry `BuildMain`, snapshot `f13c1eb` contained 81 compiler
modules and the shipped library, including the full checked Prelude.
Stages 2 and 3 returned identical 906,072-record replies. Both printed
files were byte-identical across stages and retained the following
canonical IDs after parsing.

| Artifact | Canonical ID |
| --- | --- |
| Stage 1 step | `bd1db3bdd22df950d1a58ebe0e4d7621de6b1b0a946a9fef6bccec8655a2dd4d` |
| Stage 2 and 3 step | `9c64676955c2acec94da0f973fd5f9e652f0cd71645a296a81f3962ccdaafbe8` |
| Stage 2 and 3 predictor, digits standard | `f1d9c3fe024e7e22dc32772c7970ce80cd1d44d4dcdc89b4a421db2ada959007` |

The full builds ran in fresh processes with the store disabled. For
speed, a temporary runner translated the Core execution plan to register
instructions and ran them in C. It shared loop bodies, cached spine
lengths and checked for overflow in its 128-bit arithmetic. It received
only Core and the input value. All source checks, recursion lowering
and cost generation ran in the compiled step. The checked-in
`build-test --rebuild` uses the slower Haskell Core evaluator.

The later [shared loop experiment](../experiments/compiler-loops/README.md)
runs a saved compiler through the register interpreter, a variant of the
C arena and an [experimental x86-64 build](../experiments/compiler-loops/Native.md).
All three reproduced the same full reply when rebuilding the compiler.
The native prototype was fastest once prepared. The [integrated
backend](#native-loop-sharing) uses the ordinary runtime and instruction
limits. The CLI runs executable compilers directly. A saved `.core`
compiler runs in the Haskell Core evaluator.

The Haskell evaluator ran the saved stage 2 and stage 3 compilers on
factorial and an invalid loop. Both emitted steps computed 5! = 120
and both compilers rejected the loop with diagnostic 90. Changing 90
to 190 in [Ranks](../self-host/Ranks.surface) and rebuilding with stage 2
changed the reported number to 190. Stages 1 and 2 also produced
identical replies for all 41 runnable surface examples. The emitted
steps matched the seed on eight boundaries each, including resumed
state. The [predictor](#predicting-the-emitted-step) matched measured
time and inherited storage plus cumulative allocation on all 328 runs.

This establishes a fixed point for this source bundle. Acceptance,
diagnostics, plan quality and resource bounds can still differ from
the Haskell compiler.

### Generating machine code in newlang

For `compile App.surface`, [Machine](../self-host/Machine.surface)
lowers the verified program directly to a [native plan](../self-host/MachineCode.surface).
The same transfer that feeds a bounded iteration in Core becomes a jump
or a return in [x86-64](../self-host/X86.surface). This removes the rank
computation, fuel counter, size metadata and continue flag. The termination
checks, including the common bound on nested resets, still apply.

The native path follows projections through known pairs before the
backward liveness pass. This lets it drop the boundary tuple when
`step` immediately destructures it. A pair that escapes still gets built.

The step and all recursive groups keep their parameters in fixed frame
slots. A call from another function still passes an argument list, which
the callee unpacks once. A transfer within the group updates the slots in
parallel. The emitter skips unchanged slots and assigns up to four
remaining moves to RAX, RCX, RDX and R8. All reads precede all writes,
so argument permutations require no special handling. Larger transfers
and operands that can call helpers use temporary frame slots visible to
the collector. No value held only in a temporary register crosses a call.

Mutual entry points share one body. The frame reserves enough argument
slots for the widest member and clears any unused ones on a jump.
Multiple labels require a dispatch tag. A group that can suspend also
has a stack slot. A single-label loop needs neither.

At each suspension the [backward pass](../self-host/RuntimeBlock.surface)
already knows which registers the suffix reads. Remove the result
register and save the remainder in register order. A branch with a
shared suffix saves it once before entering either arm. The stack
holds the resume tag, those fields and the previous stack in a single
spine. The resume block knows how many fields to pop into local slots.
For example, `length` only needs the returned count to add one. Its
sole resume tag is zero. Thousands of pending additions therefore fit
in one immediate numeral. See the [liveness argument](../proofs/native-recursion.md#fixed-frames-and-parallel-assignment).

Walking the plan's
definitions backwards from the entry discards unreachable code and
gives every caller a smaller index than its callees. Two references to
one recursive group therefore share its loop without rediscovering
sharing in a Core tree.

The [emitter](../self-host/X86.surface) uses RAX for expression results.
It records frame reads, writes, helper calls and control flow in a tree
of fragments with known byte lengths. A second liveness pass walks this
tree backwards. It computes which slots the caller still needs when a
helper can collect. The two arms of a branch have separate root sets.
Their union determines what must survive the predicate.

When flattening the tree, the emitter keeps the group parameters in
place and reuses dead local slots. A local takes its slot after its
right-hand side finishes, so the last use of the previous value can
occur in that expression. Temporary operands go above the surviving
values. The same layout determines frame offsets and bits in the
collector's root maps. Calls with identical maps in one function share
a site number. All offsets and site numbers have fixed widths, so this
pass preserves the branch distances computed earlier.

The [host adapter](../self-host/NativeReply.hs) decodes the
[reply](../self-host/README.md#bundle-protocol), expands each mask to
the frame width and uses the same ELF writer and C runtime as the built-in
backend. The emitter places simple operands directly in argument
registers. Allocation is local to an operation or a transfer. There is
no global register allocator.

[NativeCost](../self-host/NativeCost.surface) translates that same plan
into an executable recurrence for the [native meter and cell bounds](execution.md#forecasting-a-native-step).
See the [termination and accounting argument](../proofs/native-recursion.md)
for its invariants and limitations. To pick up changes to BuildMain,
rebuild the CLI and recompile the application. Recalculate native
budgets for the new executable. Source programs, saved Core artifacts
and the digits predictor format require no migration.

The following measurements compare the self-hosted compiler sources
at `6f9d830` and the direct lowering, both built with the new compiler.
The executables ran on a Ryzen 9 9950X with the same runtime and 65,536
arena cells. Each run started a fresh process at state zero and passed
the repeated input through pipes, checking every output. Times include
startup, parsing and formatting. After one warmup per executable, the
order alternated for seven paired runs. The table gives median elapsed
times for those streams. Other tests ran concurrently.

| Example | Record | Records | Previous | Direct |
| --- | --- | ---: | ---: | ---: |
| SumList | List of 1,000 ones | 2,000 | 223 ms | 163 ms |
| Length | List of 1,000 ones | 1,500 | 380 ms | 296 ms |
| Gcd | `(10946,6765)` | 80,000 | 223 ms | 151 ms |

A second experiment used the same streams and machine. It compared the
initial direct backend, fixed slots alone and the combination of fixed
slots, parallel register moves and projection forwarding. These are
medians of nine runs after one warmup, rotating the order of the three
executables. Compare columns within this run since other tests were
running during both experiments.

| Example | Initial direct | Fixed slots alone | Fixed slots, register moves and forwarding |
| --- | ---: | ---: | ---: |
| SumList | 174.8 ms | 75.4 ms | 74.6 ms |
| Length | 299.0 ms | 295.5 ms | 298.4 ms |
| Gcd | 165.9 ms | 78.2 ms | 72.3 ms |

Most of the improvement came from eliminating the argument list at
each tail call. An earlier experiment cached two slots in R14 and R15
across calls. It still had to maintain frame copies for collection,
and all three medians were within 2% of slots alone. We dropped that
version. Length saves a continuation on every call and saw little change.
The [dispatch measurements](../proofs/native-recursion.md#where-termination-comes-from)
show why the instruction meter alone is a poor predictor of elapsed time.

To isolate the remaining cost, we compared `5e8517c`, saving only live
registers in its existing environment representation, and giving every
label fixed slots with the compact continuation stack. The same three
streams ran in rotating order for nine measured runs after a warmup.
Other tests ran concurrently. Times are medians. Fresh cells count
allocations during one dispatch from state zero without collection.

| Example | Previous | Live captures alone | Fixed slots and compact stack | Fresh cells in the three versions |
| --- | ---: | ---: | ---: | ---: |
| Length | 295.2 ms | 254.4 ms | 99.7 ms | 11,003 / 9,002 / 1 |
| SumList | 75.0 ms | 75.1 ms | 74.6 ms | 1 / 1 / 1 |
| Gcd | 70.1 ms | 71.5 ms | 71.9 ms | 21 / 21 / 21 |

The simpler change still rebuilt the machine state on every call and
return. On `Length` the final change eliminated those allocations while
all three versions charged 2,003 instruction debits. The split recursion
fixture `spread 100` needs captured fields. It went from 2,579 to 2,183
to 596 fresh cells. Its meter fell from 1,191 to 399 debits when the
shorter captures eliminated long environment reads.

### Active frame size and collection

In the [two-list regression](../self-host/BuildCheck.hs), only the head of
the first list is needed while building the second. At input 64, tracing
every slot below the current depth required 131 arena cells. Tracing the
live slots let the same program finish in 65 cells. The forecast still
covers all fresh allocations without relying on collection.

When both versions had enough space, their elapsed times were within
1% of each other. For 2,000 records of input 1,000, the medians were
71.1 ms and 70.7 ms at 2,050 cells, and 70.4 ms and 70.7 ms at 65,536
cells. Each pair ran in alternating order for nine measured runs after
a warmup. Times include process startup and I/O.

Giving each call a live bitmap alone increased the compiler's root
tables from 23.8 MB to 27.4 MB in an initial experiment. A single local
at a high index made every bitmap in its function wide. Reusing slots
addressed this problem. The following comparison uses identical BuildMain
sources for both builds. Bitmap bytes count the rows used by the runtime,
excluding alignment and placeholders for empty tables.

| BuildMain | Prefix maps | Live maps and slot reuse |
| --- | ---: | ---: |
| Entry frame slots | 11,962 | 38 |
| Sum of frame slots | 71,722 | 8,586 |
| Bitmap bytes | 23,727,891 | 76,868 |
| Instruction bytes | 22,512,376 | 22,512,376 |
| Executable bytes | 46,402,552 | 22,752,248 |

The analysis costs compiler time. Single local builds of these sources
took 30.8 s with the previous emitter and 46.9 s with the new one,
including the CLI and linker. Concurrent work varied between runs.

For `x == 0`, `0 == x` and `0 < x` with a literal zero, the native
emitter tests the entire value with `TEST`, then produces a Boolean
with `SETcc` and `MOVZX`. Only zero has an empty right spine. An
ordinary pair and a wide numeral always have nonzero representations.
This keeps a list match constant time even when the program tests each
successive tail. The [stage comparison](../experiments/compiler-loops/StageGap.md)
includes a small reproducer. Rebuild BuildMain to generate the new code,
then recompile applications to pick it up. The runtime ABI, emitted
Core and predictor rules are unchanged.

The first emitter generated eight functions and 15,204 bytes for the counter.
Packing up to seven bytes into each numeral cut the experimental
binary reply from 245 KiB to 67 KiB with a byte-identical ELF object.
The seed-built compiler and a compiler rebuilt by the previous
self-hosted compiler also produced identical counter objects.

Two costs showed up while bootstrapping the emitter. The seed used to
extend every visible projection at every binding. Recording the depth
of each binder lets the seed share paths to the same relative slot.
This reduced memory, but the first import into the Core graph could
still revisit entire subgraphs when the next caller was more than a
cache window away. Keeping the full stable-name hash during import
let the seed finish. Names are checked for equality and structural
interning still determines the graph. The table can grow with the
number of input objects during an import. For the packed emitter a
seed build with `+RTS -A512m` took 74 seconds and 6.2 GiB peak RSS.

#### Initial native self-build experiment

The previous self-hosted compiler built a Core step containing the
emitter. The optimizing backend compiled that step to speed up the
experiment. Running it on its own sources with request 4 produced
1,529 native functions. A temporary binary reader decoded one function
at a time using the host adapter. The ELF writer and C linker then
produced a standalone BuildMain accepting source bundles.

The initial `traverseMaybe` kept assembly temporaries in saved
environments while compiling later functions. A full collection still
found 1.3 billion live cells. Visiting functions in reverse order with
a tail call lets the compiler prepend completed rows and discard those
temporaries. The whole run then fit in 1.1 billion cells. Both runs
used a temporary runtime with cached spine lengths and periodic full
collections between collections of new allocations.

| Emission traversal | Arena capacity | Code generation | Peak RSS |
| --- | ---: | ---: | ---: |
| Suspended calls | 1.7 billion cells | 222 s | 39.7 GiB |
| Tail calls | 1.1 billion cells | 180 s | 25.8 GiB |

The arena capacity determines much of the peak RSS. The measurements
exclude ELF packaging and linking.

Both native compilers ran the same CheckedCounter request with the
stock C runtime and a 30 million cell arena. The entire replies matched
byte for byte, including the machine code and external relocations.
These single runs show the remaining performance gap.

| Backend that compiled BuildMain | BuildMain text section | Compile CheckedCounter |
| --- | ---: | ---: |
| Built-in optimizing Core backend | 75,707,284 bytes | 2.17 s |
| Self-hosted machine emitter | 248,934,658 bytes | 31.29 s |

#### Keeping local bindings in the native frame

The first compiler called `nl_x86_tail` 1.32 billion times for that
request. Ordinary pairs accounted for 98% of those calls. Reading their
children directly, using one subtraction to drop a prefix and passing
primitive operands separately roughly halved runtime. The compiler
still allocated a list cell for each binding and walked that list
again for each read.

[MachineCode](../self-host/MachineCode.surface) now represents bindings,
reads and natural literals explicitly. [Assemble](../self-host/Assemble.surface)
expands them to the original Core operations for both the step and its
predictor. Rebuilding the earlier compiler's frozen sources reproduced
the entire 106,618,024-byte binary reply byte for byte.

The native emitter keeps the incoming environment in RAX and new
bindings in the frame. It rebuilds the list only when the program
needs the environment as a value, for example to save a continuation.
Constants and local reads can go straight into argument registers.
Only two computed operands require saving the first result while
evaluating the second. The existing prefix bitmaps cover these slots
at every allocation.

All versions ran the same CheckedCounter request with the bundled
library, a 30 million cell arena and the stock C runtime. Each compiler
includes its own emitter source. Times include reading the request and
writing the reply. Sizes count only the ELF text section. The first
and last rows give medians of three runs. Intermediate measurements
are single runs.

| BuildMain version | BuildMain bytes | CheckedCounter bytes | Elapsed |
| --- | ---: | ---: | ---: |
| Initial emitter | 248,934,658 | 15,204 | 32.73 s |
| Direct projections and primitive arguments | 249,239,661 | 16,631 | 15.07 s |
| Frame locals and immediate literals | 80,133,231 | 11,215 | 9.57 s |
| One argument directly in its register | 61,815,355 | 10,046 | 9.41 s |
| Both arguments eligible, checked projection count | 61,916,257 | 10,034 | 9.89 s |

The register change mainly saved code space. In instrumented runs,
arena allocations fell from 597 million to 300 million cells, including
input. The final version still made 29 million calls to `nl_x86_tail`
and 128 million calls to shared functions. The optimizing Core backend
compiled the final compiler step to 83,343,497 bytes and ran it in a
median of 2.25 s. Both builds returned identical native replies.

#### Native values and recursion fuel

The following measurements describe the earlier fuel-based emitter.

Nine helpers accounted for 124 million of the 128 million calls.
They handled pairs, projections and arithmetic on registers containing
a value and its size information. Almost all those operations could
use the value directly. Only an entry that derives fuel from a tree
size needs to know the node count.

[MachineCode](../self-host/MachineCode.surface) now has two register
layouts. Core keeps the size companions and charges their operations in
the predictor. Native code keeps just the value. Both use the same
verified ranks, call bounds and continuation labels. At a structural
entry the [arena](../runtime/c/newlang_arena.c) computes the exact
expanded count. It caches a shared child's count and adds it for
each incoming edge. Collection clears those counts before reusing
cells. If a wide count needs more space, the runtime protects the
argument and suspended callers, collects, then retries once.

The first run with plain registers still allocated 22 million cells
in the numeral test alone. Checking a source bundle examines every
character. The arena stores every zero spine as an immediate or a
wide numeral, so `withNat` can inspect the tag in constant time.
This also handles a wide numeral and a pair whose first child is zero
but whose tail contains a nonzero child.

The machine now keeps the distinction between returning a value
and transferring control until the whole group is known. A single
returning block needs no loop. A single recursive entry contains its
own loop. Multiple entries in a mutual group still call one shared
loop body. Rebuilding the previous compiler sources reproduced the
entire 111,576,664-byte Core and predictor reply byte for byte.

These medians cover three runs pinned to one CPU per version. Each
build compiled CheckedCounter and the shipped library with the stock
runtime and a 30 million cell arena. The allocation and call counts
come from separate instrumented runs. Each version includes its own
emitter source.

| BuildMain version | Code bytes | Shared calls | Cells allocated | Elapsed |
| --- | ---: | ---: | ---: | ---: |
| Size companions | 61,916,257 | 127,544,654 | 300,365,464 | 9.85 s |
| Plain registers | 35,425,292 | 6,598,706 | 86,319,116 | 3.43 s |
| Plain registers, tag test and simpler dispatch | 35,502,467 | 4,742,684 | 64,222,775 | 3.01 s |

The optimizing Core backend compiled the same final step to 84,876,503
bytes. It took 2.20 s to produce the same CheckedCounter reply, including
all 2,394 bytes of machine code. The initial native emitter used 15,204
bytes for that program.

With 30 million cells, using the existing memo table during execution
increased peak RSS from 519 to 695 MiB. A smaller arena worked well
for this request. Single runs with three million and one million cells
took 2.91 s and 2.99 s at 92 MiB and 44 MiB respectively. Both replies
matched the larger run.

#### Reproducing the native self-build

With direct zero tests, BuildMain reproduced its own object byte for
byte. It had 765 functions and 34,889,153 instruction bytes. Its SHA-256
was `4f4320d36af0985ffe064ea037c586b68c6c4bde6ccaf4c74a7f2ec757e59ba9`.
One self-build through the CLI took 106 s including ELF packaging, with
the stock runtime at `-O2` and 240 million cells. The updated compiler
passed all 41 native examples. These measurements include the new
emitter source in the input bundle.

BuildMain also reached a native fixed point before the direct zero
tests. The compiler built by the optimizing Core backend and the one
built by the newlang emitter returned identical 178,505,208-byte
replies on their own sources.
The ELF objects matched byte for byte, with 765 functions and
35,502,467 bytes of instructions. The generated object's SHA-256 was
`ece1519497595bdcf716df0bb0b0f84cfd1b9ae4b9c717ae21b1a056b55a0f38`.

The stock runtime sufficed for both builds. These are single runs,
excluding ELF packaging and linking. The two stock runs overlapped,
so their small timing difference does not establish a speed advantage.
The previous self-hosted emitter with size companions took 438.67 s
to rebuild its own sources using the experimental runtime.

| Runtime | Cell capacity | Optimizing backend | Self-hosted emitter |
| --- | ---: | ---: | ---: |
| Stock | 240 million | 160.90 s | 155.79 s |
| Experimental spine cache | 790 million | 40.46 s | 100.47 s |

On x86-64 Linux you can reproduce the object comparison from source
using just the CLI. The first command builds the compiler with the seed.
The second lets that compiler emit its own machine code.

```sh
work=$(mktemp -d)
src=self-host/BuildMain.surface
newlang compile "$src" --seed -o "$work/start" +RTS -A384m -M23G -K1G
newlang compile "$src" --compiler "$work/start" --compiler-cells 240000000 \
  -o "$work/BuildMain" +RTS -A128m -M4G -K1G
for compiler in start BuildMain
do
  newlang compile "$src" --compiler "$work/$compiler" --compiler-cells 240000000 \
    --emit obj --name nl_main -o "$work/$compiler.o" +RTS -A128m -M4G -K1G
done
cmp "$work/start.o" "$work/BuildMain.o"
newlang compile "$src" -o "$work/default" +RTS -A64m -M14G -K1G
cmp "$work/default" "$work/BuildMain"
cabal test build-test --test-options="--native-examples $work/BuildMain"
```

The seed build can require over 20 GiB. The compiler arena size in these
commands applies to compiling BuildMain itself. Small applications usually
fit the CLI default. Compare objects with the same exported name to keep
linker metadata out of the comparison.

With fixed frames and projection forwarding, the bundled, seed-built
and self-built compilers produced identical executables with 787
functions and 27,042,215 instruction bytes. With compact continuations
the compiler reproduced its executable with 796 functions and
22,621,264 instruction bytes. With live root maps and slot reuse it
reproduced its executable with 803 functions and 22,512,376 instruction
bytes.

With the new emitter and `+RTS -A384m -M23G -K1G`, a seed build took
318 s and peaked at 21 GiB. The resulting 249 MiB executable rebuilt
BuildMain in 38 s including linking. If you already
have a trusted stage 2 step from the [Core rebuild](../self-host/README.md#bundle-checks),
you can also create `start` with
`newlang compile "$stages/two.core" -o "$work/start" +RTS -M7G -A128m`.

The CLI sends one text request to each standalone executable. Before
direct zero tests, the two starting compilers emitted identical 58 MiB
executables. The seed build took 417 s and peaked at 19 GiB. In two
local runs its output took 0.50 and 0.57 s to build CheckedCounter with
`--model digits`. The self-hosted executable took 3.01 s. Both emitted
the same step and predictor as the saved Core compiler, which took
33.41 s in the reference evaluator.
The [stage comparison](../experiments/compiler-loops/StageGap.md)
traces the difference to repeated list length comparisons and the cost
of constructing pairs through runtime helpers.

That earlier self-hosted executable took 183 s on its own sources
through the CLI including ELF packaging, with peak RSS of 5.7 GiB. The object
matched the binary experiment above. For executable comparisons use the
same C dialect, link order and input object name. The CLI uses C99 and
the linker records `prog.o` in the symbol table.

In a replay of the same 116 MB reply, collecting stdout as a string
took 31 s and 10.2 GiB peak RSS through ELF packaging. Keeping stdout
as bytes saved about 2 GiB, but the parser still retained the digits of
every deferred number. Forcing each element before parsing the next
reduced the replay to 12 s and 2.0 GiB with identical object bytes.
These measurements exclude running the compiler.

To compare the complete binary replies as well, use the experiment below.

```sh
work=$(mktemp -d)
cabal run newlang -- compile "$stages/two.core" --emit obj --name nl_main \
  -o "$work/start.o" +RTS -M7G -A128m
study=experiments/compiler-loops/self-build.sh
"$study" "$work/native" "$work/start.o"
"$study" "$work/native"
cabal test build-test --test-options="--native-examples $work/native/BuildMain"
```

The [script](../experiments/compiler-loops/self-build.sh) freezes one
request with all compiler sources and the library. Its first invocation
runs the optimized compiler on that request. The second runs the
resulting native compiler on the same bytes, then compares the complete
binary replies and the ELF objects. The stock runs used 3.9 and 5.6 GiB
peak RSS respectively. The [adapter](../experiments/compiler-loops/SelfBuild.hs)
decodes one function at a time and uses the same ELF writer as the CLI.

To reproduce the experimental runs, set `CACHE_SPINES=1` for both script
invocations in a fresh work directory. Only the binary driver uses the
patched runtime, with cached spine lengths and periodic full collections.
The driver uses the memo table for cached spines until node counting
claims an entry. The next collection then clears both caches. Allow
about 19 GiB of resident memory for the 790 million cell arena.

The standalone `BuildMain` and the programs it produces use the stock
runtime. Running it on all 41 examples and linking each reply gave the
same 287 successive outputs as the seed, seven per example from state 2.

### Native loop sharing

On x86-64 Linux, compile a saved stage 2 BuildMain step directly with
the [native backend](compiler.md#native-loop-bodies).

```sh
cabal run newlang -- compile "$stages/two.core" -o "$work/build-main" +RTS -M3G -A64m
```

The result is a standalone step accepting encoded bundle requests.
Source discovery and bundling still belong to the host. For a C host,
use `--emit obj --name build_main` and link the single object with
`runtime/c/newlang_arena.c`.

For the [experiment's stage 2 compiler](../experiments/compiler-loops/README.md),
the original native backend exhausted a 5 GiB GHC heap in 91 seconds.
Sharing only repeated bodies worked, but inlining private loops produced
one 28.6 MB function. Keeping large private bodies separate reduced
compiler memory and code size. These are individual object builds on a
Ryzen 9 9950X with a 64 MiB nursery.

| Policy | Separate bodies | Machine code | Elapsed | Peak RSS |
| --- | ---: | ---: | ---: | ---: |
| Repeated only | 328 | 75,496,880 bytes | 58.4 s | 5.12 GiB |
| Repeated or over 1,024 local SSA definitions | 371 | 73,380,306 bytes | 53.7 s | 2.37 GiB |

The executable took 53.1 seconds to build and accepted two consecutive
checks. A C host using the object reproduced the reference outputs for
the empty Prelude, normal check, CheckedCounter build and rejection of
`bad_cyclic`. With the standard runtime, both policies hit the 480-second
timeout when rebuilding the compiler itself.

Adding the experimental lazy spine cache to a temporary copy of the
runtime let the same machine code rebuild the compiler in 51.2 seconds.
A second run with the annotated boundary reproduced both interpreters'
entire 104,420,248-byte reply, including the predictor. Summing the
lengths returned by `spine_of` gives the number of ordinary pairs the
uncached helper would visit, about 1.17 billion for the check and
1.23 trillion for the rebuild. The standard runtime still needs a
cache that can coexist with node counting and output formatting.

### Where the compiler spends its time

Even checking `step = snd` checks the shipped Prelude. A profile of the
first-order compiler at `55f6674` showed that choosing variables for
linear elimination repeatedly scanned the same constraints. Each
occurrence of a variable triggered two scans, and each comparison
rescored the current winner. [Linear](../self-host/Linear.surface)
now counts positive and negative coefficients in one pass over the
sparse rows. The projected size is `(positive + 1) * negative` because
every variable also has the lower bound zero. Scoring in the original
row order preserves the first minimum. The order matters when one
choice reaches the 512-row limit and another exposes a contradiction.

Two other costs grew with the size of the compiler being checked.
[Descent](../self-host/Descent.surface) searched a list of earlier
registers for each structural fact. A persistent map indexes those
facts by register and lets both arms share the incoming facts.
[Work](../self-host/Work.surface) uses a numeral's existing spine for
passes that consume one token per step. The passes keep the same
limits and no longer construct a list by counting down to zero.

We also tried comparing names by length before comparing characters.
This reduced the number of character comparisons, but saved only a few
seconds on a minute-long first-order check and changed the order of
names in exported interfaces. We kept lexicographic order.

We ran the saved compiler from `55f6674` and its optimized successor
on identical bundles, including the compiler source from that commit.
The temporary register runner above counted instructions executed
while **building** each program, including its digits predictor.

| Input | Before | After | Reduction |
| --- | ---: | ---: | ---: |
| Factorial with an empty Prelude | 43,264,512 | 36,839,701 | 14.9% |
| Change | 1,592,325,833 | 856,628,659 | 46.2% |
| Gcd | 1,405,209,469 | 777,082,871 | 44.7% |
| BuildMain | 47,709,863,791 | 31,552,255,699 | 33.9% |

The complete replies matched byte for byte on these inputs and on
the 479 typed cases, 91 source fixtures and 41 examples. Rebuilding
the optimized compiler with itself reproduced all 1,065,674 records.

For a CLI comparison, put `step = snd` in the only source file in a
fresh directory. Run the same executable with each saved compiler
and repeat in reverse order.

```sh
dir=$(mktemp -d)
echo 'step = snd' > "$dir/Test.surface"
for compiler in "$after" "$before" "$before" "$after"
do
  time newlang check "$dir/Test.surface" --compiler "$compiler" +RTS -A64m -s
done
```

With all four runs pinned to the same CPU while tests ran, elapsed
time fell from 52.8–53.3 seconds to 37.0–40.1 seconds. The Haskell
runner allocated 74.3 GB per check, down from 109.2 GB. Maximum
residency rose from 493 MB to 529 MB. The timings include loading
the saved compiler and depend on machine load.

### Should the compiler intern names?

The [name interning experiment](../experiments/name-interning/README.md)
found that specialization spent much of its comparison work rediscovering
the defining module and binding of a function. The prototype that
carried those references in closures saved 7.8% of the instructions
in a full compiler build. Replacing spellings in specialization keys with
numeric IDs saved a further 0.7% relative to that version. Indexing
global functions by number saved another 0.7% on the compiler but
increased the work on three smaller builds. We kept direct references
and retained text keys, public names and dependency traversal order.
Reusing the inferred type as well brought the saving to 8.2% on the
same compiler bundle, from 31.55 to 28.96 billion instructions.

[Link](../self-host/Link.surface) shares one `ModuleInfo` per source
module. It holds the name, private scope and requirements indexed by
expression occurrence. Each target pairs that module with a definition,
including its inferred type and whether it belongs to a recursive group.
Proof requests carry the same module information. In particular, an
imported callback uses its own private helpers and argument refinements
even when the caller defines helpers with the same names.

Two decisions still depend on when the reference is used. A proof can
give a function a different interpretation, so `resolveName` checks for
a model before capturing the definition. And [generated layer
operations](../self-host/Generated.surface) can mention
`Prelude.deriveMap` before linking finishes. That reference resolves
on application. Its qualified name gives it the same specialization
key before and after resolution.

## The module front end

[FrontMain.surface](../self-host/FrontMain.surface) implements the path
from a [source bundle](../self-host/README.md#bundle-protocol) to
verified first-order code. It shares the lexer and expression parser
with the single-file bootstrap. It has its own module, inference,
specialization and verification passes. [BuildMain](../self-host/BuildMain.surface)
takes the same verified program through [Core emission](#from-verified-calls-to-core)
or [native lowering](#native-loop-sharing).

| Boundary | What the next pass can rely on |
| --- | --- |
| [Bundle](../self-host/Bundle.surface) | Located declarations in dependency order. The implicit Prelude is a source module. Siblings, library files and the entry have distinct roles. |
| [Bindings](../self-host/Bindings.surface) and [Index](../self-host/Index.surface) | Grouped clauses, lexical dependencies and a separate identity for each expression occurrence. A refinement attaches to an occurrence even when other uses have the same source position. |
| [CheckModules](../self-host/CheckModules.surface) | Public and private scopes, generalized types, data descriptions, checked method signatures, expanded implementation laws and outstanding proof obligations. Bindings retain declaration order and the dependency groups used for inference. |
| [Link](../self-host/Link.surface) and [ProofRoots](../self-host/ProofRoots.surface) | Resolved targets and an ordered list of independent proof requests per module. Each request identifies a binding, its inferred type and the reason for the check. |
| [Specialize](../self-host/Specialize.surface) | Static applications resolved to operations. A recursive closure is keyed by its code and capture layout. Its runtime fields become distinct parameters. A work list visits each new instance. |
| [IR](../self-host/IR.surface) | First-order registers, calls and branches. Assertions, assumptions, measures and impossible matches still inhabit the exact control flow that reaches them. |
| [Promises](../self-host/Promises.surface) and [Verify](../self-host/Verify.surface) | Independent declaration checks and a consistent order for each recursive group. The opaque `Certified` value binds the accepted specialization to its orders, including calls inside proof-only expressions. |
| [Output](../self-host/Output.surface) | A prefix stream with distinct registers and literals, a return for each block and the chosen rank information for each instance. |

### Independent proofs

Inference records requirements at expression occurrences. A proof request
chooses a declaration to check on arbitrary inputs. Many occurrence
requirements can be discharged in the same proof, and a helper without
its own request can still be checked through its callers.

The module checker records the origin of Boolean laws, client equations,
provider equations and method bodies while it has the source declarations.
After linking, `ProofRoots` selects the other requests from signatures,
headers, strict constants and nullary cycles. A declaration needs just
one request. A signed recursive function gets a signature check. An
ordinary recursive helper gets checked through its callers. A nullary
cycle still needs checking on entry to the store. The driver checks the
specialized `step` separately.

[FrontCheck](../self-host/FrontCheck.hs) inspects the requests before
running the prover. Neither the unused division nor the version wrapped
in a `let` from the design review generates a request. Both still have
an obligation on the divisor when called.

Strict initialization and invocation can require different arguments.
Checking `bad = const id (10 % 0)` must evaluate the division even though
the result is a function. Checking `bad = \n -> 10 % 0` must stop after
creating the closure. Using the inferred arrow type to skip both missed
the first error. Applying the result to an arbitrary input would reject
the second. `CheckConstant` evaluates the right side with no arguments.
Cycles and explicit promises keep their independent checks.

When introducing this pass after `8fc08d0`, we replayed 453 typed
requests, 91 source fixtures and 41 example builds with the rebuilt
compiler. All 585 replies matched the saved replies byte for byte. The
previous self-hosted compiler built the new sources, then the resulting
compiler rebuilt those same sources. The two 1,049,272-record replies
were identical, including both the step and the predictor.

After dropping the independent request for ordinary recursive functions,
579 of those 585 replies stayed identical. Five invalid programs still
failed, with the recursion error reported from a different proof. Only
the unused `Loop` library changed from rejection to acceptance. The new
[client tests](../test/cli/Typed.hs) import that same library, pass the
function to a callback consumer that ignores it, or invoke it. Only the
invocation needs a termination proof.

The expanded comparison matched all 461 typed cases, including 273
rejections, 115 successful checks and 73 streams. The outputs and next
states agreed on all 905 steps. For unchanged input bundles we reused
replies from the preceding replay. Starting from the updated seed and
starting from the previous self-hosted compiler gave the same 1,049,257
records for the self-build. Rebuilding again reproduced both artifacts
byte for byte.

The seed used to discover the measure for [GCD](../examples/surface/Gcd.surface)
as a side effect of proving its declaration. Removing that proof exposed
the dependency. [Descent](../src/Surface/Descent.hs) now tries measures
on the specialized instance. Trying every runtime parameter also accepted
four list traversals outside the structural descent rules. Type erasure
had lost the distinction between a list and a natural number. The type
checker now records eligible argument positions, and specialization maps
those positions to parameters after expanding callback captures.

Each retry must keep its own mapping. One [seed test](../test/Main.hs)
combines GCD with a recursive callback passed to `foldl` on `[()]`.
The seed needs to unfold the fold and infer GCD's measure in the same
program. Self-host now accepts the combination too. If descent fails,
it can [expand a short, known traversal](../experiments/recursive-callbacks/README.md#self-hosted-compiler)
while the callback still refers to the caller's tail. It verifies the
resulting program from scratch. A singleton fold produces the same step
and predictor as direct recursion.

### Keeping inferred requirements at their uses

The next comparison covered 479 typed cases. Both compilers agreed on
284 rejections, 122 successful checks and 73 streams, including the
output and next state on all 905 steps. Of the 461 existing cases, only
`Impossible`, `PrivateGuard` and `PrivateMatch` changed outcome. All
three libraries now pass. Replaying their original input bundles gave
the same result as checking the expanded examples. New clients exercise
both sides of the guards and both constructors of the opaque type.
All 91 source fixtures and 41 example builds kept byte-identical replies.
The fresh seed bootstrap, the build by the previous self-hosted compiler
and the new compiler's rebuild agreed on all 1,045,592 records, including
the step and the predictor.

Removing the seed's inferred headers also removed the need to order
independent proofs by dependency and rewrite a definition after checking
it. [Verification](../src/Surface/Typed/Verify.hs) now returns success
or an error. The same definitions go to each proof and to the executable.

### Retrying a recursive callback

The first retry recovered a singleton from the register's defining
instruction. That worked until a branch separated construction from
use. The specializer now [keeps known fields on values](../experiments/recursive-callbacks/README.md#keeping-known-fields-across-branches)
during the retry. The singleton `foldl`, `foldr`, a local fold and a
signed user-defined fold produce the same step and predictor as direct
recursion. Two calls per tail produce powers of two.

Self-host can also prove descent when the branches construct singletons
with different runtime heads. The seed rejects two such examples, one
with numbers and one with pairs. We checked the results against their
recurrences and the predictors against measured time and space.

The compiler reproduced all 1,065,767 records of its own build,
including the predictor. All 479 typed requests, 91 source fixtures
and 41 example builds returned byte-identical replies to the compiler
before the retry was introduced.

### What the experiments changed

The [surface design review](surface-design-review.md) measures the cost of
independent checks and explores which declarations should require one.

Checking only the reachable step would be simpler. It would let an
unused implementation violate an inherited law, or a constant hide
a nonterminating call. The compiler builds additional proof programs
for declarations. Universal operations remain abstract in these
programs. A concrete specialization still has to pass verification.

Inlining the full arithmetic prover into every termination check made
the compiler's own source a poor fit. For example, the size bound of
`filter` holds for both predicate results, even if the predicate
itself contains a large decision tree. [Descent](../self-host/Descent.surface)
first follows projections of nonempty parameters and simple counter
decrements. Each arm contributes edges independently. A single rank
must work on every incoming and outgoing edge of a function. When
this fails, [Verify](../self-host/Verify.surface) tries arbitrary
results for choices without proof duties or recursive edges, then
uses the original branches. Losing precision cannot make an invalid
obligation pass.

The slower check keeps structural descent separate from right-spine
arithmetic. For example, the left child of a pair can have a longer
spine than the pair. [Linear](../self-host/Linear.surface) projects
integer constraints. [Symbolic](../self-host/Symbolic.surface) records
projections, comparisons and bounded polynomial identities. A tail
computed before a pattern test can use the test's nonempty fact
inside the selected arm.

The `Distribute` case exposed a difference between the two equality
checks. The prover could establish `(x+y)*(x+y) === x*x + 2*x*y + y*y`,
but the same law with `==` failed. The linear model assigns a fresh
variable to each product of unknowns. Both checks now compare spine
lengths while the original factors are still available. If the linear
forms differ, the prover compares bounded sums of monomials, preserving
repeated terms. Structural equality can use this argument only for
two known numerals. When expansion exceeds its budget the ordinary
constraint check remains available.

[PrefixTree](../examples/surface/PrefixTree.surface) needs one more
fact. A call parses the first child and returns the input for the
second under two pairs. For a unary function the checker can try
`spine(result) <= spine(input) + 2`. It checks every return under
this induction hypothesis and proves strict descent at each call
before using its result. No parser name or constructor is trusted.
A failed trial supplies no evidence. An analogous exact-size trial
handles [Prelude](../lib/Prelude.surface)'s length traversal.

### Checking a predicate on a known list

[The text fixture](../test/cases/ok_text_refinement.surface) passes
`"hi!"` to a function requiring `isText`. The [Prelude](../lib/Prelude.surface)
defines this predicate as `all isChar`. Evaluating the specialized
body once proved the empty list valid and decided the character tests
for the first head. Even a one-character string left a recursive
call on the empty tail unresolved.

[FoldCall](../self-host/FoldCall.surface) still tries one evaluation
first. If that fails for a verified unary function, it can follow the
pairs already constructed in the caller. Starting at the last known
suffix, it evaluates the body in a fresh register environment at each
cell. It carries one fact back up the spine, the result of applying
that instance to that exact tail. A missing result stays unknown.
The caller's register count bounds the number of pairs, and each
evaluation has the existing 96-step limit. The compiler needs no
special rule for text, literals or the names in the Prelude.

Both parts of the lookup matter. Removing the checks in a temporary
build accepted two invalid [preconditions](../self-host/FrontCheck.hs).
One called a different predicate on the tail. The other called the same
predicate on the head, which had the same length as the tail.

### List lengths across recursive calls

In `CapturedHead` the caller tests that a list is nonempty. A fold over
that list passes the original list to its callback. Both the captured
list and the traversal argument start with the same value. Only one
changes on recursive calls. A proof about the function in isolation
loses the caller's test. Reusing that test for every argument that
started with the same value would also accept `ChangingAccumulator`.

Sometimes a fact about the return value suffices for every caller.
In [Properties](../test/prelude/Properties.surface), `last` requires
`scanl (+) 0 xs` to be nonempty. Its length is `1 + length xs` because
the empty case returns the initial accumulator and each recursive step
adds a cell. On a failed nonempty check, [Verify](../self-host/Verify.surface)
tries the same length equations it uses for assertions. It proves each
equation on the callee before using it in the caller.

Replaying every branch of the caller with length and shape summaries
hit a 700-second timeout on the temporary Core runner. The verifier now
retries with just the length equations and reuses the trial that checks
recursive calls. If neither arm contains an obligation
or a call into the recursive group, the trial can give the choice an
unknown value. This loses information safely and avoids multiplying
paths through unrelated tests. The same program compiled in 21 seconds.
If the trial fails, the original error remains available for the
analysis below.

[SpineCases](../self-host/SpineCases.surface) interprets the specialized
first-order program over four lengths. Zero, one and two are exact.
Three stands for three or more, so taking its tail can yield either two
or three or more. An unknown can represent any of the four. Local pairs
retain their fields. Calls carry just the length of each argument.
For example, reversing a list with at least two elements can establish
that its second cell exists. It says nothing about the length of the
element in that cell.

Each instance and vector of argument lengths has one table entry.
On the first call, schedule the body. Every call records a continuation
and receives the results already discovered. Each new result wakes all
the recorded continuations. This finds the possible lengths of completed
calls, including recursive calls, without assuming a result for a cycle.
It also lets a guard on a traversal result constrain the original input.
For example, when comparing with a singleton, the successful branches
of `equalBy` have a singleton on the other side too.

Verify tries this analysis only after a match or nonempty check
remains unproved. Every reachable check of those two kinds
must succeed. A reachable match failure or unfinished work at the
24,000-step limit leaves the original diagnostic in place. On success,
the verifier checks the program again with those obligations discharged.
It still has to prove termination, assertions and contracts, including
those inside callbacks. `UnsafePrepend` tests this distinction.

The work limit is independent of the number of source characters.
[FrontCheck](../self-host/FrontCheck.hs) reverses an arbitrary input
onto an initial two-element accumulator and matches at least two cells.
Using the source bundle's fuel for the search failed on that small
program but succeeded after adding a sibling containing only a comment.
With the independent limit the original succeeds, while starting with
a singleton still fails on the empty input.

### What an assertion needs

The failed assertions in [the source fixtures](../test/cases) exposed
three distinct losses of information.

* **Identity.** Copies and projections of constructed pairs retain the
  defining atom. This lets two executions of a test share evidence.
  Equal spine lengths are insufficient. For example, the numeral
  `1` and the tree `(1,0)` have equal length and different heads.
  Prepending zero heads preserves exactly the numeral test, even when
  it changes the length.
* **Integer gaps.** Eliminating a variable can lose a divisibility
  constraint. For instance `20a + 21b = 379` implies `b <= 18` but
  needs `b = 19` modulo 20. When projection leaves a possible
  counterexample, the verifier can split one variable with a proven
  upper bound below 32. Every substitution from zero through the bound
  must lead to a contradiction. A single unresolved case prevents
  the proof.
* **Recursive results.** After an assertion fails, the verifier
  retries its block with summaries of the verified functions it calls.
  [FoldCall](../self-host/FoldCall.surface) instantiates the same
  equation on the function's own recursive calls and at the caller.
  It tries sums of subsets of up to two argument lengths with offset
  zero or one. For example, the accumulator in
  [carry](../test/cases/ok_induct_argument.surface) increases exactly
  as fast as the remaining list shrinks. Each candidate must hold
  on every return. Termination is checked independently.

Length equations cannot prove that mapping a function over a list
preserves a property of its elements. [SpineFold](../self-host/SpineFold.surface)
uses a finite domain for unary traversals. Define depth by
`d(0) = 0` and `d((a,b)) = min(3, max(1 + d(a), d(b)))`.
A numeral has depth at most one. A list of numerals has depth at most
two. These statements also hold when a list of zero heads compresses
into a numeral.

Start with the result on zero. For each reachable pair of input and
result depths, prepend a head of every possible depth and interpret
the body again. Only a call on the actual tail may reuse the result
from the previous pair. A traversal has at most sixteen pairs. If a
branch cannot be decided or the operation is unsupported, the verifier
discards the entire table. On success, it composes tables and restricts
them using tests of the same underlying value. This explains why
[adding a zero head](../test/cases/ok_induct.surface) preserves the
predicate while [duplicating the element](../test/cases/bad_induct.surface)
can break it. The verifier uses the specialized bodies and requires no
library names.

For equations, a straight-line program using only abstract methods can
be read as terms. [Rewrite](../self-host/Rewrite.surface) qualifies each
operation by its dictionary, matches the guards of a rule against ground
hypotheses and conducts a bounded search from both sides. A unit for
one dictionary cannot simplify an application of another dictionary.

The `Transitive` example needs the antisymmetry law of a partial order.
The hypotheses state that each argument is below the other according
to the same dictionary. The matcher keeps the dictionary on each
observation and shares the literals `True` and `False` across rules.
In the specialized program, zero and one can also represent values of
other types. The matcher reads them as Boolean literals only opposite a
method whose result type is known to be `Bool`. Repeating one hypothesis
or using two orders cannot establish the required pair of observations.
Rules containing conditionals stay outside this first-order matcher.

The same rule handles [layer round trips](../test/cases/ok_layer_iso.surface).
Requiring every method to stay on one carrier excluded both conversions
between `t` and `Layer t t`. [Equations](../self-host/Equations.surface)
already checks that each layer law composes two opposite conversions
on one variable. The inner method determines that variable's type, so
the ordinary matcher can safely cancel the declared pair. Reversing
the equality preserves the law. Reversing the methods requires a
second law. Two parent views of one dictionary keep the same key even
when a helper takes them as separate arguments.

Mapping, order and numeric obligations have separate interpretations.
An equation about a concrete implementation still has to hold for its
actual methods. Generated laws also count toward the module's work
budget. A short implementation can inherit dozens of equations.

### Products and nested layer patterns

The helper in `Builders` proves a unit law for pairs. Its two inputs
supply left and right identities. That suffices even when one component
combines its operands in reverse order. [Equations](../self-host/Equations.surface)
recognizes the unit independently of associativity. A unit may disappear
at either child of a binary application. Flattening nested applications
into words requires associativity, and sorting the words additionally
requires commutativity. The sort uses the original atoms so that two
projections of the same component sort consistently.

In `Flipped` the conversions exchange `End` and `Join End End`.
Splitting only the outer constructor leaves both children unknown.
[Promises](../self-host/Promises.surface) can retry the proof with one
additional layer of constructor choices, after substituting the actual
type arguments of each field. Each unknown occurrence gets a fresh
register. Every combination must pass. The extra split is limited to
64 cases, so `LayerCaseLimit`, which needs 65, still fails. The
resulting round trip gives no evidence of descent for `InverseLoop`.

### What a client proof can see

The [typed CLI comparison](../self-host/README.md#typed-cli-comparison)
exposed invalid programs that passed after specialization erased a
distinction needed for checking. Three examples from
[Typed.hs](../test/cli/Typed.hs) illustrate the problem.

* In `CrossSort`, every value of a particular carrier equals its
  distinguished constant. Rewriting a bare variable to that constant
  could prove equality of two values of an unrelated type. When a
  method application fixes the sort of a substitution, the selector
  still suffices. For a variable alone, [Rewrite](../self-host/Rewrite.surface)
  consults the types of the input registers and the results of dictionary
  operations. The same check applies to a relation between two bare
  variables when matching a conclusion or a guard.
  This protects rewriting, but a proof of `x === x` can finish before
  any rule fires. With only `unique m === unique m` as a premise,
  `x` can have a type unrelated to the carrier of `m`. Both compilers
  rejected the original `CrossSort`, yet the self-hosted compiler accepted
  this variation. It also accepted a second order in a redundant premise
  when the first order alone proved antisymmetry.
  [CheckModules](../self-host/CheckModules.surface) now checks each guarded
  client equation immediately after inference. Exactly one argument
  supplies a scalar interface and every other argument has its carrier
  type. Unconditional equations can still use multiple implementations.
* In `SeparateParents` the derived reader and writer both execute as
  the identity. Only the paired provider promises a round trip.
  In `DifferentMaps` two applications of the same builder differ in
  an argument unused by either conversion. [Link](../self-host/Link.surface)
  supplies client proofs with abstract providers. A witness retains
  the provider key and the ordered static arguments. Each conversion
  lists the inner operations it cancels on that witness. This leaves
  the actual methods available for checking the provider itself and
  for compiling executable calls.
* In `LeakLayer` and `OpenPayload`, inlining imported helpers exposed
  the representation of an opaque domain. The proof now treats those
  functions as abstract when the client cannot see the structure.
  The defining module still checks its implementation with the structure
  in scope.

An implementation can also refer to itself through its methods.
[Bindings](../self-host/Bindings.surface) adds the edges from each
provider to its fields when checking for cycles. This catches
`CircularMapping` before the specializer runs out of work.

The seed used to reconstruct candidate preconditions from a subset
of source expressions. Self-host looked for closed or private guards
on simple clauses. Both walks stopped at a `let`, making acceptance
depend on the spelling of the same computation. Both now check
`Impossible` and `PrivateGuard` through their callers. Only explicit
contracts have to be expressible in the public scope.
[Exports](../self-host/Exports.surface) checks their free names,
including constructors in patterns, before specialization.
For an explicit precondition using an abstract callback, the proof host checks the call
again after assuming its guard. The second evaluation can introduce a
fresh result, as in `FreshCallback`.

### Pointwise equality

In `Equations`, the prover could establish
`unitLeft (productMonoid m n) x === x` but failed on
`unitLeft (productMonoid m n) === id`. The explicit parameter had
two independent fields. The implicit argument was an arbitrary tree.
Rebuilding a tree from its projections can change it. For example,
both projections of zero are zero, but the pair of zeros is nonempty.

[Inference](../self-host/Inference.surface) now records the common
operand type at each equality and resolves it after unification.
For a function type, [Specialize](../self-host/Specialize.surface)
applies both sides to the same list of fresh arguments before comparing
their results. [Emit](../self-host/Emit.surface) constructs the values
using the same rule as for explicit inputs. A product gets two
independent fields, recursively. Each curried parameter gets a separate
value, even when two parameters have the same type. This proves the
identity for nested products while still detecting duplicated fields,
exchanged arguments and units from the wrong dictionary.

The same rule applies to a visible domain with one constructor.
[Structures](../self-host/Structures.surface) instantiates its fields
at the argument type and exposes one layer of the product. This keeps
recursive fields finite and respects the module's visibility rules.
In `Payload`, exposing only the first argument of associativity left
the fields of the other two arguments untyped. All three arguments of
type `Two Nat Nat` now supply independent pairs of numerals. The
prover can check associativity of addition and multiplication and
reach the failing left identity in the lossy `WrongPayload` example.

### Proving functor laws

The list proof used to recognize the two clauses of `map`. The same
induction works for trees once we line up each input constructor with
its output. [Mapping](../self-host/Mapping.surface) checks that every
constructor occurs exactly once and that its fields stay in order.
Each field is copied, mapped by the callback, mapped through a dictionary
with both laws, or mapped recursively. Only a direct child of the same
type permits induction. The recursive call must preserve the callback
and the ordered dictionary arguments. Swapping children, duplicating one
or changing the dictionaries in `LayerTree` breaks this argument.

For an equation, a certified helper or a provider with both laws can
lift a sequence of operations. [Symbolic](../self-host/Symbolic.surface)
applies the callback to a fresh probe and checks that the sequence
starts there. An empty sequence leaves the input unchanged. Each lift
adds the witness to every operation, so mapping a composition and mapping
twice produce the same sequence. The base can be a whole constructor
case, as in `Trees`, or an opaque field, as in `Rows`. Distinct witnesses
remain distinct even if their methods happen to execute identically.

Boolean laws in [FunctionalLaws](../lib/FunctionalLaws.surface) execute
the actual methods and a caller-supplied comparison. After specialization,
both `map id` and traversal through `Identity` rebuild a list, and
`equalBy (==)` compares two lists. If ordinary verification fails,
[FoldCall](../self-host/FoldCall.surface) tries to prove that a unary
function returns its input or that a binary function returns true on
equal inputs. It evaluates the empty case and one pair with independent
head and tail. The hypothesis applies only to the same specialized
function on that tail, twice for the binary case. The caller must still
establish that both arguments denote the same value. This also explains
why substituting `(<)` for `(==)` fails.

### Seed regressions found during the build

* A sequence of independent choices before a decrement exhausted the
  seed's path budget. [Prove](../src/Surface/Prove.hs) tries fresh
  arbitrary values for independent computations and slices again.
  A failed trial falls back to the original proof.
* During a synthetic proof an unreachable field could propagate
  through an exhaustive match as a false obligation.
  [Elab](../src/Surface/Elab.hs) now uses the same zero representation
  at recursive call checks and when flattening arguments.
* An acyclic local helper that calls its enclosing function was counted
  as a second recursive function. [Resolve](../src/Surface/Resolve.hs)
  computes dependencies from each definition's free names in its own
  scope. The call still has to decrease the enclosing measure. A
  regression test checks the same program with an unchanged argument.

### First-order rebuild

The first-order rebuild produced 538 instances. Running that compiler
on the same bundle reproduced the complete reply, including positions,
rank selections and every instruction. The emitted compiler also
compiled factorial (4 gave 24) and rejected a call with an unchanged
argument. Across the 41 runnable examples in `examples/surface`, the
emitted programs matched the seed on four inputs each.

For these measurements a temporary evaluator prepared the first-order
instructions as Haskell functions and used the host's numeral test
and tree equality. The checked-in `frontend-test --rebuild` uses the
slower reference interpreter, including the emitted definitions of
both tests. The accelerated rebuild alone took about 44 minutes.
For a quick check, run the default suite first.

The [bundle checks](../self-host/README.md#bundle-checks) distinguish
parsing, inference, verified emission and execution of the emitted
compiler. The last of these exercises self-compilation at the
first-order boundary.
Search limits, specialized equation reasoning and the set of inferred
size summaries can still reject programs the seed accepts. Diagnostics
use module names, positions and numeric codes. The inspection adapter
does not implement the seed's warning, optimization or report interfaces.

## From verified calls to Core

[BuildMain](../self-host/BuildMain.surface) and
[FrontMain](../self-host/FrontMain.surface) share the
[pipeline](../self-host/Pipeline.surface) through verification. The
inspection stream omits measure code. Reconstructing it from a rank tag
would lose, for example, the projections that bind a pattern variable
in a header. The backend takes the program and selected orders together
at the point where verification succeeds.

| Pass | What it settles |
| --- | --- |
| [RuntimeBlock](../self-host/RuntimeBlock.surface) | Walk backwards from each result, keeping needed definitions. Slice a stated measure separately, including the header bindings it reads. |
| [CallBound](../self-host/CallBound.surface) | Count possible calls along one path. Distinguish suffix walks, disjoint walks over a tree and overlapping calls. |
| [Machine](../self-host/Machine.surface) | Turn a group into a bounded loop over a label, environment and stack. Tail calls jump directly. A pending computation has one resume label and saves its environment. |
| [MachineCode](../self-host/MachineCode.surface) | Express the resulting program as primitive recursion and references to earlier definitions. Values carry size information for later loop entries. |
| [Assemble](../self-host/Assemble.surface) | Share each distinct machine instruction before expanding it. Emit two roots in one table of ordinary Core terms. |

If a path can call the group at most once, a rank of m admits at most
m+1 invocations. With branching factor b greater than one, a disjoint
tree walk has at most m nonempty parents and at most 1+b·m invocations,
including empty children. Incomparable projection paths justify this
count. Calls in separate arms can use the same path. For branching
without disjoint paths or a sum proof, use b^(m+1). Multiply each
bound by one plus the number of continuation sites, since one invocation
can resume each site at most once. A loop can always stop early.

### Bounded nested recursion

Both the depth and the repeat count in this example are runtime inputs.
The result is `m^n`.

```haskell
repeatN 0 f x = x
repeatN j f x = repeatN (j-1) f (f x)

walk 0 m x = x+1
walk k m x = repeatN m (walk (k-1) m) x
step ((n,m),_) = (walk n m 0,0)
```

Specialization gives `repeatN` a parameter for the captured `k-1`.
The call from `walk` consumes an outer level. Both the call back into
`walk` and the loop in `repeatN` preserve that level. Removing the
first edge leaves just one cycle, the countdown in `repeatN`.

[Nested](../self-host/Nested.surface) uses the ordinary verifier's path
facts to record strict and non-strict comparisons on each call. It
tries outer spine lengths and subtree sizes. For the remaining cycles
it searches for strictly decreasing spines. If an outer assignment
leaves an unsolved cycle, the search can try another assignment.
An explicit `decreasing` clause still has to succeed on its own.

There is a second obligation. Every reset of the countdown must fit a
common entry bound. Here the count comes from the unchanged `m`. The
same rule accepts a fold over the current tail of a list. Replacing
`m` with the evolving accumulator `x` breaks the invariant and can
[exceed primitive recursion](../experiments/recursive-callbacks/README.md#why-the-general-case-exceeds-core).

At a fixed outer level a call path visits `repeatN` at most `m+1` times
and `walk` at most once. There are at most `n+1` levels. The resulting
[path bound](../proofs/termination-and-fuel.md#bounded-nested-recursion)
of `(n+1)*(m+2)` feeds the existing loop generator. Branching still
uses geometric fuel, which can be expensive even when the loop stops
early. For short known inputs the compiler continues to prefer
specialization.

### Split recursion

In [spread](../test/cases/ok_split.surface) the children have ranks
`q = n / 2` and `n - q` when `n >= 2`. The inequality `2*q <= n`
proves that the first child is smaller. It also allows `q = 0`, which
would leave the second child unchanged. For a positive constant divisor
k, [Symbolic](../self-host/Symbolic.surface) keeps both bounds on the
remainder, `0 <= n - k*q < k`. Now `n >= k` implies `q >= 1`.

[Verify](../self-host/Verify.surface) checks strict descent at each
recursive call. Independently, it sums the child ranks seen so far on
that path. Each branch inherits the same partial sum, then carries its
own total through the continuation. Calls to other groups spend nothing.
Checking every prefix suffices because ranks are nonnegative. Changing
the base case to `n < 1` still conserves the sum, but fails strict descent
at one. Duplicating `n - 1` has the opposite behavior.

[Ranks](../self-host/Ranks.surface) tries the sum certificate for the
entire group at once. With at most b children per invocation and b >= 2,
[CallBound](../self-host/CallBound.surface) can then use `1 + 2*b*m`
calls for entry rank m. The [counting argument](../proofs/termination-and-fuel.md#2-count-invocations-including-zero-arguments)
includes zero-rank siblings. One overlapping path in any member keeps
the general exponential bound for the group.

The structural pass still handles simple decrements of a named
parameter. Trying the symbolic sum proof for every stated measure
also forced it to explore control flow in the compiler's own type
solver and polynomial prover. Their counters already decrease by
one and they need no branching bound. Keeping the structural pass
first means a group it discharges gets no extra sum certificate.
This can miss an optimization when a guard bounds the sum of several
constant decrements. The general bound remains safe in that case.

Tracing the emitted Core at input 10 gave a loop counter of 123 for
both [spread](../test/cases/ok_split.surface) and
[the branch with a shared continuation](../test/cases/ok_fuel_join.surface).
Each has at most two calls and two continuation sites, giving
`3 * (1 + 4*m)` transitions. The latter previously reserved 6,144
transitions. [Fibonacci](../test/cases/ok_fib.surface) still needs the
general rule and received `3 * 2^11 = 6,144`. These are initial
counters. A loop can return before exhausting its counter.

### What a size bound must remember

Copying a parent bound into both projections is safe in isolation.
Rebuilding a product from the same field then doubles the bound on every
iteration, even for a tree of constant size. The [seed](../src/Surface/Lower.hs)
and the module compiler save both child bounds when constructing a pair.
An opaque input still needs only its boundary count. Addition prefixes
as many zeroes as the second operand's spine length. Reusing a loose
node bound there caused the same doubling after subtraction.

Two [seed regressions](../test/Main.hs) keep the result fixed while
varying the repetition count. At 2,048 iterations, saving the children
reduced modeled digits allocation from 16,994,857 to 197,185 units.
Using the spine length for addition reduced it from 10,603,646 to
188,752. The [fuel argument](../proofs/termination-and-fuel.md#3-threading-a-safe-size)
explains why the old shortcut for disjoint siblings had to go.

### Assembling long projection paths

The larger verifier exposed an assembly failure in the recursive
`Verify.walk` loop. A client calling only `verify` failed with a small
source bundle but built successfully after adding an unused file of
spaces. The work allowance scaled with source size. Enlarging it would
still leave a quadratic cost in the number of live registers.

A read at offset n used to build a chain of n second projections.
The assembler walked the entire chain before looking up the composed
result, even if it had seen the same offset earlier. [MachineCode](../self-host/MachineCode.surface)
now keeps the offset as `Skip n`. [Assemble](../self-host/Assemble.surface)
keeps a table of offsets starting at zero with the identity. It adds
only missing entries, each extending its predecessor by one projection.
Each entry stores the Core step and its report, so a repeated read pays for every
projection during execution. The [regression test](../self-host/BuildCheck.hs)
reads offsets 64, 63, 64 and 0 and checks the result and predicted costs.

Sharing prefixes sufficed for the full compiler bundle. The smaller
client still exhausted the allowance. Assembly already has a finite
tree to traverse. MachineCode expands literals into this tree in binary.
Assembly uses structural recursion on its children and a bounded fold
for the missing offsets. Its interface takes only the object. The
small client now compiles without the extra file and produces the same
265,842 records byte for byte as the padded build.

### Predicting the emitted step

[MachineCost](../self-host/MachineCost.surface) computes the result,
digits time and cumulative allocation of each instruction. The standard
report gives time and a space bound equal to inherited storage plus all
fresh allocation. This covers peak live space even if no cells are
reclaimed. It can be loose for long runs that discard most of their
intermediate results.

The old predictor charged a numeral by its magnitude. Simply switching
to bit widths would undercharge an ordinary list. For example, a spine
of eight ordinary pairs costs eight units to inspect, while the numeral
eight has the same spine length and costs four.

Each intermediate value now travels with a second tree, its **shape**.
Replace every numeral, including zero, by zero and retain each ordinary
pair. Even a pair of two zero shapes is nonzero. Hence the shape's
spine length p counts exactly the ordinary cells in the original spine.
For a value of spine length n the work to inspect it is
`p + digits(n − p)`. The predictor computes widths by doubling a
threshold. It never has to traverse a computed numeral one unit at a time.

* At the boundary, equal node count and spine length identify a numeral
  immediately. For other trees a stack traversal computes the shape and
  inherited storage together. A zero head can belong to an ordinary pair.
  The last nonzero head identifies the end of the ordinary prefix.
  Finding it can still require scanning a large numeral nested in the
  input. Computed results inherit their shapes directly.
* A pair compresses exactly when its first value and its second shape
  are both zero. Projections work directly on shapes. Splitting a numeral
  allocates its predecessor, whereas an ordinary pair shares its tail.
* Addition to a numeral keeps shape zero. Addition to a tree with an
  ordinary prefix prepends the same number of zero heads to its shape.
  Dropping k cells also drops k from the shape, walking `min(k,p)`
  ordinary cells. Only a drop past that prefix can allocate a new
  numeral. Division uses the same rule for the remainder and prices the
  quotient and outer pair separately.
* The predictor takes the same branches and loop trips as the step.
  It accounts for the saved input and zero tags in a conditional, each
  fuel test, each split and each rebuilt loop state. The final test on
  exhausted fuel has a different cost from an early stop.

The [build checks](../self-host/BuildCheck.hs) compare client outputs
with independent answers and the Haskell seed. They require equality
with measured time and inherited storage plus cumulative allocation.
Client tests also trace peak live storage. The full rebuild reads both
files back, compares their canonical IDs, checks model and schema, and
repeats a rejection after changing the compiler source.

### Measuring the improvement

To isolate the change, compile the same compiler sources with the
previous self-hosted compiler (`1216b21`) and the new one. Both produce
the same stage 2 step above, byte for byte. Use both predictors to price
compilation of this client as module `Root` with an empty Prelude
and zero initial state.

```surface
step ((n,_),_) = (f n,0); f 0 = 1; f n = n * f (n-1)
```

| Digits units | Previous report | New report | Reference measurement |
| --- | ---: | ---: | ---: |
| Time | 79,271,369,811,447,181,014 | 442,881,634 | 442,881,634 |
| Space | 79,271,369,811,447,181,539 | 148,278,909 | 525 inherited + 148,278,384 allocated |

The new report ran on a temporary Core evaluator with the same width
shortcut as [Core.Eval](../src/Core/Eval.hs). The Haskell reference
machine measured the step independently. The checked-in `--cost` test
uses a variant with an explicit termination measure.

Across the 328 example runs, the sum of time bounds fell 46.6% and
the sum of space bounds fell 79.5%. No individual bound increased and
every client retained its step ID. These figures describe the reports.
The predictor itself does additional work to track shapes, and its
printed file for the compiler grew 14.7%, from 12,540,436 to 14,383,255
bytes.

## Start with one complete path

The [single-file lexer](../self-host/README.md),
[parser](../self-host/README.md#parsing-a-module),
[name resolver](../self-host/README.md#resolving-names),
[type checker](../self-host/README.md#checking-a-step) and
[Core generator](../self-host/README.md#generating-core) now compile
swap, the [counter](../examples/counter.surface), a
[counter with a helper](../examples/surface/HelperCounter.surface), a
[counter that resets on zero](../examples/surface/ResetCounter.surface),
[a counter with local values](../examples/surface/LetCounter.surface),
[uncons](../examples/surface/Uncons.surface), a
[tail-recursive list sum](../examples/surface/SumList.surface),
[a lambda over a traversal result](../examples/surface/LastPair.surface) and
[a call through a single-arm case](../examples/surface/History.surface) from
source to executable steps. For routine comparisons with the seed, run
`cabal test lexer-test parser-test resolver-test typecheck-test coregen-test`.
Reserve the slower `report-test` for changes that warrant checking the
generated cost reports or for major milestones.

The seed also builds both standard
predictors for the Core generator. Preserve sharing as the predictor
translation grows. The [measurements](../experiments/predictor-sharing/README.md)
show why this matters even for a relatively small step file.

1. **Make a reference harness.** Pass a versioned request as one raw input
   to a stateless `step`. Include an entry name, named source texts,
   library origins, options and work limits. Start with one file.
   Decode every raw tree, ignore the old state and return zero state.
   Distinguish success, invalid request, source diagnostic, unsupported
   feature and exhausted work limit. An arena refusal is a host failure.
   Record the pass, source location where available and reason.
2. **Compile a swap.** Read actual source text, tokenize it with positions,
   parse a step with a boundary pattern, resolve names, check types and
   emit projections and pairs. Allow arbitrary binder names and nested
   pairs. Reject unbound names, duplicate binders and non-pair results.
   Test variants that project the sizes as well as the data. Use the
   Haskell runner to execute the output.
3. **Compile the [counter](../examples/counter.surface).** Add comments,
   application and the real `extendTree` definition. Then add a first-order
   helper, a branch and one structurally recursive list traversal.
   Check malformed inputs, empty lists and a deliberately non-decreasing
   call. This reaches both the obligation checker and fuel generation.
4. **Translate one predictor early.** For swap, implement the
   `digits` standard report for the Core forms used. Require an explicit
   unsupported result on other forms. Compare against the Haskell
   translation of the *emitted* step. Extend to the counter and traversal
   as the translation grows. Keep this experiment independent of the
   first step-only self-build.

Here is a reference fixture verified with the current compiler.

```sh
out=$(mktemp -d)
printf 'step (_, (s, i)) = (i, s)\n' > "$out/Swap.surface"
newlang build "$out/Swap.surface" --model digits -o "$out"
cat "$out/Swap.core"                                    # step = <snd ; snd, snd ; fst>
printf '2\n3\n' | newlang stream "$out/Swap.core"       # 0 then 2
newlang eval "$out/Swap.cost.core" '((2,3),(2,3))'      # (5, 12)
```

The [bootstrap compiler](../self-host/CoreMain.surface) returns Core as
a table with references to earlier rows and an explicit root. The
[host reader](../self-host/CoreReply.hs) checks tags, arities and references
before running the term. A temporary [adapter](../self-host/Bootstrap.hs)
uses [Core.Text](../src/Core/Text.hs) to print it. Swap has five distinct
nodes. Swap, the original counter, its helper and reset variants and
the uncons and sum examples match the seed's steps exactly. Other programs can
differ. For example, `step x = x` emits `id` while the
seed reconstructs the boundary from four fields. Compare their results
on valid boundaries
and derive costs from the term actually emitted.

The [newlang digits translator](../self-host/README.md#generating-a-digits-report)
now handles swap, the counters, uncons and the recursive list sum. It
emits the standard report before simplification. Loop analysis uses
an explicit work list to bound all visits to nested loops. Both compilers
can [unfold short, known folds](../experiments/recursive-callbacks/README.md),
but the number of visits here depends on runtime data. Projections
after a loop, addition or subtraction now contribute their own reports. The seed
[eliminates bindings](../experiments/let-optimization/README.md) without
rescanning the translator's main expression for each local name.

The seed used to need [dependency ordering](../experiments/verification-order/README.md)
to infer the demand analysis loop's termination measure. It now chooses
the measure during specialization. It can verify the translator's
[explicit signature](../experiments/predictor-proof/README.md) without
exploring the entire generated program.

For build parity, emit the public files in newlang and
round-trip them through the existing readers. Preserve shared subterms
throughout. Even swap's `digits` predictor has 10,692 tree nodes and
only 844 distinct nodes.

## Get the compiler inside its own language

The main dependency is the [implicit prelude](../src/Surface/Typed.hs).
Every ordinary module gets a checked [Prelude.surface](../lib/Prelude.surface).
It already uses interfaces, implementation builders and laws. Even a
compiler written entirely with simple equations inherits this dependency.

Keep generally useful functions and types in the [standard library](../lib).
For example, other programs can use parser combinators, while newlang's
grammar belongs in the compiler.

The [collection modules](../prelude.md#collections) cover the seed's
common containers. Use `Map Nat v` and `Set Nat` with `compare` for
nonnegative IDs, and `compareList compare` for names. `Queue` covers
the FIFO operations on `Data.Sequence` in the plan search. `Graph`
provides dependency groups for recursive definitions. Arrays use
persistent updates and bytes use lists of checked naturals. Packed
storage and in-place updates in the host runtime remain host concerns.

Count whole-step costs as well as tree visits. For example, with the
keys 0 through 511 in ascending order, this probe exceeded the default
arena instruction limit and passed with `--instructions 20000000`.
The interpreter with `--model digits` also returned 512.

```haskell
import Map
step (_, (s,i)) =
  let xs = map spine (forest i)
      m = mapFromList compare (zip xs xs)
  in (s,mapSize m)
```

For the first self-build, define a documented subset of today's language.
Use the existing [primitive environment](../src/Surface/Typed/Environment.hs)
and a small, explicit support module written in that subset. Have stage 0
check these sources as ordinary newlang too. Check that every name used
by the compiler resolves to the same primitive or explicit definition in
both builds. Avoid implicit prelude helpers and name collisions. If this
proves difficult, add a way to select the same small prelude in the seed.
Keep this mode isolated from ordinary builds. Never import a Haskell
snapshot of inferred types or mark unchecked prelude laws as proved.

Grow the subset by compiling the compiler's own modules with each working
pass. Keep a list of the first unsupported constructs, with small examples.
The order below follows the [existing pipeline](../src/Surface/Compile.hs).

| Milestone | Work and evidence needed to advance |
| --- | --- |
| Read the sources | Implement layout, patterns, data declarations and imports. Compare tokens and positions with [Surface.Lexer](../src/Surface/Lexer.hs). Resolve siblings before bundled modules and reject cycles and ambiguous names. Run on the compiler's own sources including malformed edits. |
| Check and specialize | Start with first-order functions, products, lists, regular data, exhaustive matches and explicit signatures. Add polymorphism and static callbacks as needed. Compare inferred interfaces and [first-order IR](../src/Surface/IR.hs) after renumbering local names. Reject occurs-check failures and escaping functions. |
| Prove and lower | Start with structural descent and explicit work counters. Check obligations and termination, including proof-only calls, before erasure. Lower recursive groups to bounded loops with continuation data when needed. Compare against [Surface.Interp](../src/Surface/Interp.hs) and exercise the first self-build as soon as all compiler modules pass. |
| Check the real prelude | Add remaining inference, contracts, measures, arithmetic, structural operations, interfaces and law checking. Check the prelude from source against primitives. Break a law in an unused implementation and require rejection. Remove the reduced prelude from the ordinary path. |
| Produce both files | Finish simplification and cost translation for the selected step. Cover reference and digits, standard and allocation, derived control forms and intrinsic matching. Repeat the bootstrap and run the compatibility tests. |

A new construct enters the compiler's own source only once the previous
compiler can handle it, or via an explicit rebuild from stage 0. Keep the
last working compiler and the matching sources for each such transition.

## Design questions to settle with experiments

### Core row lookup

The [Unicode classifier](../self-host/README.md#lexer-protocol) produced
3,635 rows. Linear lookup examined 1.38 billion entries across 525,515
searches. Two changes helped independently. [Lower](../self-host/Lower.surface)
reuses small numerals and the arithmetic definitions for hexadecimal digits.
[Core](../self-host/Core.surface) uses the report generator's hash index
for the remaining lookups. All rows matched a reference run that replaced
only the linear search with an equivalent Haskell implementation.

These are CPU seconds for a complete request in the seed IR interpreter,
excluding startup. The arithmetic sample returns `(n + 4 * m, n - m)`
for the two boundary sizes. The literal sample returns `(32,65535)`.

| Lookup and literal handling | Arithmetic | Literals | First 12 buckets | Full classifier |
| --- | ---: | ---: | ---: | ---: |
| Linear search | 0.078 | 0.397 | 67.9 | Timed out at 720 |
| Ordered map | 0.116 | 0.289 | 9.7 | 338 |
| Linear search with cache | 0.077 | 0.063 | 10.6 | Timed out |
| Ordered map with cache | 0.113 | 0.134 | 3.6 | 35.9 |
| Shared hash index with cache | 0.054 | 0.037 | 2.3 | 22.4 |

The ordered map compared tags and then child IDs. It helped on larger
tables but slowed down small arithmetic programs. Caching alone left
linear searches for list cells and other compound nodes. The shared
index keeps insertion order independent of lookup and also lets the
predictor extend the step table without rebuilding it. Its 512 buckets
can still develop long chains as the compiler grows.

Running the compiled bootstrap with `evalWith True` and GHC's `-A64m`,
the first 12 buckets fell from 27.7 to 2.5 CPU seconds. The full
classifier took 65.9 seconds with that allocation area and 708 seconds
with the GHC default. Both runs emitted identical rows. To isolate
lowering, a temporary client built a right-nested pair of `VNat` nodes
from the first 1,204 numbers in `Classes.surface`'s bucket definition.
The same 1,614 rows took 43.1 seconds with linear search and 0.16 with
the index and cache.

There is a cost on small tables. Although the compiled arithmetic
sample ran faster, its measured `digits` work rose from 16.7 to 42.0
million units. The literal sample fell from 66.9 to 32.7 million.
The bootstrap compiler's own Core tree grew from 46.2 to 49.9 million
nodes. The fixed nine-level lookup pays off most when the alternative
is scanning many rows or rebuilding the same definition many times.

### Can a parser use the suffix returned by another parser?

Yes. [Parsing](../lib/Parsing.surface) passes the unconsumed tokens to
the next parser. The compiler can infer termination and linear fuel
for the [prefix grammar](../examples/surface/PrefixTree.surface) below.
Zero starts a pair and any other number is a leaf.

```haskell
import Parsing
data Tree = Leaf Nat | PairOf Tree Tree

tree (0:xs) = bindParse tree (\a -> mapParse (PairOf a) tree) xs
tree (x:xs) = Parsed (Leaf x) xs
tree [] = Rejected 0

step (_,(_,i)) = (0,tree (map spine (forest i)))
```

The first child receives the tail after the zero token. On success
the second child receives a suffix of that tail. Each pair consumes
its own zero, so a stream of n tokens gives at most 2n+1 invocations,
including attempts on empty input. See [sequential consumption](compiler.md#recursive-descent-parsers)
for the conditions and the fallback when a parser backtracks.

The [bootstrap parser](../self-host/Parser.surface) uses a
single `parseLoop` over the module. Its state records the current
definition, pending arguments, earlier tuple fields and open conditionals. No recursive
call needs a bound on a suffix returned by another parser. A trial
with a separate loop calling a parser for each definition took about
38 seconds locally to run the parser adapter. The single loop took
about five seconds through Core generation on the same input.

The test adapter also traverses the finished trees. The first version
with direct recursion took over 35 seconds to produce a reply locally.
The [adapter](../self-host/Parse.surface) uses a structural bound for a
preorder traversal. A call like `f x y` has five nodes and only three
tokens. Apart from strings, each leaf has its own token and there
are fewer branches than leaves. The parser reserves two units per
token. A string token pays for `Nil`, then each decoded character
adds four units for `Cons`, a natural and two applications.

The fold in [Parse.surface](../self-host/Parse.surface) produces the
`List Unit` budget that [TypeMain.surface](../self-host/TypeMain.surface)
expects. Before strings, `treeBudget tokens = append tokens tokens`
gave the parser the same number of steps with a `List Token` budget. The seed
prover used to hit its case limit exploring lexer and parser branches
to compute the length guarantee on `append`. It now skips that work
when no entry check remains. Both versions of `Parse.surface` checked
in about half a second locally.

### How should name resolution traverse a parsed tree?

A first [resolver](../self-host/Resolve.surface) used direct recursion
over both trees. It passed the termination checks, but the step grew
to 1,018,548 Core nodes. A trial using the original token list as a
structural bound and explicit stacks for pending children produced
479,301 nodes for the same fragment. The swap forecast fell from
34,215 to 22,008 arena instructions. The current version also recognizes
the two kernel projections, `extendTree`, `trimTree`, `fewerChildren` and constants, and shares one budget across
the pattern and body of each definition.

The resolver keeps the pattern for type checking. A local reference carries the
position of its binder and a path of first and second projections.
Resolving `step (_, (s, i)) = (i, s)` gives `snd ; snd` for `i` and
`snd ; fst` for `s`. The [tree fold](../self-host/TreeFold.surface)
shares the bounded traversal across resolution and lowering. The checker
also needs to suspend traversal of one definition while it checks another.

### Local names capturing list projections

While adding list projections to the bootstrap, we found a wrong result
in the seed at `7ce7474`. Save this program as `Shadow.surface`.

```haskell
step (_, (s,i)) = let fst = trimTree s in (fst i,firstOrLeaf (forest i))
```

```sh
printf '[3,4]\n' | cabal run -v0 newlang -- stream Shadow.surface
```

The old seed warned about shadowing and printed `0`. Renaming the local
`fst` and its one use to `keep` made it print `3`, the first child.
Under [section 13.2](../spec.txt), the local name has no bearing on the
meaning of `firstOrLeaf`.

The [typed environment](../src/Surface/Typed/Environment.hs) used to
erase `firstOrLeaf` to the ordinary name `fst`. The [specializer](../src/Surface/Elab.hs)
found the local binding and computed `trimTree s i` for both state and
output. A local `snd` could capture `tailOrEmpty` in the same way.
With a data parameter in place of the local function, the seed rejected
the program for applying a non-function.

Both primitives now erase to private [kernel aliases](../src/Surface/Typed.hs).
The kernel resolves `fst` and `snd` in its own scope. The [regression
tests](../test/Main.hs) check the results for both kinds of binding
and verify that renaming them leaves the generated Core unchanged.

### How much inference do swap and counter need?

The [checker](../self-host/TypeCheck.surface) checks the argument pattern
against `((Nat,Nat),(Fix List,Fix List))` from the root down. It must check unused
patterns too. A pair projection through a `Fix List` would let the program project from
an arbitrary input that could be zero. The checker infers the body type
from the leaves up, following each local's path through the same boundary
type. The result must be a pair of data values. For example,
`step (sizes,_) = sizes` returns `(Nat,Nat)` and needs no pair constructor
in the body.

The boundary fixes the types of the entry parameters. The checker specializes `fst`
and `snd` from the pair type of their argument. It remembers the first
`Fix List` argument of `extendTree` until it sees the second. A partial call
cannot escape as data.

### How can we specialize first-order helpers?

Collect the module's names before resolving bodies, with a separate
parameter scope per definition. A helper may precede or follow its
caller. Preserve the arity when packing parameters into a product.
For example, `total s i` takes two arguments and `total (s,i)` takes one.

The checker starts at `step`. At a complete call it suspends the caller,
checks the helper pattern against the actual arguments and substitutes
their checked values into the body by projection path. This lets
`keep x = x` work at several types in one module without inferring a
general signature. The active call chain detects cycles. Returning
restores the caller's scope, so `keep (keep x)` is legal.

This approach has two limits. First, an unused helper has no call site
from which to obtain argument types. Report it as unsupported until
the compiler can check the definition independently. Second, expanding
a chain of helpers can take exponential work or produce an exponentially
large tree. Keep explicit limits on checking and lowering even though
the final Core table shares repeated nodes.

### How should local values be checked?

The [local counter](../examples/surface/LetCounter.surface) defines
`total` before `previous`, which it uses. Collect the entire block
before resolving any expression in it. Track dependencies by definition
position so that a shadowing name in a nested block cannot create a
false cycle. Check definitions in dependency order, including unused
values, and reject cycles as unsupported.

The [first implementation](../self-host/README.md#local-values)
substitutes each checked value at its uses. The counter emits
`<total,total>` with a single table entry for the addition. The seed
emits `<total,id> ; <fst,fst>`, which evaluates the addition once.
Both return `(5,5)` on state 2 and input 3. On that boundary
`measureFresh Digits` gives 77 units of time and 7 of fresh space for
the bootstrap step, and 42 and 4 for the seed step. Keep testing the
cost of the actual term and investigate runtime sharing before compiling large blocks
with repeated uses. Local function definitions still need support.

### Nested let layout

Save this example as `Inner.surface`. Each `in` lines up with its own
`let`. The binding `c` belongs to the outer group.

```haskell
step (_, (s,i)) =
  let a =
        let b = i
        in b
      c = s
  in (c,a)
```

At `2013e81`, the [seed lexer](../src/Surface/Lexer.hs) emitted two
closing tokens at line 4, column 9. The indentation change closed the
group starting at `b` in column 13. Then `closeLet` closed the outer
group too. The parser reported “expected 'in', found end of block”.

Both the seed and the [bootstrap](../self-host/Layout.surface) now
stop at the nearest `let` when a line begins with `in`. The keyword
closes that group once. The next line starts a new binding at column 7,
and the last `in` closes the outer group. Run
`cabal run -v0 newlang -- check Inner.surface` to check the example.

[The shared regression](../test/cases/ok_nested_let.surface) puts a list
case inside the inner binding. Its `in` closes both the case and the inner
group. The tests compare syntax, binding sites, types and execution on
the same source in both compilers.

### What did lambda patterns expose?

When resolving local definitions, [Resolve.surface](../self-host/Resolve.surface)
passes `\(_,_,x) rest -> inside x:rest` to `foldr`. The seed based on
`e61c6ef` rejected this pattern and two similar uses. A smaller example
needs only the prelude.

```haskell
step (_,(_,i)) = (0,map (\(x,_) -> x) (zip (forest i) (forest i)))
```

The seed reported that it could not prove the argument matched the
lambda's pattern. Changing the callback to `fst` or a named helper
`key (x,_) = x` worked. Every element of the zipped list is a pair,
but the symbolic prover had lost that fact across a recursive call.
The type checker already knew the pattern covered the whole domain.
It now [passes that evidence to the specializer](compiler.md#matching-lambda-parameters).

[LastPair](../examples/surface/LastPair.surface) reproduces the same
issue within the bootstrap subset. It uses a lambda to swap the two
fields of a loop result. Check it through both compilers with
`cabal test cli-test coregen-test`. The CLI cases also require rejection
for partial patterns, including a cons inside a tuple, and for a false
assertion inside an exhaustive lambda.

The original seed also accepted the workaround `\p -> (snd p,fst p)`.
With the fixed seed, the arena forecasts 73 instructions for the
projection version on state zero and input `[3,1,4]`, and 75 for
`\(a,b) -> (b,a)`. The pattern still checks the shape before projecting
the fields. These counts measure one execution of the generated program.
Compiling the example in the bootstrap took 610,809 forecast instructions.

### Applying the result of a match

The [history example](../examples/surface/History.surface) unpacks a
pair returned by a recursive helper. Its one arm supplies the first
two arguments of `remember`. The last argument comes from the caller.
The seed at `6ed5810` rejected this with “a value that is not a function
is applied to an argument”. A smaller example uses the prelude.

```haskell
step (_,(_,i)) = (0,map use (zip (forest i) (forest i)))
use p = (case p of (x,_) -> extendTree x) (snd p)
```

Moving `(snd p)` inside the arm worked. Moving the pattern to a named
helper, `pick (x,_) = extendTree x`, and calling `pick p (snd p)` failed.
The common cause was the [fallback for an impossible encoding](compiler.md#applying-a-match-result).
The specializer tried to call the zero it had inserted there.

The bootstrap [checks a single total pattern](../self-host/README.md#single-arm-cases)
and keeps the body's result available to the enclosing expression.
The seed and bootstrap now agree on the example in `History.surface`.
Run `cabal test cli-test typecheck-test coregen-test` to check the
application, the inferred result and the state across successive calls.

### Eager matches that return functions

At `3a065dd` the seed accepted this program. Save it as `Eager.surface`.

```haskell
step (_, (s,i)) =
  let xs = forest i
      f = case xs of x:_ -> extendTree x
  in if null xs then (s,i) else (s,f s)
```

The binding of `f` has no parameters. Evaluating it on empty input
requires a match with no applicable arm. The later test protects the
call to `f`, but the match needs a proof at the binding itself
([spec §§9.5, 13.8 and 17.2](../spec.txt)). The bootstrap reports
unsupported pattern at line 3, column 11 and emits no Core.

```sh
out=$(mktemp -d)
cabal run -v0 newlang -- check Eager.surface
sed 's/extendTree x$/x/; s/f s)/extendTree f s)/' Eager.surface > "$out/Data.surface"
cabal run -v0 newlang -- check "$out/Data.surface"
```

The second program binds the head as data and applies `extendTree` at
the use site. The seed now rejects both programs with “no alternative
of this case matches” at line 3, column 11.

The old specializer rolled back the match when one branch returned a
function. It retried the match at the call, where the later guard
made the partial pattern safe. The [specializer](../src/Surface/Elab.hs)
now keeps each branch's checks at the binding and suspends the choice
of function for application. The [CLI tests](../test/cli/Typed.hs)
also check unused bindings, nested patterns and assertions in a branch.

Move the binding [inside the nonempty branch](../self-host/README.md#single-arm-cases)
to justify the match. This version retains the same step and digits
cost files as before the fix.
[StepCases.hs](../self-host/StepCases.hs) checks the bootstrap refusal
and [StepChecks.hs](../self-host/StepChecks.hs) supplies the guarded
version to both compilers.

### Saving the result of a guarded lambda

The seed and [bootstrap checker](../self-host/README.md#guarded-list-parameters)
accept the following program. Save it as `Guarded.surface`.

```haskell
step (_, (s,i)) =
  let xs = forest i
  in if nonempty xs then
       let f = (\(x:_) -> extendTree x) xs
       in (s,f s)
     else (s,i)
```

At `a443e62` the seed inferred the expected pair of trees but failed
specialization at line 4, column 27 with “a conditional chooses between
functions where a runtime value is needed”. The [specializer](../src/Surface/Elab.hs)
treated the failed match as a possible zero result alongside the
function produced on success.

The failed path now has no result. It still carries a proof obligation
at the application of the lambda. The nonempty guard discharges that
obligation and the function captures `x` for the call to `f s`
([spec §§9.5 and 10](../spec.txt)). Moving the guard to the call
would be too late. The [CLI tests](../test/cli/Typed.hs) check this
even when the bound function goes unused.

```sh
out=$(mktemp -d)
cabal run -v0 newlang -- build Guarded.surface -o "$out/seed"
cabal exec -- runghc -package=newlang -iself-host self-host/Bootstrap.hs \
  < Guarded.surface > "$out/Guarded.core"
cmp "$out/seed/Guarded.core" "$out/Guarded.core"
printf '[]\n[3,4]\n[0]\n' | cabal run -v0 newlang -- stream "$out/Guarded.core" --state 2
```

Both compilers emit identical Core and the stream prints `0`, `5`
and `2`. [CoreGenTest.hs](../self-host/CoreGenTest.hs) compares the
Core from the same source and checks execution on 25 boundaries.

### Saving a function returned by an empty-list helper

The seed and [bootstrap](../self-host/README.md#tree-callbacks) both
accept this program. Save it as `Empty.surface`.

```haskell
step (_, (s,i)) =
  let xs = forest i
  in if null xs then (let f = pick xs in (s,f s s)) else (s,i)
pick [] = extendTree
```

```sh
cabal run -v0 newlang -- types Empty.surface
cabal run -v0 newlang -- check Empty.surface
```

The seed infers a pair of trees and reports that `pick` requires a
match on `Nil`. The guard establishes exactly that fact. At `bef52c0`
specialization failed at line 4, column 11 with “a conditional chooses
between functions where a runtime value is needed”. The callback
version with `pick op [] = op` and `f = pick extendTree xs` failed
the same way. Applying both arguments immediately worked.

The [specializer](../src/Surface/Elab.hs) used to supply zero as the
result of a failed clause match. That zero competed with the function
from the successful match. As for lambdas, a failed clause now emits a
proof obligation and returns `VUnreachable`. This lets `branchIf` retain
the successful function and its captures. The [CLI tests](../test/cli/Typed.hs)
check that a later guard or an unused binding cannot discharge the
obligation ([spec §§9.5, 10 and 13.8](../spec.txt)).

Compare the generated steps on the same stream.

```sh
out=$(mktemp -d)
cabal run -v0 newlang -- build Empty.surface -o "$out/seed"
cabal exec -- runghc -package=newlang -iself-host self-host/Bootstrap.hs \
  < Empty.surface > "$out/Empty.core"
for file in "$out/Empty.core" "$out/seed/Empty.core"
do
  printf '[]\n[3,4]\n[0]\n' | cabal run -v0 newlang -- stream "$file" \
    --state 2 --backend interpreter --model digits --measure
done
```

Both return `4`, `[3, 4]` and `1`. The bootstrap uses 42, 31 and 31
time units. The seed uses 52, 51 and 51.
[CoreGenTest.hs](../self-host/CoreGenTest.hs) compares state and output
for both examples on 25 boundaries each. [ReportTest.hs](../self-host/ReportTest.hs)
checks the cost reports for the steps the bootstrap actually emits.

### Partially applying a conditional

The seed and [bootstrap](../self-host/README.md#local-values) can save
the result of applying one argument to a choice of binary operations.

```haskell
step (_, (s,i)) =
  let adjust = (if fewerChildren s i then extendTree else trimTree) s
  in (s,adjust i)
```

Save the example as `Adjust.surface` and run these commands from the repository root.

```sh
cabal run -v0 newlang -- types Adjust.surface
cabal run -v0 newlang -- check Adjust.surface
```

At `25ea61c` the seed inferred the correct type but reported “a
conditional chooses between functions where a runtime value is needed”
during specialization. It could save the choice only before any
arguments had arrived. With just `s` supplied, each arm still returns
a function ([spec §10](../spec.txt)).

The [specializer](../src/Surface/Elab.hs) now saves the test and
the value of `s` together. Applying `adjust` to `i` supplies `s` then
`i` to the selected operation. The same rule applies to `case`.
Checks on the first application still run at the binding, even if
`adjust` goes unused. The [CLI tests](../test/cli/Typed.hs) also cover
multiple stages of application and passing the result to `map`.

The seed emits identical step and cost files for the original program
and this version.

```haskell
step (_, (s,i)) = (s,if fewerChildren s i then extendTree s i else trimTree s i)
```

Compare both compilers on the original source.

```sh
out=$(mktemp -d)
cabal run -v0 newlang -- build Adjust.surface -o "$out/seed"
cabal exec -- runghc -package=newlang -iself-host self-host/Bootstrap.hs \
  < Adjust.surface > "$out/Adjust.core"
cmp "$out/seed/Adjust.core" "$out/Adjust.core"
printf '3\n1\n2\n0\n' | cabal run -v0 newlang -- stream "$out/Adjust.core" --state 2
```

The output is `5`, `1`, `0`, `2`. [CoreGenTest.hs](../self-host/CoreGenTest.hs)
compares the emitted Core and execution on 25 boundaries.
[ReportTest.hs](../self-host/ReportTest.hs) checks the cost of the bootstrap output.

### Fixed callbacks at the specialization depth limit

While adding [tree folds](../self-host/README.md#list-traversal), we found
that the seed at `59f791c` rejected a callback that stays fixed throughout
a traversal. Save this program as `Fold.surface`.

```haskell
step (_, (s,i)) =
  let f4 = flip (flip (flip (flip trimTree)))
      f8 = flip (flip (flip (flip f4)))
      f12 = flip (flip (flip (flip f8)))
  in (s,foldl f12 s (forest i))
```

```sh
cabal run -v0 newlang -- types Fold.surface
cabal run -v0 newlang -- check Fold.surface
```

Both commands now succeed. At `59f791c`, the seed inferred a pair of
`Fix List` results but reported “a function value grows without bound
through recursion” at `foldl`. Removing two flips preserved the behavior
and made the check succeed, since each pair of flips cancels.

[Section 10.3](../spec.txt) permits passing a callback unchanged through
recursion. The [prelude](../lib/Prelude.surface) passes exactly the same
`f` to each recursive call of `foldl`. The old specializer started at
depth zero for `foldl`. The twelve wrappers put `trimTree` at depth 13,
exceeding the limit of 12 on the first call.

The [specializer](../src/Surface/Elab.hs) now looks up the callback
shape first. An existing shape reuses its instance. For a new instance
the compiler records the deepest function in the shape. It tracks how
often this depth reaches a new maximum for the same definition along
the active call chain, including calls through other definitions.
Returning to the caller restores the previous maximum and count.

Two work limits remain. Twelve increases stop recursive specialization.
This catches [growing lambdas](../test/cases/bad_closure.surface) and
[mutually recursive wrappers](../test/cases/bad_mutual_closure.surface).
A finite sequence that takes that many increases to settle can also
reach this limit. Separately, the compiler visits at most 65,536 function
nodes per specialization key. A small expression can duplicate a callback
exponentially even before recursion begins.

The self-hosted module compiler uses a work list, so the host call
stack cannot supply the active history. [Closures](../self-host/Closures.surface)
computes depth while flattening the instance key. A runtime leaf
contributes zero, a choice takes the deeper arm and a closure adds
one to the greatest depth among its captures and supplied arguments.
The outer function contributes the same one level on every entry.

[Calls](../self-host/Calls.surface) first looks up the key in the shared
instance index. Each new [pending body](../self-host/Tasks.surface)
carries a persistent map from lexical definitions to peak depth and
number of increases on its own path. [Specialize](../self-host/Specialize.surface)
restores the map when it starts that body. A single global map would
count unrelated calls as growth. The front-end test passes fourteen
increasingly deep callbacks to separate calls, each changing once on
re-entry and then stabilizing. As in the seed, the twelfth increase
on one path stops specialization. Diagnostic 91 describes this work
limit. It does not prove the sequence would continue forever.

The bootstrap cancels pairs of flips as it checks the callback. Run it
with a starting tree of size 5 to get `5`, `2`, `2`, `0`.

```sh
out=$(mktemp -d)
cabal exec -- runghc -package=newlang -iself-host self-host/Bootstrap.hs \
  < Fold.surface > "$out/Fold.core"
printf '[]\n[3]\n[1,2]\n[2,0,4]\n' | cabal run -v0 newlang -- stream "$out/Fold.core" --state 5
```

[CoreGenTest.hs](../self-host/CoreGenTest.hs) compares the two compilers
on the same sources with twelve and thirteen flips. The [seed tests](../test/Main.hs)
check that zero through sixteen flips produce the same Core as cancelling
each pair. They also cover a callback that grows once and then stabilizes.

### Capturing a guarded list in a fold

The seed at `3c6ebfc` rejected this [fold](../self-host/StepChecks.hs)
at `head xs` with `[expected NonEmpty]`.

```haskell
step (_, (s,i)) =
  let xs = forest i
  in if nonempty xs then (s,foldl (\_ _ -> head xs) s xs) else (s,i)
```

The guard applies to the captured `xs` throughout the loop. Only the
traversal's own list advances. The same failure occurred when folding
over `forest s`. The [seed prover](../src/Surface/Prove.hs) used to
pass only numeral facts and folded predicates into induction. Testing
`nonempty` established a pair shape directly, so the fact was lost.

The prover now tracks nonzero arguments by position. Each recursive
call must establish the fact again for that position. If the traversal
reaches an empty tail, the proof can still use the fact about the
captured list. The [seed tests](../test/Main.hs) also start a fold
with the same list as both capture and accumulator, then empty the
accumulator. Only projecting the original list remains safe.

The earlier workaround bound the head inside the guard before the fold.

```haskell
step (_, (s,i)) =
  let xs = forest i
  in if nonempty xs then (let h = head xs in (s,foldl (\_ _ -> h) s xs)) else (s,i)
```

The bootstrap emits identical Core for both forms. With state `2` and
32 input elements all equal to `3`, the seed's workaround took 1,094
digits time units and 10 units of fresh space. The bootstrap step took
1,064 and 8 respectively. [CoreGenTest.hs](../self-host/CoreGenTest.hs)
now compares both forms with the seed and checks the guarded callback
against the first input child, including empty input.

### Capturing an empty list in a named fold callback

Both compilers accept this [named callback](../self-host/StepChecks.hs).
Save it as `EmptyFold.surface`.

```haskell
step (_, (s,i)) =
  let xs = forest i
  in if null xs then (s,foldl (pick xs) s (forest s)) else (s,i)
pick [] _ x = x
```

`pick` requires a match on `Nil`. The guard establishes that condition
at every call. The traversal consumes `forest s` while `xs` stays empty.
At `fb2bc75`,
`newlang check EmptyFold.surface` failed at the callback application
in [Prelude.surface](../lib/Prelude.surface) even though calling
`pick xs s i` directly in the same branch succeeded.

The [seed prover](../src/Surface/Prove.hs) now carries known zero
arguments into induction. Each recursive call must establish zero
again at the same argument position. The [seed tests](../test/Main.hs)
start both the capture and the accumulator empty, then return a
singleton from the callback. Only the captured list still matches
`[]` on the second iteration. The [CLI tests](../test/cli/Typed.hs)
also reject the original callback under `nonempty xs` or without a guard.

For this example the empty parameter can be removed under the guard.
Replace `pick [] _ x = x` with `lastChild _ x = x` and use
`foldl lastChild s (forest s)`.
[CoreGenTest.hs](../self-host/CoreGenTest.hs) compares both versions
with the seed and checks that they produce identical bootstrap Core.
With empty input and a state of
32 elements all equal to `3`, the seed workaround took 874 digits time
units and 7 units of fresh space. The bootstrap step took 962 and 8.

### Capturing a list tested through map

Both compilers now accept this [callback](../self-host/StepChecks.hs).
Save it as `MappedGuard.surface`.

```haskell
step (_, (s,i)) =
  let xs = forest i
  in if null (map forest xs) then (s,map (pick xs) (forest s)) else (s,xs)
pick [] x = x
```

`pick` requires a match on `Nil`. The guard proves that match because
`map` produces one element per input element. The callback always sees
the original `xs`, even as
the second map consumes `forest s`. At `cf3f926`, `newlang check MappedGuard.surface`
failed at [Prelude.surface:239](../lib/Prelude.surface#L239) even though
the seed accepted a direct call to `pick xs s` in the same branch.

The [seed prover](../src/Surface/Prove.hs) used to carry only nonzero
results of folded calls into induction. Here `map forest xs` is known
to be zero. The prover now records either shape when it can prove it
and checks that shape again at each recursive call. The [seed tests](../test/Main.hs)
reject a fold that changes an initially empty accumulator to a singleton
and still expects it to match `[]`. The [CLI tests](../test/cli/Typed.hs)
also reject the callback when the guard tests the result of a filter
that can discard every element.

The earlier workaround tested `null xs`. [CoreGenTest.hs](../self-host/CoreGenTest.hs)
checks that the bootstrap emits identical Core for both guards and
compares both versions with the seed on 25 inputs. With empty input and
a state of 32 elements all equal to `3`, the seed took 2,292 digits time
units with the mapped guard and 2,258 with the direct guard. Both took
104 units of fresh space. The bootstrap step took 1,934 and 41 respectively.

### Passing the result of a multi-clause helper

The seed can now pass a function selected by a helper's clauses to
`map`. Save this example as `Choice.surface`.

```haskell
step (_, (s,i)) = (s,map (choose (forest i)) (forest s))
choose [] = trimTree emptyTree
choose (x:_) = extendTree x
```

`newlang types Choice.surface` infers
`choose : List (Fix List) -> Fix List -> Fix List`.
`newlang check Choice.surface` succeeds. At `e712946` it reported “a conditional
chooses between functions where a runtime value is needed” at line 2, column 13. Both
operations are known at compile time. The traversal needs only the
choice and the captured tree as data ([spec §10](../spec.txt)).

This blocked sharing the [loop builder](../self-host/Arithmetic.surface)
between `map` and `reverse`. The builder now uses these clauses directly.
Run `newlang check self-host/CoreMain.surface` to check it.

```haskell
resultPath Nothing = secondTerm
resultPath (Just i) = thenDo secondTerm (ref i)
```

The [specializer](../src/Surface/Elab.hs) now keeps the original match
checks and saves the definition with its evaluated arguments. When
another argument arrives the selected clause can use all the arguments
in order. The [CLI tests](../test/cli/Typed.hs) also check coverage and
assertions when the returned function goes unused.

One earlier workaround took the last argument explicitly, using
`choose [] y = trimTree emptyTree y` and `choose (x:_) y = extendTree x y`.
Another used a single clause with a `case` expression, which the
bootstrap also supports.

```haskell
choose xs = case xs of [] -> trimTree emptyTree; x:_ -> extendTree x
```

The [seed tests](../test/Main.hs) check that all three definitions
produce identical Core. With state containing 32 copies of `3`
and input `[2,4]`, the seed took 2,828 digits time units and 135 units of
fresh space. The bootstrap took 3,087 and 140 for the
[`case` version](../self-host/StepChecks.hs).

### Testing a reversed list for emptiness

Both compilers accept this direct call. Save it as `ReverseGuard.surface`.

```haskell
step (_, (s,i)) = let xs = forest i in if null (reverse xs) then (s,pick xs) else (s,i)
pick [] = emptyTree
```

`newlang types ReverseGuard.surface` identifies the required `Nil` match.
`newlang check ReverseGuard.surface` succeeds. At `e712946` it reported
“no clause of @ReverseGuard.pick matches its arguments” at line 1, column 69.
The same problem occurred with a single-arm case on `xs` and with
[`map (pick xs) (forest s)`](../self-host/StepChecks.hs) where
`pick [] x = x`.

The [prelude](../lib/Prelude.surface) defines `reverse xs` as
`foldl (flip Cons) [] xs`. After one element the accumulator is
nonempty, and every later step prepends another element. Thus an empty
result implies an empty input. The seed [infers this implication](../proofs/obligations.md#zero-results-of-folded-calls)
from the specialized computation, so it also handles the expanded fold
and updates that build a fresh nonempty list.
[Negative tests](../test/cli/Typed.hs) cover a shadowing definition of
`reverse`, a fold that can reset the accumulator and a helper that
discards it at the end.

With empty input and a state of 32 copies of `3`, the seed took 76 digits
time units and 5 units of fresh space. The earlier workaround testing
`null xs` directly took 53 and 4. The bootstrap took 32 and 4 for either guard.
[CoreGenTest.hs](../self-host/CoreGenTest.hs) checks that the two guards
give identical bootstrap Core in the callback example.

### Proving that a nested fold is nonempty

The [resolver](../self-host/Resolve.surface) and [lowering pass](../self-host/Lower.surface)
use `foldr Cons` to concatenate lists. The seed now proves that this
step always has a first element. Save it as `NestedFold.surface`.

```haskell
step (_, (s,i)) = (s,head (foldr Cons (foldr Cons [s] (forest s)) (forest i)))
```

At `9ead1bd`, `newlang types NestedFold.surface` succeeded, but
`newlang check NestedFold.surface` failed the `NonEmpty` obligation at
line 1, column 28. Using `forest s` for both inputs hid the problem.
Learning that the outer input was empty allowed the inner fold to unfold.

The [shape analysis](../src/Surface/Shape.hs) already established that
an empty result forces both arguments of each specialized fold to be
empty. The [prover](../src/Surface/Prove.hs) used to set the inner result
to zero directly. Now `assumeZero` [follows the implication](../proofs/obligations.md#zero-results-of-folded-calls)
through the inner call too. That would force `[s]` to be empty, ruling
out this branch. [Regression tests](../test/cli/Typed.hs) also cover a
reversed accumulator and reject an empty base or a callback that can
discard the singleton.

With 32 copies of `3` as state and input `[2,4]`, the step took 1,913
digits time units. Replacing the folds with
`append (forest i) (append (forest s) [s])` took 1,981. Using
`firstOrLeaf` on the nested folds took 1,890. All three used 42 units
of fresh space.

### Taking the second element after reversal

The seed now proves that reversing a list with two known cells leaves
enough elements for both projections. Save this as `ReverseTwo.surface`.

```haskell
step (_, (s,i)) = (s,head (tail (reverse (s:s:forest i))))
```

At `8f6b095`, `newlang check ReverseTwo.surface` failed the `head`
precondition at line 1, column 28. The [Boolean shape rule](../proofs/obligations.md#zero-results-of-folded-calls)
established the first cell but left the tail unknown. The same failure
occurred with `foldl (flip Cons) [s,s] (forest i)`.

The proof IR prototype found a useful equation. Each iteration transfers
one cell from the input to the accumulator, preserving their combined
length. The [seed now checks that equation](../proofs/obligations.md#affine-spine-lengths)
with its existing symbolic evaluator. [Tests](../test/cli/Typed.hs) cover
a user-defined loop and reject both a one-cell prefix and an update
that can reset the accumulator to a singleton.

With state `7` and input `[1,2,…,32]`, the seed took 1,007 digits time
units and 42 units of fresh space. Both compilers accept the alternative
`firstOrLeaf (tailOrEmpty (reverse (s:s:forest i)))`. This took 954 time
units in the seed and 951 in the bootstrap, with 39 units of fresh space
in each.

### Capturing two cells in a callback

Both compilers now accept this step. At `33c5fc1`, the seed rejected it with
`[expected NonEmpty]` at line 1, column 64.

```haskell
step (_, (s,i)) = let xs = s:i:forest i in (s,map (\_ -> head (tail xs)) (forest s))
```

The callback always returns `i`. The seed could prove `tail xs` safe
and accepted `head (tail xs)` outside the callback. At the call to
`map`, [the prover](../src/Surface/Prove.hs) reduced two explicit cells
to a single nonzero fact. The same information was lost when
`xs = reverse (s:i:forest i)`.

[Induction](../proofs/obligations.md#rule-6) now carries a lower bound on
the spine length of each argument. The [regression tests](../test/cli/Typed.hs)
start a fold with the same list as both capture and accumulator, then
replace the accumulator with a singleton. Only the capture still
justifies a second projection.

Moving the projection before the loop works in both compilers.

```haskell
step (_, (s,i)) = let xs = s:i:forest i in (s,let x = head (tail xs) in map (\_ -> x) (forest s))
```

Both placements produced identical bootstrap Core. With state and input
both `[1,2,…,32]`, the measured digits costs were as follows. Each cell
gives time and fresh space.

| Definition of `xs` | Seed, inside callback | Seed, before loop | Bootstrap |
| --- | ---: | ---: | ---: |
| `s:i:forest i` | 2,834 / 43 | 1,740 / 39 | 1,970 / 40 |
| `reverse (s:i:forest i)` | 4,449 / 233 | 2,748 / 46 | 32,370 / 75 |

The bootstrap substitutes local values at their uses. In the second
row it repeats the reversal for every item in the map.

### Matching a captured singleton

Both compilers now accept this step. At `406aa42`, the seed rejected the
`case` at line 1, column 49 with “no alternative of this case matches”.

```haskell
step (_, (s,i)) = let xs = [s] in (s,map (\_ -> case xs of [x] -> x) (forest i))
```

The callback always returns `s`. The old seed accepted `x:_` in place
of `[x]`. Only the lower bound of one reached the induction over
`map`, losing the fact that the tail was empty. The [prover](../proofs/obligations.md#rule-6)
now carries both bounds and rechecks them independently on each
recursive call. A capture can keep its exact length even when the
accumulator starts with the same list and then grows or shrinks.

Moving the match before the loop works in both compilers.

```haskell
step (_, (s,i)) = let xs = [s] in (s,case xs of [x] -> map (\_ -> x) (forest i))
```

[CoreGenTest](../self-host/CoreGenTest.hs) checks that both versions
and a [named callback](../self-host/StepChecks.hs) produce identical
bootstrap Core. With state `7` and input `[1,2,…,32]`, the bootstrap
took 1,970 digits time units and 40 units of fresh space. The seed
took 3,214 and 136 inside the callback, or 1,740 and 39 before the loop.

### An empty result for every input

Both compilers now accept this step. At `406aa42`, the seed rejected
the `case` at line 1, column 22 with “no alternative of this case matches”.

```haskell
step (_, (s,i)) = (s,case concatMap (\_ -> []) (forest i) of [] -> s)
```

The callback contributes no elements, regardless of how many children
`i` has. Replacing the scrutinee with `foldr (\_ _ -> []) [] (forest i)`
reproduced the failure. The erased fold in this smaller example tests
the input and returns either zero or its initial accumulator, also
zero here. The seed can unfold it on a known input such as `[i]`.
On an unknown input the call stays folded. The
[Boolean summaries](../proofs/obligations.md#zero-results-of-folded-calls)
can prove a result nonzero given a nonzero argument. They cannot
establish that an empty accumulator guarantees an empty result.

The seed now [checks that implication](../proofs/obligations.md#preserving-an-empty-argument)
on the erased body. For `concatMap`, each step appends an empty list
to the recursive result. The sum of their lengths is zero by induction.
The [seed tests](../test/cli/Typed.hs) also reject a nonempty base case,
an update that can add a cell and an unsafe callback.

The [bootstrap checks](../self-host/CoreGenTest.hs) compare the
[empty traversals](../self-host/StepChecks.hs) with a direct match on
`[]`. The checker rejects the match when the callback can contribute
a singleton. Both compilers accept a fallback arm.

```haskell
step (_, (s,i)) = (s,case concatMap (\_ -> []) (forest i) of [] -> s; _ -> i)
```

With state `7` and input `[1,2,…,32]`, the seed took 3,370 digits time
units and 20 units of fresh space with or without the fallback. The
bootstrap took 21 and 5 with the fallback, or 5 and 1 with the single arm. Reducing
the whole step to `(s,s)` took 5 and 1 in both compilers.

### An empty result without an empty argument

Both compilers now accept this step. At `516daca` the seed rejected
the single arm at column 22.

```haskell
step (_, (s,i)) = (s,case filter (\_ -> False) (forest i) of [] -> s)
```

The same failure occurred with `takeWhile (\_ -> False)` or
`dropWhile (\_ -> True)`. The [bootstrap tests](../self-host/CoreGenTest.hs)
check that all three compile to the same Core as matching on `[]`.
The seed accepts a known input such as `[i]`. The recursive case
reduces to a helper with no callback or prelude traversal.

```haskell
step (_, (s,i)) = (s,case f (forest i) of [] -> s)
f [] = []
f (_:xs) = f xs
```

Adding a fallback arm lets `newlang ir` show the specialized calls.
Both `filter` and `dropWhile` return zero or recur on the tail.
In `takeWhile` both arms return zero immediately. With an unknown
source, [the prover](../src/Surface/Prove.hs) keeps the call folded.
Its [empty argument rule](../proofs/obligations.md#preserving-an-empty-argument)
needs a known zero argument. The earlier `foldr` example supplies one
in its accumulator. These calls have only the source list.

The seed now [checks for an unconditionally empty result](../proofs/obligations.md#an-unconditionally-empty-result)
on the erased body, assuming the same claim on direct self-calls.
The [seed tests](../test/cli/Typed.hs) reject a nonempty base case
and a change to `f (_:xs) = xs`, since two input cells would leave one.
They also reject a predicate that can keep an element or fail an
assertion.

### Capturing a list after a predicate test

Both compilers accept this step. At `7795124` the seed rejected
`head xs` in this callback with “expected NonEmpty”. A successful
`any` requires at least one element of `xs`. The callback always
reads the same list.

```haskell
step (_, (s,i)) =
  let xs = forest s
      ys = forest i
  in if any (fewerChildren i) xs
     then (s,map (\_ -> head xs) ys)
     else (s,ys)
```

Using `head xs` directly in the true branch succeeded. So did changing
the callback to `\_ -> (head xs,i)` and the fallback to `(s,[])`.
Returning `(head xs,s)` instead failed. The same problem arose in
the false branch of `all` and after a nonempty `dropWhile` result.

With `firstOrLeaf` in place of `head`, `newlang ir` shows the guard
calling `any(i,s)` and the branch calling `map(s,i)`. The recursive
`map` call keeps `s` and replaces `i` with its tail. In
[the prover](../src/Surface/Prove.hs), `factsAbout` can record the
guard as a fact about these two arguments. The recursive call can
lose that fact when the threshold changes. Capturing `i` separately
keeps a fixed argument for replay. The useful invariant is simpler.
The length of `s` is at least one, independently of the threshold.

There was a second limit. A nonempty tail of `takeWhile p xs` proves
that `xs` has at least two cells. The seed accepted `head (tail xs)`
directly under this guard, but rejected it in the callback even when
the threshold was captured. The folded call fact records only zero
or nonzero. With `filter` in place of `takeWhile` the seed succeeded.
`filter` has an explicit upper bound on its result length.

The seed now [proves bounds on the erased function](../proofs/obligations.md#bounding-an-argument-from-the-result).
For `any`, `takeWhile` and `dropWhile` the result is at most as long
as the source. For `all` the result and source cannot both be zero.
The resulting lower bound on the captured list survives a change to
the threshold. The [bootstrap checks](../self-host/StepChecks.hs) now
use the same guarded programs as the seed. The [seed tests](../test/cli/Typed.hs)
also check that a successful `any` alone cannot justify a second cell
and a failed `any` cannot justify even the first.

An alternative was to give the traversals explicit postconditions.
For a local copy of `any`, `ensures \b -> not b || length xs > 0`
was enough to prove the example. But an explicit contract makes the
seed check the specialized traversal independently of its caller.
That loses the outer guard in this otherwise valid use of `any`.

```haskell
step (_, (s,i)) =
  let xs = forest s
  in (s,if nonempty xs
        then any (\x -> fewerChildren (head xs) x) (forest i)
        else False)
```

Inferring the bound separately preserves the caller's proof and works
for user-defined traversals too.

### Capturing a list after equalBy

At `a8d71c9` the seed rejects `head xs` at line 5, column 30 with
“expected NonEmpty”. Comparing a list with `[]` succeeds exactly when
the list is empty. The false branch therefore has a first cell.

```haskell
step (_, (s,i)) =
  let xs = forest i
  in if equalBy fewerChildren xs []
     then (s,[])
     else (s,map (\_ -> head xs) (forest s))
```

The seed accepts `head xs` directly in the false branch. It also accepts
the callback if the test is `null xs` or if the traversal is over `xs`.
The latter change lets the callback rely on the traversal itself.
The true branch of `equalBy fewerChildren xs [s]` has the same problem
with an independent traversal, in either argument order and with
either `map` or `foldl`.

Tracing `factsAbout` in [Prove.hs](../src/Surface/Prove.hs) shows
the folded guard on `(i,0)` and the call to `map` on `(i,s)`. Replaying
a folded call requires every input to match a callback argument.
The zero has no position in `(i,s)`. The seed starts the callback
proof with no facts. With `null xs` the successful proof has
`FMinLength 0 1`.

The [single-argument bounds](../proofs/obligations.md#bounding-an-argument-from-the-result)
that work for `any` cannot establish this fact for `equalBy`. Its
result can be true or false when the first list is empty, depending
on the second list. A useful test for a more general rule is to keep
rejecting `head xs` after a failed comparison with a singleton.
An empty list also fails that comparison.

At `8c012a2` the seed [replayed guards](../experiments/guard-replay/README.md)
after a callback proof failed to extract a common length bound.
The [loop proof](../experiments/ProveCore.md#the-integrated-pass)
now keeps the caller's world for fixed captures. Trying the empty
case for `head xs` makes both arguments to the comparison known,
just as in the direct proof. A changing accumulator needs a separate
[proof of preservation](../proofs/obligations.md#rule-6).

### Slow check of a recursive Boolean postcondition

Testing explicit contracts exposed a separate slowdown. Checking this
module exceeded a three-second timeout both at `7795124` and after
adding the argument bounds.

```haskell
sample xs ensures \result -> result || nonempty xs
sample [] = True
sample (x:xs) = x && sample xs
```

Both versions finished within the timeout with `length xs > 0` in
place of `nonempty xs`. Keeping the original postcondition and
changing the last clause to `sample (_:xs) = sample xs` also worked.

The postcondition on a recursive call can expose a cell of its
argument. While unfolding `sample`, the prover correctly stopped
at a tail with just as many visible constructors as the input.
After returning, an unrelated binding prompted it to try the
same tail again, this time outside the unfolding limit. Each
repetition introduced another unknown tail.

The prover now [retries a folded call](../proofs/obligations.md#resuming-folded-calls)
only when its own arguments change. Both versions check in about
0.13 seconds locally, including startup and the prelude.

### What does a branch add?

The [reset counter](../examples/surface/ResetCounter.surface) tests
`fewerChildren emptyTree i`. It takes the addition branch when the right spine
of `i` is nonempty. Core takes its first arm on zero, so the generator
passes the source `else` arm first. The compiler can discard an arm
when the guard is constant, but both arms must type-check. Comparing
product types consumes work for every field, including shared fields
created by helper calls.

For a projection such as `fst (if c then (a,b) else (x,y))`, lower
the guard once and carry the projection into both arms. This emits
only the code for `c`, `a` and `x`. Delaying this step until lowering
also bounds the work of projecting from nested conditionals.

The parser closes completed `else` arms before handling the next
delimiter. Putting the delimiter cases inside that recursive traversal
produced 11,199,209 Core tree nodes for the parser adapter. Returning
the current expression and remaining stack to a separate delimiter
handler reduced that to 972,020.

### How much recursion can the bootstrap compiler justify?

The [first traversal rule](../self-host/Traversal.surface) checks a
two-argument helper with an empty case and a cons case. The cons arm
must pass the tail as the next value of the matched parameter.
Resolution records the case position and a path within the pattern.
This distinguishes a tail that shadows the original name from a call
on the unchanged input. Unrecognized recursion still returns unsupported.

The compiler checks the loop body against the current parameter types,
including the type of the next accumulator. It emits a tagged loop
with one fuel cell per list element and one for the empty case. This
works in either parameter order and permits nested traversals. General
termination checking and non-tail calls remain open.

### Projecting the tail of a nonempty list

While extending [traversal checking](../self-host/Traversal.surface),
we found that the seed at `cf9865c` lost evidence of structural descent
depending on which name referred to the same list. Save this as `Tail.surface`.

```haskell
step (_, (s,i)) = (s,f (forest i) s)
f xs a = case xs of
  [] -> a
  rest -> f (tailOrEmpty xs) (extendTree a (firstOrLeaf rest))
```

```sh
out=$(mktemp -d)
cabal run -v0 newlang -- build Tail.surface -o "$out"
sed 's/tailOrEmpty xs/tailOrEmpty rest/' Tail.surface > "$out/Alias.surface"
cabal run -v0 newlang -- build "$out/Alias.surface" -o "$out"
cmp "$out/Tail.core" "$out/Alias.core"
cmp "$out/Tail.cost.core" "$out/Alias.cost.core"
printf '[]\n[3,4]\n[2,0,1]\n' | cabal run -v0 newlang -- stream "$out/Tail.core" --state 2
```

The old seed rejected the original with “cannot bound the recursion”
and accepted the edit. In the second arm `rest` and `xs` denote the
same nonempty list. Either way, taking the tail removes one cell.
Both programs now produce identical Core and cost reports. The
outputs are `2`, `9` and `5`.

The [specializer](../src/Surface/Elab.hs) bound `rest` to a known
pair but projected `xs` separately, losing the [origin](../proofs/termination-and-fuel.md)
of the tail. It now records the two children under the matched
variable's IR name while processing the nonempty arm. A projection
through either name reuses the same child. Outside the arm,
`tailOrEmpty` alone cannot justify recursion because it leaves the
empty list unchanged.

### Boolean guards on list traversals

While adding `nonempty` and `null` to the bootstrap, we found a limit
in the seed at `0a76ab2`. Save this program as `Guard.surface`.

```haskell
step (_, (s,i)) = (s,f (forest i) s)
f xs a = if nonempty xs then f (tailOrEmpty xs) (extendTree a (firstOrLeaf xs)) else a
```

The seed reported “cannot bound the recursion”. It also rejected the
equivalent `if null xs then a else …`. It accepted this definition
of the same helper.

```haskell
f xs a = case xs of [] -> a; _ -> f (tailOrEmpty xs) (extendTree a (firstOrLeaf xs))
```

The [bootstrap](../self-host/Traversal.surface) recognizes a direct
test of the list parameter. In the nonempty arm the tail is a strict
child. The opposite arm must finish the traversal. Run the original
source through both compilers with these commands.

```sh
out=$(mktemp -d)
cabal run -v0 newlang -- build Guard.surface -o "$out"
cabal exec -- runghc -package=newlang -iself-host self-host/Bootstrap.hs \
  < Guard.surface > "$out/Bootstrap.core"
cmp "$out/Guard.core" "$out/Bootstrap.core"
printf '[]\n[3,4]\n[2,0,1]\n' | cabal run -v0 newlang -- stream "$out/Guard.core" --state 2
```

The outputs are `2`, `9` and `5`. Both compilers now agree on the same
source. [CoreGenTest.hs](../self-host/CoreGenTest.hs) compares the
emitted Core and execution for both predicates and both parameter orders.

The seed could already use either test to justify calling a partial
helper such as `pick (x:_) = x`. Structural descent also needs a record
of where the child came from. The [kernel](../src/Surface/Typed/Environment.hs)
turns the list into a Boolean and [`null`](../lib/Prelude.surface)
negates it. The seed's [descent analysis](../src/Surface/Descent.hs)
tracks the tested value and which Boolean result means it was
nonempty. Only that arm can use the projections as strict children,
even if they were computed before the guard.
The [seed regressions](../test/Main.hs) compare generated Core with
the explicit match and check that unsafe recursion still fails.

### Descent under a length comparison

Trying literal length bounds on recursive traversals exposed a
difference in the seed at `af848bb`. Save this as `Length.surface`.

```haskell
step (_,(_,i)) = ((),f (forest i))
f xs = if length xs >= 1 then f (tail xs) else xs
```

That seed rejected the recursion under §11.2 even though it accepted
the same guard on a nonrecursive call to `tail xs`. Changing only the
guard to `length xs > 0` made the recursion pass. The
[specializer](../src/Surface/Elab.hs) expresses `n >= 1` as the
negation of `lt n 1`. The [descent analysis](../src/Surface/Descent/Domain.hs)
already recognized `lt 0 n` as a nonempty test but missed the equivalent
empty test `lt n 1`.

`newlang check Length.surface` now succeeds. In `newlang ir Length.surface`,
`f` tests its parameter directly and recurses on its second field.
The [regressions](../test/Main.hs) compare the generated Core with a
list match. They also check that `length xs > 1` still takes the false
arm for a singleton, even though its true arm permits descent.

### Descent under a variable length bound

Trying a second argument as the stopping threshold exposed a gap at
`f241dae`. Save this as `Keep.surface`. The helper keeps the last
`n` elements, or all of them if the list is shorter.

```haskell
step ((n,_),(_,i)) = ((),keep n (forest i))
keep n xs = if n < length xs then keep n (tail xs) else xs
```

That seed rejected the recursion under §11.2 even though the same
guard justified `tail xs` alone. Using `1 < length xs` or adding a
redundant `&& nonempty xs` made the recursion pass.

The [descent analysis](../src/Surface/Descent/Domain.hs) now uses
the fact that `a < b` implies `b` is positive for any natural `a`.
Here that proves the list has a cell to consume. The false edge
leaves the list's shape open, so the generated code still compares
the lengths and can stop on a nonempty list.

`newlang check Keep.surface` now succeeds. The [regressions](../test/Main.hs)
check the returned suffix for both `tail` and `tailOrEmpty`, including
the false arm of `length xs <= n`. Recursing on the unchanged list still
fails, as does taking `tailOrEmpty xs` under `n <= length xs` since both
numbers could be zero.

### Descent under a positive computed bound

Testing equivalent guards in the bootstrap found another gap at
`8c012a2`. Save this as `AtLeast.surface`.

```haskell
step ((n,_),(_,i)) = ((),keep n (forest i))
keep n xs = if length xs >= n + 1 then keep n (tail xs) else xs
```

At that revision `newlang check AtLeast.surface` rejected the recursion
under §11.2. The equivalent `n < length xs` passed. The seed also accepted
the original guard on `tail xs` alone. Switching to `tailOrEmpty` still
failed, as did `n + 1 <= length xs` and the false arm of
`length xs < n + 1`.

The [specializer](../src/Surface/Elab.hs) negates `lt (length xs) (n + 1)`.
On the false edge of `lt a b`, the [descent analysis](../src/Surface/Descent/Domain.hs)
now takes the common consequences of a positive `a` or a zero `b`.
Addition rules out zero for `n + 1`, so the list has a cell.
The seed accepts the example and keeps the comparison at runtime,
since the helper must stop with up to `n` cells left. The weaker
guard `length xs >= n` still permits the empty list when `n` is zero.

The self-hosted compiler now handles the same example through its
[proof Core](../self-host/ProofCore.surface). The
[first-order translation](../self-host/Obligations.surface) preserves
the offset in `n + 1`. A non-strict lower bound on the other side of
that comparison now proves a cell. Rewriting just this guard to
`n < length xs` would miss the two-cell case `length xs >= n + 2`.
The [prototype](../experiments/proof-core/README.md) used a fixed
second argument. Production intersects the possible list ranks over
all recursive calls, which also handles the reversed argument order.

The [bootstrap tests](../self-host/StepChecks.hs) include a guard
split across two conditionals in either order. The seed's termination
check can reject those workers, so the tests use an independent suffix
calculation. A loop that leaves the list fixed and increments `n`
towards its length still needs a different measure. The bootstrap
rejects that plan as well as loops that make no progress at all.

One counterexample during migration was
`if m > 0 then map (\x -> x / m) ns else []`. The guard sees the
caller's `m`. The lambda reaches it through the saved caller in the
loop state. Using the runtime path for both identity and addressing
lost the proof. [FirstOrder](../self-host/FirstOrder.surface) keeps
the same input field inside `VOuter`, and lowering adds the runtime
prefix. Opaque values have a separate identity comprising a binding
site and a specialization frame. Using the site alone would risk
sharing evidence between two calls to the same helper.

The production change also shifts the cost of the compiler itself. Using
the same seed on `CoreMain.surface` immediately before and after the
restructuring gave the following counts.

| Representation | Before | After |
| --- | ---: | ---: |
| Expanded Core tree (`Core.Term.termSize`) | 49,853,160 | 41,998,401 |
| Distinct Core nodes (`Core.Text.dagSize`) | 321,660 | 346,675 |

Sharing makes the distinction significant. A consumer that stores the
graph has more distinct nodes to handle even though the expanded tree
is smaller. These counts alone do not predict execution time.

### Positive products as divisors

Adding division and remainder for the scanner's packed character classes
exposed a seed proof gap at `bb214e4`. Save this as `Product.surface`.

```haskell
step ((n,_),_) = ((),1 / ((n+1)*(n+1)))
```

That seed could not prove the divisor satisfied `Positive`. The same
failure occurred with `%`, or with `n*n` inside the positive arm of
`if n > 0`. The seed already accepted `2*(n+1)` and `n*n+1`.

The [prover](../src/Surface/Prove.hs) handles multiplication by a
constant with linear scaling. For two variable factors it introduces
a fresh natural and records the factors for polynomial equalities.
The prover now uses the same record to establish a lower bound of one
when both factors are positive. Checking at the point of use also covers
a product bound by `let` before the guard on its factors.

`newlang check Product.surface` now succeeds. The [CLI regressions](../test/cli/Typed.hs)
also check nested products and reject `(n+1)*n` without a guard,
since `n` can be zero.

### Recursion on two tails

Testing natural patterns on `length xs` exposed a gap in structural
descent at `9048837`. Save this as `TwoTails.surface`.

```haskell
step (_,(_,i)) = ((),f (forest i))
f xs = if length xs > 1 then f (tail (tail xs)) else xs
```

That seed rejected the recursion under §11.2. The same failure occurred with
`case length xs of 0 -> []; 1 -> xs; _ -> f (tail (tail xs))`.
Both guards passed the precondition checks for the nonrecursive expression
`tail (tail xs)`. Recursion passed with `nonempty xs && nonempty (tail xs)`.

The [descent analysis](../src/Surface/Descent/Domain.hs) records
nonemptiness of `xs` for the successful length comparison. Looking
back through right projections to that first strict step sufficed
for two total `tailOrEmpty` calls. But the second partial `tail` also
has a zero arm for a failed match, which has no projection path.

The seed now tries the [suffix rule](compiler.md#recursing-on-a-returned-suffix)
on the whole argument. Both arms return a suffix of the first tail,
including zero. `newlang check TwoTails.surface` now succeeds. The
[regressions](../test/Main.hs) check both guard forms, reject the second
partial call under `nonempty xs` alone and reject unguarded recursion
on two total tails, which makes no progress on empty input.

### Repeated constructor matches

Sharing [length tests](../self-host/Traversal.surface) between recursive
traversals and ordinary guards exposed a seed compilation cost at
`91a2ad0`. In [TypeCheck.surface](../self-host/TypeCheck.surface),
calling `spineTest` in the final catch-all clause of `guardFacts` made
the seed run out of memory. Checking `spineTest` first and matching the
other guards only on `Nothing` took about 14 seconds, close to the
13 seconds before adding the traversal rules.

This smaller example needs no imports or executable step. Save it as
`Tags.surface` and run `newlang check Tags.surface +RTS -s`. Move `End`
immediately after `Branch r r r` and repeat.

```haskell
data Expr r = Branch r r r | K0 | K1 | K2 | K3 | End
go (PackFix (Branch (PackFix End) x _)) = go x
go (PackFix (Branch _ (PackFix End) x)) = go x
go (PackFix (Branch x _ (PackFix End))) = go x
go _ = False
```

| Position of `End` | Elapsed | Maximum residency | IR conditionals in `go` |
| --- | ---: | ---: | ---: |
| Second | 0.19 s | 8.0 MB | 404 |
| Last | 5.03 s | 565 MB | 9,728 |

The timings are local runs without a store. For the counts, a separate
run with a fresh `--store` saved the specialized program for the
[interface check](../src/Surface/Typed/Verify.hs). The counts include
each `RIf` in the instance body and its nested branches.

For typed variants, [`constructorPat`](../src/Surface/Typed/Data.hs)
encodes successive alternatives as nested choices. Here the last
`End` has five layers tagged 1. [`matchRows`](../src/Surface/Elab.hs)
checks each layer structurally. Each failed zero or pair test can
compile the remaining rows again. When the next row tests another
field, those copies multiply. A fix needs to preserve first-match
order and the checks on malformed representations. Core numeric
equality only compares spine lengths. Reordering a public declaration
also changes the constructor encoding.

The [experiment](../experiments/constructor-matches/README.md) found
another 428,011 conditionals inside proof checks in the last-tag case.
The seed now skips the coverage proof for an explicit catch-all and
[shares the remaining clauses](compiler.md#sharing-the-remaining-clauses)
on failure of selected nested patterns. Both orders of `guardFacts`
check successfully. The bootstrap still checks numeric comparisons first.

### Recursion through a partial list helper

Adding guarded `head` and `tail` to the [bootstrap](../self-host/README.md#list-traversal)
exposed another termination issue in the seed at `de934a4`. Save this as
`Guard.surface`.

```haskell
step (_, (s,i)) = (s,f (forest i) s)
f xs a = if nonempty xs then f (tail xs) (extendTree a (head xs)) else a
```

That seed reported that no argument got structurally smaller. Changing
only `tail xs` to `tailOrEmpty xs` made it accept the loop. The same
failure occurred with `dropOne (_:rest) = rest` in place of `tail`.
A guarded call to `tail` outside recursion passed the nonempty check.

The [prelude](../lib/Prelude.surface) defines `tail` by matching a cons.
The [specializer](../src/Surface/Elab.hs) already reused the children
recorded by the guard for a direct projection. Matching the parameter
again in `matchRows` emitted a second conditional. Combining the smaller
child with the impossible empty alternative lost its origin.

For repeated matches, `matchRows` reuses the known pair for the same
variable. For Boolean guards, the descent analysis recognizes the repeated
test in the helper and uses the result of its reachable arm. Both paths
preserve checks on the children, so a single nonempty test cannot
justify a helper that requires two elements. The [seed tests](../test/Main.hs)
also check that assertions in the helper still run.

```sh
out=$(mktemp -d)
cabal run -v0 newlang -- build Guard.surface -o "$out"
cabal exec -- runghc -package=newlang -iself-host self-host/Bootstrap.hs \
  < Guard.surface > "$out/Bootstrap.core"
cmp "$out/Guard.core" "$out/Bootstrap.core"
printf '[]\n[3,4]\n[2,0,1]\n' | cabal run -v0 newlang -- stream "$out/Guard.core" --state 2
```

Both compilers return `2`, `9` and `5`. [CoreGenTest.hs](../self-host/CoreGenTest.hs)
compares the Core emitted from the same source for both Boolean guards
and a list case.

### How should the compiler emit a primitive?

The seed lowers `extendTree` through `prependLeaves` to Core addition. The [newlang implementation](../self-host/Arithmetic.surface)
builds the definition `swap ; repeat(go(succ))` from Appendix A. It
first writes the operations in postorder, then interns nodes in a loop
over those instructions. An earlier version called `intern` directly
at every node of a statically composed builder. That exceeded the
prover's case limit when checking `addition`. The loop keeps the builder
independent of the table lookup branches.

Interning shares the emitted nodes but repeated calls can still search
the entire table for each node of the definition. Keeping the addition
root in the lowering state cut the forecast for compiling 16 nested calls
from 2,494,157 to 199,853 arena instructions. Keep such references local
to the table that assigned them.

### Can the checker express the compiler's data?

Start with direct trees for binary expressions. For variable-arity
children, the checker rejects `Call (List Expr)` but accepts `Call Args`
with `data Args = Args (List Expr)`. The wrapper erases during compilation.
Alternatively, write `data ExprNode r = Var Nat | Call (List r)` and form
`Fix ExprNode`. The [expression example](../examples/surface/Expressions.surface)
uses the checked fold in [Recursion](../lib/Recursion.surface).

The [scoped traversal study](../experiments/scoped-traversal/README.md)
matched the Haskell compiler's free-name sets on parsed and linked
definitions. Use `Fix Expr` and `Fix Pattern` for the bootstrap parser's
output, with definitions and clauses parameterized by the expression type.
A visitor can then choose a different environment for each child at no
extra Core cost over direct recursion. Share interned names across the
module when building the dependency graph. For a single pass on serialized
input, walking the encoding directly was cheaper than decoding a typed tree.
For a typed view over that input, [pass the visitor into the reader](../experiments/child-origins/README.md)
and decode local definitions and case alternatives when visiting each
element. This preserves the child paths needed for structural descent.
The compiler can also [specialize an immediate match](../experiments/match-specialization/README.md)
inside the reader's branches. It retries only for recursive groups that
lack a bound. This gave the same measured visitor costs on the samples.
The resulting lists still need to be children of the input for this
structural argument to work.

The compiler now [propagates structural descent choices through incoming
calls](../proofs/termination-and-fuel.md), so both decoder variants that
exceeded the previous search limit compile.

A [compiler experiment](../experiments/fix-foundation/README.md) also
translated a scoped traversal over three mutually recursive sorts into
nested fixed points. Keep the public names for those sorts. Measure
peak space as well as time when comparing representations. Reserve node
IDs for data that benefits from sharing.

The [recursive data proposal](recursive-data.md) describes the available
`Recursive` and `Corecursive` interfaces. Use `LayerIso` when a pass
relies on both round trips. A fold needs only the reader.
The [nested field study](nested-recursive-fields.md) covers
the current wrapper technique and the deferred changes to field rules.

For a named tree with direct children, a [generated base functor](../examples/surface/TreeFolds.surface)
lets the same fold operate on either the named tree or an explicit
`Fix`. Project a single layer at a time. Converting a whole tree to
`Fix` first more than doubled peak space in the binary summation example.

### Can every pass finish safely?

[Spec §§3.7, 8 and 11](../spec.txt) allow a bounded compiler step.
Core expresses primitive recursive functions on naturals. A universal
evaluator for arbitrary Core terms would exceed that class. Compiling
syntax to code avoids that requirement. Bound any evaluation during
specialization or proof search. Represent pending parser actions,
substitutions and proof goals as data. Use structural recursion where
possible and explicit fuel for searches. Test chains of substitutions,
cyclic constraints, growing closures and proof exhaustion. A failed or
unfinished check must produce no executable.

Follow [the proof order](../src/Surface/ProofCache.hs) for dependencies,
obligations and termination. Preserve signed coefficients and integer
rounding when porting [linear feasibility](../src/Surface/Linear.hs).
Compare with [bounded exhaustive tests](../test/linear/LinearChecks.hs).
Keep compiler search limits separate from the fuel justified for loops
in the generated program. If a single request becomes impractical, test
bounded resumable passes with validated state and an overall host limit.

### Will a compiler-sized build fit?

The [specializer](../src/Surface/Elab.hs) unfolds non-recursive helpers.
Try `p0 x = extendTree x x`, `p1 x = p0 (p0 x)` and so on, with
`step (_, (s,i)) = (s, p1 i)` calling the last helper. At revision
`2725911`, going from `p4` to `p8` grew the step from 867 to 13,827
tree nodes. The `digits` predictor grew from 1,110 to 3,510 distinct
nodes, but traversing it as a tree visits over 3 million nodes.

Track source size, specialized statements, expanded and distinct Core
nodes, artifact bytes, build time and peak memory per stage. Measure
execution separately. Double the depth of helper chains and the number
of names in scope. Compare simple association lists against indexed
trees for symbol lookup and interning. If repeated unfolding dominates,
investigate sharing before increasing limits.

With the list traversal implemented, the bootstrap compiler has 3,991,999
step tree nodes and 39,865 distinct nodes. The standard `digits` predictor
has 805,892 distinct nodes but 4,646,015,647 tree nodes. Keep child IDs
through translation and simplification, count uses along both edges of a
pair, and bound intermediate demand masks during backwards analysis.
The [reproducer and measurements](../experiments/predictor-sharing/README.md)
cover both models under a 6 GiB virtual address limit.

This small scan validates each code point and counts it. Run from the
repository root with `newlang` and `jq` on the path.

```sh
out=$(mktemp -d)
cat > "$out/Scan.surface" <<'SURFACE'
scan n [] = Just n
scan n (x:xs) = case decodeNat x of
  Nothing -> Nothing
  Just c -> if isChar c then scan (n + 1) xs else Nothing

step (_, (_,i)) = (0, scan 0 (forest i))
SURFACE
newlang build "$out/Scan.surface" --model digits -o "$out"
for file in examples/counter.surface examples/tictactoe.surface lib/Prelude.surface
do
  jq -Rsc 'explode' "$file"
done > "$out/records"
newlang stream "$out/Scan.core" < "$out/records" || echo "Check for InstructionLimit above"
newlang stream "$out/Scan.core" --instructions 20000000 < "$out/records"
```

At revision `2725911`, the default arena accepted the counter and refused
the other two records with `InstructionLimit`. With 20 million instructions
per record it returned counts of 107, 5,159 and 15,928. This measures only
decoding and counting. The [single-file lexer](../self-host/README.md)
uses the host's exact pair count to validate all numeral spines together
and indexes the seed's Unicode classes. It handles counter and tic-tac-toe
within the default limit and Prelude at seven million instructions. The
[bundle experiment](../experiments/lexer-design/README.md#extending-validation-to-a-bundle)
checks how each additional field contributes to the count. Keep explicit
limits and record refusals when adding the parser and whole compiler
before choosing between larger sessions and incremental input.

## Regression policy

The [bundle checks](../self-host/README.md#bundle-checks) include a
`--cases` comparison against the seed. After adding the callback growth
check, a rebuilt compiler rejected all 36 invalid programs. Both growing
callbacks reached diagnostic 91. Previously each exceeded a 30-second
cutoff on the accelerated runner. Diagnostic parity remains separate.
For example, `bad_cyclic` gets a descent error for a recursive local
value where the seed reports use before initialization.

At that point 43 of 55 valid programs matched all 98 declared outputs
and the seed's saved states. Stages 2 and 3 had byte-identical replies
of 908,411 records. The previous compiler at `f13c1eb` produced the same
reply on those sources.

After the [assertion changes](#what-an-assertion-needs), 52 of 55 valid
programs matched on 117 steps. All 36 invalid cases still failed at
their recorded diagnostics.

After the [assembly change](#assembling-long-projection-paths), stages
2 and 3 produced byte-identical replies of 941,204 records on the
ordinary compiler bundle. All 41 runnable examples produced the same
replies as before the assertion changes, including the predictors.
The 328 execution and cost checks passed. The full comparison used the
temporary Core runner for the compiler and the Haskell evaluator for
the emitted programs.

With [split recursion](#split-recursion), 53 of 55 valid programs
matched on 119 steps. All 36 invalid cases retained their recorded
diagnostics. Only `ok_split` and `ok_fuel_join` changed replies across
the 91 fixtures. All 41 example replies stayed identical. Stages 2
and 3 and the previous self-hosted compiler produced byte-identical
replies of 942,753 records on the revised sources.

After [folding known lists](#checking-a-predicate-on-a-known-list),
only the reply for `ok_text_refinement` changed. The rebuilt compiler
matched 54 of 55 valid programs on 121 steps and rejected all 36
invalid programs at their recorded diagnostics. The 41 example replies
remained byte-identical. Stages 2 and 3 matched the previous compiler's
reply on the revised sources, all 944,943 records.

Allowing validated layer laws in the equation matcher closed the last
fixture gap. Only [`ok_layer_iso`](../test/cases/ok_layer_iso.surface)
changed its reply. All 55 valid programs matched the seed on 123 steps,
including saved state, and all 36 invalid programs retained their
recorded diagnostics. The comparison now requires every valid program
to pass. All 41 example replies stayed byte-identical and the 328
execution and cost checks passed. Using the temporary Core runner,
stages 2 and 3 and the previous compiler produced identical replies
of 945,687 records on the revised sources.

### Typed CLI comparison

The [typed suite](../self-host/README.md#typed-cli-comparison) includes
libraries with no `step`. Initially 15 invalid libraries got through
module verification and stopped only because the build needed an entry
point. `CircularMapping` exhausted the work limit. A check request now
stops after verification, so the comparison can distinguish successful
library checks from missing entry points without changing the source.

The suite tests [what clients can prove](#what-a-client-proof-can-see)
as well as kind checking, constructor slots, layer visibility and module
identity. The 15 cases now receive source errors, and `CircularMapping`
receives an invalid implementation diagnostic (69).

Two tests show why the diagnostic needs an owner. The law in
`ChangedChoice` switches the arguments of `paired`. The compiler first
has to prove the laws of the valid builder in `Builders`. Similarly,
`InverseLoop` tests whether recursion through `cata` terminates. Its
import `Flipped` provides a valid isomorphism that can make a tree
larger. A failure to prove the isomorphism tells us nothing about
whether the compiler detects that loop. Both tests initially failed in
their imports, so the comparison counted them as mismatches.

The first comparison after these fixes matched 385 of 453 source
checks. The temporary Core runner executed the rebuilt compiler. The
Haskell harness checked the requests against the running seed CLI suite
and evaluated the emitted programs.

| Expected behavior | First comparison | After the law and list fixes | Total |
| --- | ---: | ---: | ---: |
| Source error in the entry module | 266 | 268 | 268 |
| Successful check | 58 | 104 | 112 |
| Matching stream output and next state | 61 | 70 | 73 |

No invalid source was accepted. The rejection count measures where the
compiler reported an error. Review the logged diagnostic numbers and
seed messages separately to check the reasons. The matching streams
covered 796 steps. Of the 66 valid cases that failed, 27 needed a
nonempty list proof, 23 failed match coverage, 15 failed a law and one
failed a postcondition. A check and a stream on the same file count as
separate cases. The comparison exits with failure while differences
remain.

All 91 ordinary fixtures and 41 runnable examples retained their previous
replies, including the predictors. The 123 fixture steps and 328 example
execution and cost checks passed. Stages 2 and 3 produced byte-identical
replies of 971,726 records on the revised sources.

After [the product and layer changes](#products-and-nested-layer-patterns),
`ChangedChoice` reached its own invalid equation (99) and `InverseLoop`
reached the descent check (90). In `OnlyOneCommutes`, the diagnostic
moved from associativity to the intended commutativity law.
[Tracking lengths through recursive calls](#list-lengths-across-recursive-calls)
closed all 50 list and match coverage gaps. The rebuilt compiler matched
442 of 453 checks, including 824 stream steps. All previously matching
valid cases retained byte-identical replies. The ordinary fixtures and
examples also stayed byte-identical. Stages 2 and 3 agreed on all
997,346 records of the compiler and predictor.

[Proving functor laws](#proving-functor-laws) added `Layers`, `LayerTree`,
`Trees`, `Rows` and the 40 steps of `FunctionalChecks`. The comparison
then matched 447 of 453 checks, including 864 stream steps.
All previously matching typed cases, ordinary
fixtures and examples retained byte-identical replies. Stages 2 and 3
agreed on all 1,039,265 records of the compiler and predictor.

[Pointwise equality](#pointwise-equality) closed both checks for
`Equations`. Retaining the field types of named products added `Payload`
and moved the diagnostic in `WrongPayload` from associativity to the
intended left identity. All other typed replies, ordinary fixtures and
examples stayed byte-identical. Stages 2 and 3 agreed on all 1,040,402
records of the compiler and predictor.

That left three differences in 453 checks. `Distribute` needed
polynomial equality for `==`. `Transitive` needed Boolean observations
in the guards of a dictionary law. In `Properties`, replacing
`last (scanl (+) 0 xs)` with `sum xs` in a scratch copy let the entire
program compile. The [length proof](#list-lengths-across-recursive-calls)
now establishes nonemptiness in the original program.

The full comparison now passes all 453 checks. It matched 112 accepted
sources, 268 rejections in the intended module and 73 streams, including
output and next state on all 905 steps. Only these three typed replies
changed. The comparison still leaves the reasons for rejection to review.
For example, the seed reports a type mismatch for `NotBoolean`. The
self-hosted compiler uses diagnostic 99 both for a law whose result type
is wrong and for a law it cannot prove.

All 91 ordinary fixtures and 41 runnable examples kept byte-identical
replies, including predictors.
The 123 fixture steps and 328 example execution and cost checks passed.
Starting from a fresh seed build, stages 2 and 3 produced byte-identical
replies on the temporary Core runner, including all 1,050,529 records of
the compiler and predictor.

The [guarded equation check](#what-a-client-proof-can-see) preserved
all 453 outcomes and changed only the rejection of `CrossSort`, which
now identifies the ill-typed law before proof search. The new cases
in [FrontCheck](../self-host/FrontCheck.hs) distinguish the two checks.
Stages 2 and 3 agreed on all 1,052,780 records.

### Criteria for switching compilers

* Run [positive and negative cases](../test/cases), [typed CLI tests](../test/cli/Typed.hs),
  examples and the compiler sources through both compilers. Track unsupported
  cases separately. A negative test passes only if it reaches the intended
  check. When the reasons appear to differ, vary the example to isolate
  the rule. Check a valid neighbor as well. Matching diagnostic wording
  or numbering is unnecessary.
* Compare output **and next state** over streams, resumed states and
  malformed trees with exact sizes. For costs, run the existing
  [measurement checks](../test/Main.hs) against the emitted step under
  its own model. Different valid lowerings can have different costs.
* For each blocker, save a failing example, the rule or resource involved,
  a workaround and its measured cost. Try a library or compiler fix first.
  If the language must change, update the specification, proof arguments
  affected, seed compiler and positive and negative tests together.
  Rebuild from the seed and repeat the last passing milestone.
