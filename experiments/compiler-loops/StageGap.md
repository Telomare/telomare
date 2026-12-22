# Why is native BuildMain faster at stage 1?

The seed branches directly on a list to distinguish empty from nonempty.
Before the zero-test optimization, the self-hosted compiler often
compared the length of the entire right spine with zero. Matching
successive tails of a list then took quadratic time. A second cost is
constructing pairs through the C runtime on every iteration.

## Holding the input fixed

I ran one frozen CheckedCounter request (version 4, 295,868 bytes) through
three standalone compilers built from the same sources. Each run started
a fresh process with three million cells. Times are medians of three
runs pinned to one CPU on x86-64 Linux with GCC 16.2. All three produced
the same 7,784-byte reply, including the machine code and relocations.

| How BuildMain was compiled | Stock runtime | Two zero comparisons bypass the scan |
|---|---:|---:|
| Haskell seed to native (stage 1) | 0.43 s | untested |
| Self-hosted compiler to Core, then Haskell to native | 2.96 s | 0.66 s |
| Self-hosted compiler to native (stage 2) | 2.74 s | 1.46 s |

The middle row keeps the optimizing backend used by the seed. Switching
to that backend alone left the slowdown intact. It also uses a different
register layout with size metadata, so the two self-hosted rows do not
isolate register allocation.

## List matching

[Elab](../../src/Surface/Elab.hs) uses `branchIf a` for the empty/pair
split. [Match](../../self-host/Match.surface) emits `EqNat x 0` for
`[]` via `negateTest` and `LtNat 0 x` for a cons. The general
[native primitive](../../runtime/c/newlang_arena.c) follows the right
spine before comparing lengths. The arena represents zero uniquely.
Either comparison can therefore return a Boolean from a single test of
the value, including on an ordinary pair or a multiword numeral.

I counted ordinary pairs visited by `spine_of` inside `nl_x86_prim2`.
The [runtime experiment](runtime-zero.patch) bypasses the two scans
above. It leaves multiplication and every pair construction unchanged.

| Stage 2 primitive | Original links visited | After zero tests |
|---|---:|---:|
| Equality | 1,112,554,293 | 752,735 |
| Less than | 54,494,872 | 0 |
| Multiplication | 27,641,239 | 27,641,239 |

Matching the indices in [X86.reachable](../../self-host/X86.surface)
to the specialized instances located 214 million of the equality visits
in one `Prelude.length` instance, 213 million in `Prelude.traverseMaybe`,
162 million in `Scanner.scan` and 135 million in `Prelude.map`.

A small reproducer is `step (_, (_, PackFix xs)) = (0, length xs)`.
Use lists of ones, since lists of zeros are already encoded as numerals.
The stock self-hosted emitter took 0.03, 0.14 and 0.56 s on 8,000,
16,000 and 32,000 elements respectively. The [emitter experiment](stage-zero.patch)
took 0.01 s on 32,000 elements. It emits TEST, SETcc and MOVZX for
comparisons with a literal zero. It also handles equality with zero
on the left. It uses the unmodified runtime.

## Pair construction

The stage 2 benchmark made 67,770,798 calls to `nl_x86_cons`. The
[seed backend](../../src/Backend/X86/Codegen.hs) emits common pair
allocations inline. The self-hosted emitter calls a helper which
constructs a context and passes it by value to `cons_val`. A sampling
run put about 32% of stage 2 samples in these two functions. The GCC
`-O2` assembly copies that context onto the stack on every call.

After the runtime zero tests, forcing GCC to inline `cons_val` alone
took 1.41 s. Inlining both `cons_val` and `allocate_cell` took 0.84 s.
Simply compiling the runtime and host at `-O3` took 0.72 s. With the
original comparisons, `-O3` alone took 2.13 s. The compiler flags
affect several helpers, so attributing the whole gain to pair
construction would overstate the evidence.

## Which change should we make?

The newlang emitter now handles zero comparisons directly. This fixes
the quadratic example, needs no cache or new ABI and reduced BuildMain
from 35,502,467 to 34,706,621 instruction bytes. The altered emitter
passed the native checks and all 41 runnable examples (287 outputs).
Consider lowering zero comparisons to a branch in the shared machine
later if changing emitted Core and predictor identities is acceptable.

| How stage 2 handles zero | Runtime at -O2 | Runtime at -O3 |
|---|---:|---:|
| General comparison | 2.74 s | 2.13 s |
| C helper checks zero | 1.46 s | 0.72 s |
| Emitter selects a zero test | 1.47 s | 0.69 s |

The table uses the frozen native request. On the original Core and
digits request, three more runs per variant gave medians of 0.44 s
for stage 1, 2.90 s for stage 2 and 0.70 s for the experimental emitter
with the runtime at `-O3`. All 44,443 reply bytes matched. These are
standalone timings excluding CLI startup and output packaging.

On a full BuildMain rebuild through the CLI with 240 million cells,
the runtime experiment took 61.09 s and the emitter experiment took
58.46 s, both at `-O3`. The earlier stock run took 183 s. These are
single runs including ELF packaging. All three objects were identical.
For the emitter experiment, the patched compiler compiled the **original**
BuildMain sources. The result runs faster while still emitting stock
code. Rebuilding directly from the patched sources would also change
the compiler's output.

The remaining gap needs a fresh profile. Test the small change to
runtime optimization flags on other C compilers before committing
to a larger inlined allocator in the emitter.

## Integrated result

After rebuilding BuildMain from the updated sources, the median time
for the Core and digits request fell from 3.06 s to 1.68 s in three
alternating runs per compiler on one CPU. Both runtimes used `-O2`.
All reply bytes matched. In the native request the emitter eliminated
the same spine visits as the experimental runtime checks. The remaining
752,735 equality visits came from other comparisons. On 32,000 ones
the length test fell from 0.57 s to 0.01 s.

## Reproduce

With current sources, `stage2` already includes the emitter change.
Setting `EMITTER=1`
reverses the patch in a temporary copy to produce the `previous`
baseline. Both compilers then implement the current source program,
so their complete replies can still be compared.

Run [stage-gap.sh](stage-gap.sh) from the repository root on x86-64
Linux. It needs GNU time, a C compiler and trusted artifacts from the
[same sources](../../docs/self-hosting.md#reproducing-the-native-self-build).
The fourth argument is one text request, which can also be captured
using a forwarding script. Use an available CPU in place of 5.

```sh
work=$(mktemp -d)
export FIRST="$PWD/dist-newstyle/self-hosted/BuildMain-stage1"
export REQUEST="$work/request"
cat > "$work/capture" <<'SH'
#!/bin/sh
tee "$REQUEST" | "$FIRST" "$@"
SH
chmod +x "$work/capture"
newlang compile examples/surface/CheckedCounter.surface --compiler "$work/capture" \
  --emit obj -o "$work/app.o"
EMITTER=1 taskset -c 5 experiments/compiler-loops/stage-gap.sh "$work/runs" \
  "$FIRST" dist-newstyle/self-hosted/BuildMain.o "$REQUEST"
```

The stage 2 object must export `nl_main_native_prog`. To make it from
stage 1 use `newlang compile self-host/BuildMain.surface --compiler "$FIRST"
--compiler-cells 240000000 --emit obj --name nl_main -o "$work/stage2.o"
+RTS -A128m -M4G -K1G`. The optional fifth argument is an object built
from the self-hosted Core step with the same symbol prefix. Omit
`EMITTER=1` to skip two compiler builds. Set `RUNS` to change the default
three samples. Timing rows give variant, elapsed seconds, user seconds
and peak RSS in KiB. The script only patches private source copies.
