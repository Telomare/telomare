# Predictor memory during the bootstrap build

## Measuring the graph passes

The [Core passes](../../docs/compiler.md#working-on-shared-core) now use
structural node IDs to translate a shared step and simplify the report.
To measure this independently of Surface specialization, generate the
shared step directly in Core. Each pair doubles the number of uses of
its child.

```sh
out=$(mktemp -d)
cabal build --offline lib:newlang
cabal exec --offline -- ghc -O1 -rtsopts -package newlang -outputdir "$out" \
  experiments/predictor-sharing/Probe.hs -o "$out/Probe"
for depth in 18 70
do
  awk -v n="$depth" 'BEGIN {
    print "a0 = snd ; snd"
    for (i = 1; i <= n; i++)
      printf "a%d = <a%d, a%d>\n", i, i-1, i-1
    printf "step = <a0, a%d>\n", n
  }' > "$out/Step.core"
  "$out/Probe" print "$out/Step.core" +RTS -s -M256M
done
```

With GHC 9.12.4.20261102, the depth-18 run allocated 26.8 MB cumulatively,
down from 387.4 MB at `6aacd6b`. Both produced 16,503 characters and
907 distinct predictor nodes. The depth-70 run allocated 49.2 MB and
printed 21,725 characters for 1,167 distinct nodes. The [regression
test](../../test/Main.hs) checks both the distinct and unfolded sizes.

I also used the same `CoreMain.core` input from the current bootstrap
for both versions. It has 8,573,594 logical nodes and 95,923 distinct
nodes. Running the print probe with a 64 MiB nursery and 4 GiB heap cap
gave the following results. Allocation is cumulative over the run.

| Print probe | Allocated | Maximum residency | Printed characters |
| --- | ---: | ---: | ---: |
| `6aacd6b` | 211.1 GB | 664 MB | 37,543,638 |
| Graph passes | 141.3 GB | 631 MB | 37,543,638 |

Both predictors contained 8,456,848,708 logical nodes and 1,961,868
distinct nodes. Sharing the lowered instructions and the code for
trimming loop state matters here. Several distinct Core expressions
can produce the same instructions or require the same mask.

## Earlier bootstrap measurements

The seed can build the experimental `self-host/CoreMain.surface` and its
standard predictor under a 6 GiB virtual address limit with either cost
model. Previously the default build wrote the step and ran out of memory
while producing the predictor. The CLI defaults to `reference`. The
standalone [probe](Probe.hs) always uses `digits`.

Measurements used GHC 9.12.4.20261102 on Linux, on the working tree based
on `f0cf88e` with list traversal in the self-hosted compiler. The baseline
used the same source programs before the seed predictor changes. Memory
figures below are GHC's total memory in use. A virtual address limit and a
GHC heap cap constrain different things.

## Reproduction

Run from the repository root. Use fresh output directories because a
failed build can leave an empty cost file.

```sh
cabal build exe:newlang lib:newlang
bin=$(cabal list-bin exe:newlang)
out=$(mktemp -d)
src=experiments/predictor-sharing
"$bin" build "$src/Tree12.surface" -o "$out" +RTS -s
```

The Tree12 example is self-contained. The following larger benchmark
requires the separate self-hosting work through list traversal, including
`self-host/CoreMain.surface` and its imports.

```sh
for model in reference digits
do
  (ulimit -v 6291456 && "$bin" build self-host/CoreMain.surface \
     --model "$model" -o "$out/$model" +RTS -s)
done
cmp "$out/reference/CoreMain.core" "$out/digits/CoreMain.core"
printf '%s\n' '(1,"step (_, (s, i)) = (i, s)")' | "$bin" stream "$out/reference/CoreMain.core"
```

The 602,872-byte step has 3,991,999 tree nodes and 39,865 distinct nodes.
It matches the baseline byte for byte.

| Standard predictor | Tree nodes | Distinct nodes | File bytes | MiB |
| --- | ---: | ---: | ---: | ---: |
| Reference | 5,585,319,837 | 808,007 | 14,376,283 | 799 |
| Digits | 4,646,015,647 | 805,892 | 14,404,244 | 756 |

The builds took 215 seconds for reference and 207 seconds for digits
while running concurrently with other checks. Each still allocated over
100 GB cumulatively, even though peak live data stayed below 300 MB.

Both files parse and print back identically. These measurements cover
building and serializing the artifacts. They don't establish how much
memory it takes to execute the compiler's predictor.

## Isolating the stages

[Tree12.surface](Tree12.surface) pairs identical subtrees at every level.
Truncate it after ten levels for a smaller example. The probe reads the
emitted step in a fresh process for each mode. Each row includes the work
of earlier stages. The print mode retains the predictor to count distinct
nodes, as the CLI does.

```sh
sed '/^p11 /,$d' "$src/Tree12.surface" > "$out/Tree10.surface"
echo 'step (_, (_,i)) = (i,p10 i)' >> "$out/Tree10.surface"
"$bin" build "$out/Tree10.surface" -o "$out"
cabal exec -- ghc -O1 -Wall -rtsopts -package newlang -outputdir "$out" \
  "$src/Probe.hs" -o "$out/Probe"
for mode in step translate simplify print
do
  "$out/Probe" "$mode" "$out/Tree10.core" +RTS -s -M256M
done
if test -f "$out/digits/CoreMain.core"
then
  "$out/Probe" print "$out/digits/CoreMain.core" +RTS -s -A32M -M1536M
fi
```

| Last operation on Tree10 | Tree nodes | Before (MiB) | After (MiB) |
| --- | ---: | ---: | ---: |
| Read the step | 4,099 | 6 | 6 |
| Count the unsimplified report | 7,069,734 | 6 | 6 |
| Count the simplified predictor | 7,069,704 | 211 | 6 |
| Print and count distinct nodes | 7,069,704 | 863 | 6 |

The baseline print measurement required lifting the 256 MiB heap cap.
On CoreMain, even the unsimplified report exhausted a 1,536 MiB heap.
The updated probe completes printing under that cap.

The original CLI results below use the default reference model. The
updated CLI built Tree12 in 13 MiB and emitted the identical 15,954-byte
predictor. The test suite pins its SHA-256 digest. The step and cost files
also matched the baseline for SumList, Uncons and ResetCounter with both
models and both schemas.

| Depth | Predictor tree nodes | Distinct nodes | File bytes | Before (MiB) |
| ---: | ---: | ---: | ---: | ---: |
| 6 | 446,664 | 847 | 15,402 | 49 |
| 8 | 1,771,272 | 857 | 15,586 | 191 |
| 10 | 7,069,704 | 867 | 15,770 | 850 |
| 12 | 28,263,432 | 877 | 15,954 | 3,410 |

## What went wrong

1. [Translation](../../src/Core/CostProgram.hs) generated fresh reports
   for repeated plans. The compiler now interns plans and trimming code
   by child IDs and shares common fragments across reports. Each use
   still charges the predicted program for executing that occurrence.
2. [Demand analysis](../../src/Core/Demand.hs) limited refinements relative
   to the initial demand. The initial mask and intermediate masks could
   themselves grow exponentially. Computing just the direct demand of
   one compiler loop exhausted a 1 GiB heap. The new limit allows 4,096
   splits per intermediate mask and retains the last completed mask or
   aggregate caps (spec B.6).
3. In a separate run over the 4,837 distinct reference loop bodies, group
   inference took about 80 CPU seconds and found 1,221 proofs. Testing
   only bodies smaller than 4,096 instruction nodes found 1,220 proofs
   in under a second. The compiler applies this cutoff only to one-shot
   bodies. The digits model already skips these. Both models still
   analyze both arms when proving a property of an enclosing loop (B.7).
4. Simplification, canonicalization and printing repeatedly expanded
   shared syntax. A [local memo table](../../src/Core/Sharing.hs) uses
   stable names to recognize previously visited nodes. A miss costs a
   traversal. Structural interning determines IDs and output order.
   The [printer](../../src/Core/Text.hs) propagates use counts from the
   root and renders each definition without repeatedly copying prefixes.

The two analysis limits trade precision for bounded work. A large loop
can get a looser space bound, which may affect plan selection or a space
ceiling. The predictor cache key is versioned separately from the unchanged
file format. At the time of these measurements the seed still traversed
occurrences of the input plan and the memo table could evict entries.
In the graph passes only the import cache can evict entries.
Context-dependent analyses and rewrites can still do more work than a
single traversal of the graph.
