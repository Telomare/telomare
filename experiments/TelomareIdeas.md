# Telomare ideas after Form

Comparison of newlang at `e29462a` with [Telomare at 5eed6ad](https://github.com/hhefesto/stand-in-language/tree/5eed6ad657b25d448cc71d935ddfb0852f964a65).
The two-phase specialization is integrated in [Surface.Lower](../src/Surface/Lower.hs#L525). It leaves the seven constructors, evaluator and termination prover alone.

## Split descent from unwinding

Consider `total (x : xs) = x + total xs`. After reaching the empty list there is no path back to recursive descent. Every pending call just adds its saved head. The general machine checks a mode on each step and stores a continuation identifier in each frame. Both choices are predictable here.

Telomare's [build.top.at](https://github.com/hhefesto/stand-in-language/blob/5eed6ad657b25d448cc71d935ddfb0852f964a65/closer/Expr.bend#L221) keeps each argument on the way down and reconstructs the return computation on the way up. [The experimental patch](TwoPhase.patch) uses newlang's existing saved variables and fuel analysis instead.

* Select a single function with one continuation, at most one recursive call along any path through its body, and no join frames. Keep the general lowering elsewhere.
* Run `Repeat down` on arguments and frames with the existing bound on invocations. A tail call replaces the arguments. A non-tail call also pushes the saved variables. The base case stops with the frames and result.
* Run `Pair Fst Id >>> Iter up >>> Snd`. The stack supplies both the count and the frames. Each step pops one frame and runs the unique continuation with the current result.

The proof obligation is small enough to isolate. For at most N invocations there are at most N−1 pushes. Removing the mode and frame tags should preserve each descent step. At the base, the pending continuations occur in reverse call order. The call-count restriction rules out another recursive call while returning. Induction on the stack then gives the same result as ordinary returns. Even an empty saved tuple adds one to the logical right spine when pushed. This argument assumes sufficient fuel as in [the lowering proof](../proofs/termination-and-fuel.md). The [Bend ascent law](../proofs/bend/LAWS.bend) now covers the unwind step for arbitrary continuation terms.

## Measurements

Mixed lists of length 128 cycle through 1, 2, 3, 4. Each cell shows current → split.

| Workload | Arena instructions | Fresh cell upper bound | Digits peak | Portable predictor work |
|---|---:|---:|---:|---:|
| [Sum](../examples/sumlist.surface) | 4,777 → 2,837 | 1,031 → 643 | 468 → 396 | 10,246,349 → 4,843,903 |
| [Map](../test/cases/ok_induct_map_length.surface) | 4,905 → 2,965 | 1,161 → 773 | 500 → 460 | 9,058,655 → 4,004,057 |
| [Higher-order pipeline](../test/cases/ok_hof.surface) | 29,690 → 21,962 | 5,668 → 3,920 | 1,322 → 895 | 56,730,116 → 34,961,090 |

[All 30 paired cases](TwoPhaseStudy.csv) include all-zero lists and lengths 0, 1, 8, 32 and 128. No recorded metric increased. Arena counts come from the forecast. Digits work, including work to run the portable predictor, uses abstract units. Wall time and compiler memory remain unmeasured. For each variant the prepared and portable predictions agreed and covered the measured Digits work and peak.

Five of 26 positive test programs produced different terms (`ok_hof`, `ok_induct`, `ok_induct_arithmetic`, `ok_induct_map_length`, `ok_pick`). [The harness](TwoPhaseStudy.hs) compared both lowerings in the evaluator and flat arena machine on 59 state-threaded annotated inputs, 650 additional cases (65 trees through five pairs × two states × five changed programs), and the 30 workloads. All agreed. The baseline supplies the expected result for this differential check.

Integration added regression cases for mixed tail and non-tail branches and zero saved variables. The integrated compiler reproduced all 30 paired measurements. The count and state can both advance over the same numeral. [LinkFuel](LinkStudy.md) already exploits exactly this relationship for accounting. The compiler now distinguishes the entry layout from the private stack.

## Other candidates in priority order

1. **Preserve sharing during compilation.** Telomare's [Link](https://github.com/hhefesto/stand-in-language/blob/5eed6ad657b25d448cc71d935ddfb0852f964a65/impl/Link.bend) keeps named definitions. Newlang already [interns terms](../src/Core/Text.hs#L29) for printing, but visits children before looking up a node. The [survey](TelomareSurvey.csv) shows that the reference predictor for shapes has 2,822,749 tree nodes and 5,092 distinct canonical terms. For tree the counts are 4,911,962 and 8,903. Try building predictors with shared node IDs and memoizing compilation per ID. Measure build allocations and time, and check that matching across definitions still recognizes primitives, branches and Repeat. A size ratio alone gives no speedup estimate.
2. **Track how often results use each input path.** Telomare's [weighted masks](https://github.com/hhefesto/stand-in-language/blob/5eed6ad657b25d448cc71d935ddfb0852f964a65/impl/Telomare.bend#L165) add weights for pairing and take maxima across alternatives. Swapping children uses each subtree once, while pairing two copies of the input uses each twice. Try a sufficient test for loop bodies whose logical output size is at most input size plus g. For n trips the growth is at most n × g. This could complement demand analysis in the size pass. Logical pairs do not directly bound peak live storage in the compressed representation.
3. **Test a path without constructing its value.** [Telomare's isp](https://github.com/hhefesto/stand-in-language/blob/5eed6ad657b25d448cc71d935ddfb0852f964a65/impl/Telomare.bend#L420) suggests fusing a right projection used only for a tag test. On a numeral n the right child is nonzero exactly when n > 1. This can avoid allocating a wide predecessor. The five example steps contain only 15 such projections, all in shapes and tree. Profile dynamic hits and operand widths before changing arena instructions, forecasts and admission.
4. **Defer parallel execution.** Telomare's [planner](https://github.com/hhefesto/stand-in-language/blob/5eed6ad657b25d448cc71d935ddfb0852f964a65/impl/Telomare.bend#L916) considers expensive independent branches. Dynamic iteration makes syntactic size a weak scheduling signal here. Even disjoint input paths can share physical cells, complicating concurrent collection.

## Reproduction

From the project development shell, run the following. The first script compiles the baseline lowerer from Git alongside the working tree. The CSV labels the historical baseline as current and the integrated compiler as split. The survey numbers above refer to the baseline revision. The [survey](TelomareSurvey.hs) counts static sites before slot assignment, including loop flags as tag uses.

```sh
bash experiments/run-two-phase.sh > /tmp/two-phase.csv
runghc -XGHC2021 -Wno-x-partial -isrc -iarena experiments/TelomareSurvey.hs > /tmp/survey.csv
```
