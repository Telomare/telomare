# Telomare

Telomare is a statically typed functional language for programs that process
one input at a time. A program can keep running indefinitely. The compiler
checks that each step terminates for every state and input.

**`telomare build` produces two programs.** One computes the next state
and output. The other takes the same arguments and gives upper bounds
on the time and space needed to compute that result.

The compiler can also use laws you prove to find equivalent ways to run
a step. Each version has its own cost program, so you can choose one that
fits a particular budget.

By default, `telomare compile App.tel` uses the bundled
[self-hosted compiler](docs/self-hosting.md) for executables, objects
and [native resource forecasts](docs/execution.md#forecasting-a-native-step).
Use `--seed` for the previous native backend. The Haskell seed still handles
`check`, `build` and `stream` by default. All four commands can
[use a specific compiler with `--compiler PATH`](self-host/README.md#using-the-cli).
Expect breaking changes as work continues on the language, standard library and tools.

[Language guide](surface-language.md) · [Examples](examples/surface) ·
[Specification](spec.txt) · [Compiler internals](docs/compiler.md) ·
[Migrating from newlang](#migrating-from-newlang)

## Run a terminal app

From the repository root with Nix and flakes enabled, build the compiler
and put it on your shell's path. [GHC and Cabal](#development) also work.

```sh
nix build
export PATH="$PWD/result/bin:$PATH"
telomare run examples/tictactoe.tel
```

Choose squares with 1–9, enter 0 to restart, or type q to quit.
For a smaller example, try `telomare run examples/hello.tel`.
The [terminal interface](docs/execution.md#terminal-applications) handles
prompts, text input and exit codes.

## Run a counter

Use `telomare stream` for raw input and output. Existing scripts that
passed values or backend options to `run` can switch to `stream` and
keep their arguments.

This [running total](examples/surface/CheckedCounter.tel) accepts numbers.
The [boundary adapter](lib/Boundary.tel) starts at zero and treats a
malformed state or input as zero.

```haskell
import Boundary

transition :: Nat -> Nat -> (Nat,Nat)
transition s i = let total = s + i in (total,total)

step = numbers transition
```

The host saves the first copy of the sum as the next state and prints the
second. See [Stats](examples/surface/Stats.tel) for a pair of saved
values and a different policy for malformed inputs.

```sh
printf '2\n3\n5\n' | telomare stream examples/surface/CheckedCounter.tel
```

```text
2
5
10
```

## Ask what the next step will cost

On the second line, the state is `2` and the input is `3`. Build the pair
of programs and run the cost program first.

```sh
out=$(mktemp -d)
telomare build examples/surface/CheckedCounter.tel --model digits -o "$out"
telomare eval "$out/CheckedCounter.cost.core" '((2,3),(2,3))'  # (295, 24)
telomare eval "$out/CheckedCounter.core"      '((2,3),(2,3))'  # (5, 5)
```

Why two copies of `(2,3)`? The argument is `((stateSize,inputSize),(state,input))`.
Values are binary trees, and the numeral `n` contains exactly `n` pair nodes.
So the sizes happen to equal the values here. The adapter ignores the sizes.
The host supplies them automatically when you use `stream`.

The first result bounds the step at **295 units of work and 24 units of
peak storage** under the `digits` model. The second says to save `5` and
print `5`. To compare the prediction with the measured cost, resume the
counter at state `2`.

```sh
printf '3\n' | telomare stream examples/surface/CheckedCounter.tel --state 2 \
  --backend interpreter --model digits --cost --measure
```

The interpreter measures 266 units of work and 22 of storage. These are
[model units](docs/optimization.md#cost-reports). The default
[arena backend](docs/execution.md#arena-backend) enforces separate limits
on cells, instructions and I/O. Neither provides a wall-clock or process
memory guarantee.

For a native program, [`telomare compile App.tel --emit native-time`](docs/execution.md#predicting-instruction-debits)
builds a predictor for the exact instruction meter debit of a successful
step. For recursive Fibonacci at 24, it spends 26 debits to predict 300,099.

## Let a proof change the program

In [Fusion.tel](examples/surface/Fusion.tel), `nested` maps a
function over values inside two layers of structure. The fusion law says
that two passes, first applying `p` and then `q`, give the same result
as one pass applying their composition.

```haskell
nested outer inner h = fmap outer (fmap inner h)

law fusion f g p q xs =
  nested f g q (nested f g p xs) === nested f g (compose q p) xs
```

The compiler proves the equation using the composition law of each
[Functor](functional.md). The caller picks the implementations. Here it
picks `listOps` and `maybeOps` to increment and then square the numbers
in `[Just 2, Nothing, Just 3]`. Summing the present values gives
`3² + 4² = 25`.

```sh
printf '2\n' | telomare stream examples/surface/Fusion.tel \
  --backend interpreter --model digits --proof-opt --cost
```

| Plan | Output | Time bound | Space bound |
| --- | ---: | ---: | ---: |
| Two traversals | 25 | 1,890 | 157 |
| One fused traversal | 25 | 1,499 | 141 |

The proof establishes that the answers agree. The interpreter uses the
cost bounds to choose a plan. Here both bounds improve. When time and
space pull in different directions, you can [set resource ceilings](docs/optimization.md#resource-ceilings)
or [certify a single plan for a whole stream](docs/optimization.md#inductive-stream-contracts).

For example, [Window](examples/surface/Window.tel) saves the latest
input and returns the last two. If each input has at most 1,024 logical
nodes, the saved state stays within that limit for any number of steps.
This build proves that invariant and checks fixed per-step ceilings.

```sh
telomare build examples/surface/Window.tel --model digits \
  --max-state-nodes 1024 --max-input-nodes 1024 \
  --max-time 56 --max-space 2125 -o /tmp/window
```

The host must check the input limit and the size of any resumed state.
For a counter that wraps at a fixed value, a [state predicate](docs/optimization.md#state-predicates)
lets the compiler prove when the increment is safe. A resumed state must
also satisfy that predicate.

## Explore

The [prelude](lib/Prelude.tel) lets callers choose operations explicitly.
For example, `foldWith listOps addition [2,3,4]` gives `9`. Substitute
`multiplication` to get `24`, or use [`productMonoid`](surface-construction.md)
to get both results in one fold.

* Evaluate a [polynomial](examples/surface/Polynomial.tel) over two
  number systems or compute [Fibonacci numbers](examples/surface/Fibonacci.tel)
  with matrix powers.
* Use [one traversal](examples/surface/Traverse.tel) for validation
  and enumeration, then [compose traversals](examples/surface/Composed.tel)
  with the [composition library](lib/Composition.tel).
* Fold an [expression tree](examples/surface/Expressions.tel) with
  a list of children using [fixed points](surface-language.md#fixed-points-and-folds).
* [Derive a layer](surface-language.md#deriving-a-layer-for-a-named-tree)
  to [share one algebra](examples/surface/TreeFolds.tel) across two tree types.
* See how [the same algorithm](examples/surface/Lawful.tel) works
  with two orders on naturals and which [laws it requires](surface-language.md#law-constrained-abstraction).

| Goal | Start here |
| --- | --- |
| Write a program | [Types, patterns, contracts and recursion](surface-language.md) · [Prelude](prelude.md) |
| Build a generic library | [Algebra](algebra.md) · [Functional interfaces](functional.md) · [Constructing implementations](surface-construction.md) |
| Understand a proof | [Interface laws](surface-obligations.md) · [Equational proofs](surface-equations.md) · [Composition](surface-composition.md) |
| Compare implementations | [Proof-directed optimization](docs/optimization.md) · [Bounds for all inputs](docs/optimization.md#certifying-all-inputs) |
| Test a module or reuse compiler work | [Tests, content IDs and the local store](docs/store.md) |
| Embed a program | [Running and hosting](docs/execution.md) · [Haskell and C bindings](docs/execution.md#host-bindings-haskell-and-c) |
| Work on the compiler | [Architecture, tests and current limits](docs/compiler.md) · [Self-hosting and compiler rebuilds](docs/self-hosting.md) · [Recursive data and folds](docs/recursive-data.md) · [Bend proofs](proofs/bend/README.md) |

The [specification](spec.txt) follows a pair of list traversals through
proof and plan selection, then defines the seven forms of Core and their costs.

## Migrating from newlang

Rename each `.surface` file to `.tel`, including imported modules. Keep
the module names and `import` declarations unchanged. For example,
`import Edits` now looks for `Edits.tel` beside the importing file.

Use `telomare` in place of `newlang` in shell commands, Cabal dependencies
and Nix package selections. The [native benchmarks](bench/native/README.md)
use `TELOMARE` to select a compiler. Update source paths in scripts and
regenerate [Haskell bindings](docs/execution.md#host-bindings-haskell-and-c)
so they recognize `.tel` files.

The [local store](docs/store.md) now defaults to `.telomare/store`.
Pass `--store .newlang/store` to reuse an existing store. Saved `.core`
files and their content IDs are unchanged.

This language succeeds [Classic Telomare](https://github.com/Stand-in-Language/stand-in-language).
Both use `.tel`. Programs written for Classic Telomare need to be ported
to the [current language](surface-language.md).

## Development

The Haskell seed checks and embeds the compiler written in Telomare when
you build the CLI. Run `nix develop` for a shell with GHC,
Cabal and Haskell Language Server, or use an existing Haskell toolchain.

```sh
cabal build lib:telomare exe:telomare
export PATH="$(dirname "$(cabal list-bin exe:telomare)"):$PATH"
cabal test
```

`nix build` also runs the compiler tests. On x86-64 Linux, `nix flake check`
includes the Bend proofs. See the [testing guide](docs/compiler.md#testing)
for individual suites and what they cover.
