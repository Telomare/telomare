# Telomare

Telomare is a statically typed functional language for programs that process
one input at a time. A program can keep running indefinitely. The compiler
checks that each step terminates for every state and input.

`telomare build` produces two native executables from one verified plan.
The step computes the next state and output. Its companion forecasts the
step's instruction debits and bounds on arena cells. These measurements
describe the native runtime. A program can still run out of resources.

[Language guide](surface-language.md) · [Examples](examples/surface) ·
[Specification](spec.txt) · [Compiler](docs/compiler.md) ·
[Migration guide](docs/migration.md)

## Run a terminal app

From the repository root with Nix and flakes enabled, build the compiler
and put it on your shell's path. [GHC and Cabal](#development) also work.

```sh
nix build
export PATH="$PWD/result/bin:$PATH"
telomare run examples/tictactoe.tel
```

The first build takes about ten minutes, since the compiler has to compile itself.

Choose squares with 1–9, enter 0 to restart, or type q to quit.
For a smaller example, try `telomare run examples/hello.tel`.
The [terminal interface](docs/execution.md#terminal-applications) handles
prompts, text input and exit codes.

## Run a counter

Without Nix, run `telomare bootstrap` once first. It builds a
[native compiler](docs/execution.md#choosing-a-compiler), which is about 50
times faster than the one that comes with the CLI.

Native compilation and raw streams require **x86-64 Linux** and a C99
compiler with pthreads. Set `CC` if the compiler is outside your path.
The [checked counter](examples/surface/CheckedCounter.tel) sums numeric inputs.
It treats a malformed numeral as zero.

```sh
printf '2\n3\n5\n' | telomare stream examples/surface/CheckedCounter.tel
```

The outputs are `2`, `5` and `10`. To start with a saved total, add
`--state 7`. State advances only on successful records.

## Ask what the next step will cost

```sh
work=$(mktemp -d)
telomare build examples/surface/CheckedCounter.tel -o "$work"
printf '1\n' | "$work/CheckedCounter.cost" --state 2
printf '1\n' | "$work/CheckedCounter.step" --state 2
```

The forecast prints `(1, 0, 4, 1)` and the step prints `3`. The [forecast
guide](docs/execution.md#forecasting-a-native-step) explains all four
fields and what to do if a record fails. Use `compile` for a standalone
step, object file, time forecast or parallelism forecast.

## Explore

- [Language and types](surface-language.md), [prelude](prelude.md) and
  [constructing implementations](surface-construction.md)
- [Hosting, bindings and runtime limits](docs/execution.md)
- [Testing and the store](docs/store.md)
- [Inspecting definition identities](docs/store.md#inspect-definition-identities)
  with `telomare graph FILE.tel`
- [How the compiler works](docs/compiler.md), [how it builds itself](docs/self-hosting.md)
  and [how to work on it](self-host/README.md)
- Why accepted programs are correct: [obligations](proofs/obligations.md),
  [termination](proofs/termination.md) and [native code](proofs/native-recursion.md)
- [Benchmarks](bench/native/README.md) and the [history](docs/history.md) of
  experiments and decisions
- [Can performance be deterministic?](docs/performance-model.md) A research report

## Migrating from newlang

Rename each `.surface` file to `.tel`, including imported modules. Keep
the module names and `import` declarations unchanged. For example,
`import Edits` now looks for `Edits.tel` beside the importing file.

Use `telomare` in place of `newlang` in shell commands, Cabal dependencies
and Nix package selections. The [native benchmarks](bench/native/README.md)
use `TELOMARE` to select a compiler. Update source paths in scripts and
regenerate [Haskell bindings](docs/execution.md#host-bindings-haskell-and-c)
so they recognize `.tel` files.

The [local store](docs/store.md) defaults to `.telomare/store` for tests.
Pass `--store DIR` to reuse the results of checks and [native builds](docs/store.md#native-builds).
This language succeeds [Classic Telomare](https://github.com/Stand-in-Language/stand-in-language).
Both use `.tel`. Programs written for Classic Telomare need to be ported
to the [current language](surface-language.md).

## Development

With GHC, Cabal and a C99 compiler:

```sh
cabal build exe:telomare
export PATH="$(dirname "$(cabal list-bin exe:telomare)"):$PATH"
sh self-host/native.sh --bootstrap   # once, takes about eight minutes
sh self-host/check.sh                # every test suite, about four minutes
```

The compiler is written in Telomare. A small [Haskell seed](self-host/seed/Seed.hs)
translates it when Cabal builds the CLI, so no earlier Telomare executable is
needed. See [Working on the compiler](self-host/README.md) for selecting tests, the
rebuild that checks that the compiler reproduces itself, and CI.
