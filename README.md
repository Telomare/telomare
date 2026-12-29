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

Choose squares with 1–9, enter 0 to restart, or type q to quit.
For a smaller example, try `telomare run examples/hello.tel`.
The [terminal interface](docs/execution.md#terminal-applications) handles
prompts, text input and exit codes.

## Run a counter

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
- [Testing and incremental compilation](docs/store.md)
- [Inspecting definition identities](docs/store.md#inspect-definition-identities)
  with `telomare graph FILE.tel`
- [Self-hosting](docs/self-hosting.md), [rebuild procedure](self-host/README.md)
  and [native benchmarks](bench/native/README.md)
- [Termination](proofs/termination.md), [proof obligations](proofs/obligations.md)
  and [native recursion and accounting](proofs/native-recursion.md)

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
Pass `--store DIR` to share work across checks and [native builds](docs/store.md#native-builds).
This language succeeds [Classic Telomare](https://github.com/Stand-in-Language/stand-in-language).
Both use `.tel`. Programs written for Classic Telomare need to be ported
to the [current language](surface-language.md).

## Development

Run `sh self-host/verify.sh quick` for the dependency and regression checks
used on pull requests. Run `sh self-host/verify.sh full` on x86-64 Linux
to [rebuild and test the compiler](self-host/README.md#continuous-integration).
To select individual suites, use Cabal directly.

```sh
cabal build exe:telomare
export PATH="$(dirname "$(cabal list-bin exe:telomare)"):$PATH"
cabal test telomare-test obligation-test linear-test
cabal test lexer-test parser-test resolver-test inference-test typecheck-test frontend-test
cabal test build-test cli-test bindgen-test
```

The last group builds and runs native code and takes substantially longer.
The private [Haskell seed](self-host/seed/Seed.hs) translates the trusted
[compiler source](self-host/BuildMain.tel) at build time. The
[rebuild test](self-host/README.md) checks that the compiler accepts
and reproduces itself. Every CLI command uses the self-hosted compiler to process
source. No previously compiled Telomare executable is required.
