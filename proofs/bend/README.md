# Machine-checked laws for Telomare

The [17 laws](LAWS.bend) cover the seven-form core, structural lowering,
early exit, fuel tests, Reference time and cumulative allocation. [PROOF.bend](PROOF.bend)
contains the proofs. They concern the Bend definitions. The comparison with
the production Haskell implementation is a separate, finite test.

## Run the checks

From the repository root on x86_64 Linux, run both the compiler and
proof checks, or just the proof check:

    nix flake check -L
    nix build .#checks.x86_64-linux.proofs --no-link -L

The [root flake](../../flake.nix) pins Bend 2.0.39 at the
[Classic Telomare revision](https://github.com/hhefesto/stand-in-language/blob/5eed6ad657b25d448cc71d935ddfb0852f964a65/flake.nix).
It builds the bundled BendTT kernel using Lean 4.35.0 from Bend's locked
nixpkgs, keeping the compiler's nixpkgs revision unchanged. The wrapper
sets BENDTT to that kernel. The default compiler build and Cabal tests
remain independent of Bend and Lean. The proof check uses Git-visible
Bend files and check.sh, so add new modules to Git before running Nix.

[check.sh](check.sh) requires a successful exit and ALL PROOFS CHECK from
`--verdict`. It then checks ten independent changes in temporary copies.
The checker must reject an open law, Drop returning its input, reversed
branches, a stale loop payload, a missing final test in the bound,
underpricing two, a zero width for constructed pairs, an omitted
fuel tail charge, a failure to pop frames during ascent and a mask merge
that uses the wrong child.
A tool failure or unexpected diagnostic fails the check.

For repeated checks during editing, build the tools once. The ignored
result-proof-tools link keeps the checker and kernel available locally.
Rebuild it if the pinned tools change.

    nix build .#proof-tools -o result-proof-tools

Then run the scripts directly from the repository root. Both scripts
use a fresh temporary home and read the working tree, including new files.
They do not invoke Nix. The comparison also requires runghc and the
compiler's Haskell dependencies.

    export PATH="$PWD/result-proof-tools/bin:$PATH"
    bash proofs/bend/check.sh
    bash proofs/bend/compare.sh

To check a single file or inspect the translated laws directly:

    bend proofs/bend/PROOF.bend --verdict
    bend proofs/bend/PROOF.bend -o /tmp/telomare.bendtt

Use `--check-only` for quick feedback. It can print the same headline
without the kernel check. Bend's bundled guide identifies translation to
BendTT as unverified. Review the emitted LAWS types alongside changes to
the statements. Keep unsafe and foreign dependencies out of the proof graph.

## What the verdict establishes

[Spec.bend](Spec.bend) models uncompressed logical trees. Drop denotes
Core.Term.Zero, Both denotes Pair and Then denotes Comp. The evaluator
takes the term first and explicit fuel second. Calls on subterms decrease
the first argument. A call on the same iterator decreases the second
argument, even if the state grows. The public eval supplies the first
projection of the input as fuel.

| Laws | Claim |
| --- | --- |
| iter_id, iter_zero | Identity iteration returns the seed. Zero iteration preserves it only on empty fuel. |
| zero_test, branch | The derived test and conditional select the zero-first arm exactly when the predicate returns zero. |
| guarded | An inactive state is a fixed point. Checking the new state's first field permits early exit with that whole state. |
| fusion | The tagged expansion of Repeat agrees with the machine carrying only the payload, for every body and input. |
| path_weight | At every position, [merging masks](Weights.bend) combines the individual weights by addition or maximum. |
| ascent | Counting down the frame stack applies the same continuation to each saved environment and answer, newest frame first. |
| lowering | [Structural lowering](Machine.bend) to binary sequencing and flag-controlled loops preserves every term's value. |
| trace_result, fuel_tests | [The loop trace](Budget.bend) gives the same answer as resume and tests fuel at most once per right-spine node plus one. |
| width_bound, price_bound | A strict power-of-two bound on a spine suffices for the two-head prefix pricing rule. |
| reference_bound | Any valid assignment of widths to events bounds Reference time and cumulative allocation. |
| schedule_valid, conservative_bound | Using each priced spine's full length as its digit allowance yields a valid bound on all inputs. |
| loop_charges | Loop charges agree with a separate one-step recurrence, including exhaustion, stopping and continuation. |

The guarded proof uses induction on arbitrary tree fuel. The payload lemma
relates a state that still holds a flag to the payload carried by the fused
loop. An atom body result gives two zero projections. Exhaustion after a
continuation costs one final test. A stop on the last trip skips that test.
This count concerns the outer driver alone. Body calls, split charges,
decrements, construction and nested loops have their own costs.

## Scope of the resource proofs

[Charges.bend](Charges.bend) builds an event tree from reference instructions
and exact logical values. A stopped loop contributes the test, body and
splits. Only a continuation contributes the explicit fuel tail, construction
of the next input and subsequent iterations. On exhaustion the final test
and input split still count. A split can create a compressed numeral, even
when the split itself has no instruction charge. Explicit snd costs at least
one time unit. Time and cumulative allocation use the same events, with
different prices.

Measurement recognizes entire zero spines and counts binary digits by
halving. Prediction inspects only the first two heads and uses a supplied
width for longer candidates. Each event has a local width d that must
satisfy spine length < 2^d. Halving the spine preserves the strict bound
with one fewer digit. Structural induction over the event tree then
lifts the pricing inequality to complete executions, including nested loops.

The unconditional bound uses a deliberately loose schedule computed from
the logical events. For example, a numeral 16 can be charged 16 units
where measurement charges 5. This construction shows that the width
hypotheses can be met. It makes no efficiency claim and does not establish
that [Core.CostProgram](../../src/Core/CostProgram.hs) propagates valid
widths. The model assumes identical control decisions from exact values.
It does not model live heap identities, peak space, Digits or arena costs.

## Correspondence with Haskell

[Fixtures.hs](Fixtures.hs) compares 19 terms on 17 inputs. It uses the
[same literal interpreter](../../test/Literal.hs) as the compiler tests,
the ordinary evaluator, saved and reloaded terms, intrinsic execution,
simplification and the flat arena machine. Cases include nonnumeral fuel,
composition reassociation, an almost matching guard and atom outputs.
It also checks the fused instruction shape. Huge fuel is tested separately
in [the core suite](../../test/Main.hs), where literal execution is infeasible.

For each case the generator emits four closed Bend equalities. One translates
the reloaded seven-form term. The second translates the actual instructions
selected by `compile False`, representing KSeq by binary composition and
the empty sequence by Pass. Both must compute the literal Haskell answer.
Two more compare modeled time and allocation with the exact Haskell
[Reference machine](../../src/Core/Cost.hs) on the unwrapped term.
The Haskell harness also puts each input in an annotated step boundary
and checks the generated report against measured time, peak space and
allocation for that wrapped step. All 323 cases passed.

In temporary copies, changing Haskell's Iter Id to
return the first projection and changing Bend's First to return the second
each caused a comparison failure.

The universal lowering proof covers the structural compiler in Machine.bend.
The optimization laws cover individual transformations. Combining them
does not prove Haskell's pattern recognition, instruction selection order,
serialization, native intrinsics, or memory management. Machine.back
specifies value selection only. Budget and Charges separately model
driver tests and the charges of selected events.

## The compiler's own output

[artifact/](artifact/README.md) proves laws about a program the compiler
wrote, not about the model alone. `telomare compile FILE --emit bend`
writes a step's Core as a module over Spec.bend. The checked-in
[Counter.bend](artifact/Counter.bend) is examples/counter.tel, and
the CLI test fails if the compiler's output stops matching it. Five laws
say what its `add` and its step compute, for all inputs. check.sh runs
[artifact/check.sh](artifact/check.sh), which also checks that six
changes to the program, a law or a proof are rejected.

## Roadmap

1. **Checker and control flow completed.** Keep the root flake’s proof check
   and negative controls alongside changes to [spec §§3 and 6](../../spec.txt).
2. **Compiler correspondence started.** Add a checked relation between the
   actual selected instruction tree and the source. Start with composition
   normalization and prefix recognition, then add per-intrinsic obligations.
   The fixture translator and the correspondence between the models and
   Haskell remain trusted.
3. **Resource bounds in progress.** Next connect the width hypotheses
   to initialWidth, pairWidth and splitD using the representation lemmas in
   [resource prediction](../resource-prediction.md) §3. Prove the generated
   predictor follows the same events, starting with the loop accumulator.
   For peak space model shared roots, compressed numerals and retained frames.
   Treat Digits and arena operations separately.
4. **Surface guarantees open.** Formalize [invocation and transition counts](../termination-and-fuel.md)
   under explicit rank-decrease hypotheses. Core termination alone allows
   too little fuel. Then tackle [linear arithmetic](../linear-arithmetic.md)
   and [surface obligations](../obligations.md) one rule at a time.
