# Where should the self-hosted compiler intern names?

**Carry the defining module and binding in a closure.** At `9edbcbb`,
the linker already finds both. The specializer discards much of that
work by looking up the module for each expression's requirements,
looking it up again for pattern coverage, and looking up the target
again when applying a closure or compiling a queued instance.

Keeping these references halved the number of recursive calls to
`Order.compareList` during a self-check. Numeric IDs for specialization
keys had a much smaller effect. Keep source spellings for diagnostics,
interface order, names of emitted instances and local binders. These
experiments leave the lexer and the surface language alone.

## What changed

The first two controls each start from `9edbcbb`.

* [One lookup](lookup.patch) reuses the result of the target membership
  test in `resolveName` when creating a closure.
* [Graph ranks](graph.patch) interns each vertex at its lexical rank
  before computing strongly connected components. This preserves root
  order, including the order of independent declarations. Constructing
  the table and translating edges costs almost as much as it saves.

The next three patches are cumulative.

1. [Direct references](01-references.patch) includes the one-lookup
   change. Source closures carry the scope and occurrence-indexed
   requirements of their defining module. Named closures retain the
   binding and recursion flag. Specialization keys still use the same
   spellings. The prototype reserves a module number for the next test.
2. [Numeric keys](02-keys.patch) assigns a number to each linked function.
   Specialization and recursion growth checks use numbers for source
   modules and resolved functions. Separate tags distinguish generated
   owners and deferred references. Local function sites still use their
   source positions and names.
3. [Global slots](03-globals.patch) also translates visible function
   names to slots during linking. The module gets a second view of its
   terms, pointing into a numeric target table. Every imported function
   pays this cost even if it is never called.

## Measurements

The first-order profile counted entries to `Order.compareList`,
including recursive calls and the end of a list. The seed compiled
each candidate's `BuildMain` to erased first-order code. A temporary
interpreter ran each on the same two inputs with the full library.
The small input builds `step = snd`. The larger one checks the
compiler sources at `9edbcbb` without emitting Core.

| Variant | Small build | Compiler check |
| --- | ---: | ---: |
| Baseline | 729,698 | 45,849,249 |
| One lookup | 682,669 | 40,927,798 |
| Graph ranks | 564,451 | 45,378,886 |
| Direct references | 586,877 | 22,751,306 |
| Numeric keys | 584,386 | 22,114,827 |
| Global slots | 581,115 | 18,731,652 |

The second measurement counts **all executed register instructions**
in the [Core runner](../../docs/self-hosting.md#core-self-build).
The self-hosted compiler at `9edbcbb` built each candidate. For
comparison with the [previous measurements](../../docs/self-hosting.md#where-the-compiler-spends-its-time),
each then built the same frozen bundles from `55f6674`, including the
step and digits predictor. The counts measure compiler work. Elapsed
time varies with machine load.

| Variant | Factorial, empty Prelude | Change | Gcd | BuildMain |
| --- | ---: | ---: | ---: | ---: |
| Baseline | 36,839,701 | 856,628,659 | 777,082,871 | 31,552,255,699 |
| Direct references | 36,817,854 | 841,081,825 | 763,874,883 | 29,093,398,674 |
| Numeric keys | 36,811,147 | 839,890,906 | 762,674,490 | 28,896,177,374 |
| Global slots | 36,851,526 | 841,266,323 | 764,489,147 | 28,689,069,940 |
| Production direct references | 36,812,793 | 839,421,143 | 762,471,513 | 28,956,351,434 |

All three prototypes and the production implementation matched the
baseline replies byte for byte on those four inputs. Both versions
with direct references and text keys also reproduced themselves exactly
(1,070,817 records for the prototype and 1,070,412 for production).
Both matched all 479 typed cases, 91 source fixtures and 41 examples.
Neither numeric variant ran that broader comparison.

## What to keep

Direct references reduced work by 7.8% on the compiler, 1.8% on
Change and 1.7% on Gcd. Numeric keys saved another 0.7% on the
compiler relative to direct references. Global slots saved a further
0.7% on that build but increased work on each smaller input. Together
the two tables add little value for their complexity.

Numeric keys introduce two ways to represent the same function
during linking. In particular, generated
layer operations refer to `Prelude.deriveMap` before resolving it.
Keep the text key stable across that transition.

The [production implementation](../../docs/self-hosting.md#should-the-compiler-intern-names)
removes the experimental module number. It carries the inferred type
alongside the binding and explicitly defers the generated reference
until the completed Prelude is available, even in a module that shadows
`deriveMap`. It checks for proof-specific models in `resolveName` before
capturing a binding. An equation or an opaque type can give a function
a different meaning in a different proof.
The [shadowing case](../../test/cases/ok_layer.surface) and the
[layer laws](../../test/cases/ok_layer_iso.surface) exercise these paths.

## Trying the patches

From the repository root, make a separate copy of the compiler.
Apply the numbered patches in order, stopping after the variant
you want to build. For either control use a fresh copy and apply
just its patch.

```sh
work=$(mktemp -d)
git archive 9edbcbb self-host | tar -x -C "$work"
for patch in experiments/name-interning/0*.patch
do
  (cd "$work" && git apply -) < "$patch"
done
```

Use the [CLI](../../self-host/README.md#using-the-cli) for an independent
comparison with a fixed saved compiler in `$compiler`. The temporary
instrumented runners used for the tables are separate from the CLI.

```sh
newlang compile "$work/self-host/BuildMain.surface" --compiler "$compiler" \
  --emit core -o "$work/candidate.core" +RTS -A64m -RTS
time newlang check examples/surface/Change.surface \
  --compiler "$work/candidate.core" +RTS -A64m -s
```
