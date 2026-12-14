# Machine-checked laws for newlang

The [nine laws](LAWS.bend) cover the seven-form core, structural lowering,
early exit and the number of fuel tests in a single loop. [PROOF.bend](PROOF.bend)
contains the proofs. They concern the Bend definitions. The comparison with
the production Haskell implementation is a separate, finite test.

## Run the checks

From the repository root on x86_64 Linux:

    nix flake check "path:$PWD/proofs/bend" -L

This independent [flake](flake.nix) pins Bend 2.0.39 at the
[Telomare revision](https://github.com/hhefesto/stand-in-language/blob/5eed6ad657b25d448cc71d935ddfb0852f964a65/flake.nix).
It builds the bundled BendTT kernel with Lean 4.35.0 from the locked
nixpkgs, then runs the verdict with an empty home directory. Using
BENDTT avoids the automatic kernel bootstrap, which asks for Lean 4.34.0.
The compiler flake and Cabal builds do not need either tool.

[check.sh](check.sh) requires a successful exit and ALL PROOFS CHECK from
`--verdict`. It then checks five independent changes in temporary copies.
The checker must reject an open law, Drop returning its input, reversed
branches, a stale loop payload and a missing final test in the bound.
A tool failure or unexpected diagnostic fails the check.

For the implementation comparison, use a shell with runghc and the compiler's
Haskell dependencies. The following commands also set up direct proof editing:

    model="path:$PWD/proofs/bend"
    export BENDTT="$(nix build "$model#kernel" --no-link --print-out-paths)/bin/bendtt"
    export PATH="$(nix build "$model#checker" --no-link --print-out-paths)/bin:$PATH"
    bash proofs/bend/compare.sh
    bend proofs/bend/PROOF.bend --verdict
    bend proofs/bend/PROOF.bend -o /tmp/newlang.bendtt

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
| lowering | [Structural lowering](Machine.bend) to binary sequencing and flag-controlled loops preserves every term's value. |
| trace_result, fuel_tests | [The loop trace](Budget.bend) gives the same answer as resume and tests fuel at most once per right-spine node plus one. |

The guarded proof uses induction on arbitrary tree fuel. The payload lemma
relates a state that still holds a flag to the payload carried by the fused
loop. An atom body result gives two zero projections. Exhaustion after a
continuation costs one final test. A stop on the last trip skips that test.
This count concerns the outer driver alone. Body calls, split charges,
decrements, construction and nested loops have their own costs.

## Correspondence with Haskell

[Fixtures.hs](Fixtures.hs) compares 19 terms on 14 inputs. It uses the
[same literal interpreter](../../test/Literal.hs) as the compiler tests,
the ordinary evaluator, saved and reloaded terms, intrinsic execution,
simplification and the flat arena machine. Cases include nonnumeral fuel,
composition reassociation, an almost matching guard and atom outputs.
It also checks the fused instruction shape. Huge fuel is tested separately
in [the core suite](../../test/Main.hs), where literal execution is infeasible.

For each case the generator emits two closed Bend equalities. One translates
the reloaded seven-form term. The other translates the actual instructions
selected by `compile False`, representing KSeq by binary composition and
the empty sequence by Pass. Both must compute the literal Haskell answer.
The 266 cases passed. In temporary copies, changing Haskell's Iter Id to
return the first projection and changing Bend's First to return the second
each caused a comparison failure.

The universal lowering proof covers the structural compiler in Machine.bend.
The optimization laws cover individual transformations. Combining them
does not prove Haskell's pattern recognition, instruction selection order,
serialization, native intrinsics, or memory management. Machine.back
specifies value selection only. Use the explicit trace for driver counts.

## Roadmap

1. **Checker and control flow completed.** Keep the independent Nix check
   and negative controls alongside changes to [spec §§3 and 6](../../spec.txt).
2. **Compiler correspondence started.** Add a checked relation between the
   actual selected instruction tree and the source. Start with composition
   normalization and prefix recognition, then add per-intrinsic obligations.
   The fixture translator and the correspondence between the models and
   Haskell remain trusted.
3. **Resource bounds started.** The fuel-test result justifies the extra
   test in the simulation budget. Next follow [resource prediction](../resource-prediction.md)
   §§2–4. Extend each trace event with split, body, tail and construction
   charges. Prove a one-step inequality under explicit local bounds and
   lift it by fuel induction. For peak space model shared roots, compressed
   numerals and retained frames. Treat Digits and arena operations separately.
4. **Surface guarantees open.** Formalize [invocation and transition counts](../termination-and-fuel.md)
   under explicit rank-decrease hypotheses. Core termination alone allows
   too little fuel. Then tackle [linear arithmetic](../linear-arithmetic.md)
   and [surface obligations](../obligations.md) one rule at a time.
