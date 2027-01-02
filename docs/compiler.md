# How the compiler works

The compiler is written in Telomare. [BuildMain](../self-host/BuildMain.tel)
takes a bundle of source files and returns rows of numbers: diagnostics, a
schema, first-order code or machine code. The Haskell
[host](../self-host/Telomare.hs) reads the files, runs the compiler, checks
the reply and links the result.

| To read about | See |
| --- | --- |
| How the CLI gets a compiler, and how it is rebuilt | [Self-hosting](self-hosting.md) |
| Running programs, forecasts and bindings | [Execution](execution.md) |
| Why an accepted program is correct | [Obligations](../proofs/obligations.md), [termination](../proofs/termination.md), [arithmetic](../proofs/linear-arithmetic.md) |
| Loop fusion and field selection | [Optimizer](optimizer.md) |
| Machine code, frames, forks and forecasts | [Native backend](native-backend.md) and its [argument](../proofs/native-recursion.md) |
| Requests, replies and diagnostics | [Protocol](../self-host/README.md#bundle-protocol) |
| Reusing results | [Store](store.md) |
| What was tried before | [History](history.md) |

## Passes

A source file goes through these modules in order.

| Boundary | What the next pass can rely on |
| --- | --- |
| [Bundle](../self-host/Bundle.tel) | Located declarations in dependency order. The implicit Prelude is a source module. Siblings, library files and the entry have distinct roles. |
| [Bindings](../self-host/Bindings.tel) and [Index](../self-host/Index.tel) | Grouped clauses, lexical dependencies and a separate identity for each expression occurrence. A refinement attaches to an occurrence even when other uses have the same source position. |
| [CheckModules](../self-host/CheckModules.tel) | Public and private scopes, generalized types, data descriptions, checked method signatures, expanded implementation laws and outstanding proof obligations. Bindings retain declaration order and the dependency groups used for inference. Modules, and the groups inside each, are checked in [waves](#checking-in-waves). |
| [Link](../self-host/Link.tel) and [ProofRoots](../self-host/ProofRoots.tel) | Resolved targets and an ordered list of independent proof requests per module. Each request identifies a binding, its inferred type and the reason for the check. |
| [Specialize](../self-host/Specialize.tel) | Static applications resolved to operations. A recursive closure is keyed by its code and capture layout. Its runtime fields become distinct parameters. All instances known so far are expanded at once, and the new ones they call form the next wave. |
| [IR](../self-host/IR.tel) | First-order registers, calls and branches. Assertions, assumptions, measures and impossible matches still inhabit the exact control flow that reaches them. |
| [Promises](../self-host/Promises.tel), [Goals](../self-host/Goals.tel) and [Verify](../self-host/Verify.tel) | Independent declaration checks and a consistent order for each recursive group. The opaque `Certified` value binds the accepted specialization to its orders, including calls inside proof-only expressions. |
| [Output](../self-host/Output.tel) | A prefix stream with distinct registers and literals, a return for each block and the chosen rank information for each instance. |

Then [Optimize](../self-host/Optimize.tel) and
[Fusion](../self-host/Fusion.tel) simplify the certified program,
[Expansions](../self-host/Expansions.tel) turns equal expansions back into calls,
[Machine](../self-host/Machine.tel) lowers it to a plan, and
[X86](../self-host/X86.tel) or one of the forecasts emits code.
[Queries](../self-host/Queries.tel) answers requests about a module without
generating code.

An example shows what the passes have to do.

```haskell
total xs = sum (map (readNat 0) xs)
law emptyTotal = total [] == 0
law skipsMalformed = total [natTree 3,PackFix [emptyTree,natTree 1],natTree 4] == 7

step (_, (s,i)) = (s, total (forest i))
```

Inference gives `total` the type `List (Fix List) -> Nat`. The two laws become
programs of their own. They have no inputs, so running them proves them.
Specialization starts at `step` and makes one first-order loop for `sum` and
one for `map (readNat 0)`. The verifier shows that both terminate. Fusion
combines them, so the running step builds no intermediate list. The laws
leave no code behind.

## Modules

[CheckModules](../self-host/CheckModules.tel) infers one module at a time. It
sees the public scopes of its direct imports, in source order so that a
conflict points to the second one. Transitive imports only contribute their
data descriptions and interface declarations, which inferred types and
inherited methods can need. The bodies of imported functions are out of reach.

[ProofRoots](../self-host/ProofRoots.tel) then lists what the module has to
prove, and [Promises](../self-host/Promises.tel) links it with its transitive
imports. No sibling can supply a definition, an equation or a witness. The
whole bundle is linked only for queries and for the check of `step`.

[Pipeline](../self-host/Pipeline.tel) does this for the shipped modules, then
for the other dependencies and last for the entry. Within a section all
inference comes before any proof. So a failed proof in a dependency is
reported before a type error in the entry.

## Checking in waves

A module only needs the ones it imports, and a dependency group only needs
the groups whose names it uses. [Waves](../self-host/Waves.tel) sorts such
rows by the length of their longest chain of dependencies. Rows of the same
length can't need each other, so one map checks them all. Both
[CheckModules](../self-host/CheckModules.tel) and
[Inference](../self-host/Inference.tel) use it.

Each top-level group has a type store of its own. This is enough because a
finished group publishes closed schemes, and its obligations only mention its
own types and the shapes of declared data. Groups inside a `let` still share
the store of the definition around them, since they can use the types of its
parameters.

Errors are the ones a serial walk would report. If a row fails, only rows
before it can still fail with an earlier error, and everything they need
comes before them too. So the remaining waves keep just those rows. All names
of a module are in scope from the start. A warning that a pattern variable
hides a definition therefore no longer depends on which was checked first.

## Specialization

Functions, dictionaries and partial applications are static. The
[specializer](../self-host/Specialize.tel) evaluates every application to
known code, so the program it produces has only first-order calls. A
function that is not recursive is expanded where it is used. Equal expansions
become [one function again](optimizer.md#sharing-expansions) at the end. A recursive one
becomes an instance, identified by its code and the layout of what it
captures. The captured values become parameters.

A choice between two functions stays a choice of data: the captured values of
the arm that was taken travel through its result, and a later call tests the
same condition again. A callback that keeps growing with each recursive call
has no finite set of instances and gets diagnostic 91.

### Matching

Rows are tried in order. Each becomes one test, and a row that matches binds
its variables by projection. If the rows cover their type, the last one needs
no test. Otherwise [Patterns](../self-host/Patterns.tel) lists the missing
cases as disjoint patterns, and the match has to
[prove each of them impossible](../proofs/obligations.md#where-assumptions-come-from)
before its first row. For numbers a missing case is a range, such as "above
3" or "5 to 8". More than 256 missing cases count as a failure.

### Specializing matches and callbacks

A group that recurses through a callback often has no visible order. When
the ranks fail, [the verifier](../self-host/Verify.tel) asks for a second
program in which the recursive helpers of mutual groups are expanded at
their calls. The helper must take a function, have no signature or contract,
and match a list of at most eight known elements. The retry allows 32 such
expansions and 1,024 registers. Its result is verified from the beginning, and
the first program is still used if it fails.

## Work limits

No pass runs without a bound. Most bounds follow from the size of the input:
the parser, inference and emission count tokens or statements. A few passes
visit each part of their input once and can never exceed theirs. These are
fixed:

| Limit | What it counts |
| ---: | --- |
| 524,288 | Steps to specialize one body, and the number of instances |
| 24,000 | Steps of the search over [list lengths](../proofs/obligations.md#coverage-of-lists) |
| 32,768 | Steps to [run a closed theorem](../proofs/obligations.md#runs-without-inputs) |
| 512 | Rows, pairs of rows or raises in [linear arithmetic](../proofs/linear-arithmetic.md) |
| 32 | Expansions of a nested test |

A valid program can exceed the first limit, and the size of a type can exceed
the one for inference. That is an ordinary source error, and its payload names
the definition that spent the work:

| Tag | Meaning |
| ---: | --- |
| 44 | Type inference ran out of work. The types often double in size with each definition |
| 45 | Specialization ran out of work. Expanding the calls often doubles the code with each definition |
| 46 | More than 524,288 specialized functions |
| 47 | Match analysis ran out of work |
| 48 | A routine does not fit in 2 GiB of machine code |

For 45, replace a chain of calls by recursion or a fold, which becomes a single
instance. Running out of the other limits means that a proof was not found.

Status 4 with diagnostic 49 is a bug in the compiler. The payload names the
place that found the impossible state, such as `Specialize.move`, so searching
the sources for it leads to the cause. Each pass that spends a budget raises
`outOf`, without knowing whose work it was. The caller that knows the
definition adds it with `locate`. An impossible state raises `broken` instead.
Both are in [Bundle](../self-host/Bundle.tel).

The search over choices has no limit of its own. An obligation that depends on
many choices at once can take exponential time.

## Checking the compiler

The compiler accepts its own sources, so its obligations are proved and it
terminates, as far as the [argument](../proofs/obligations.md) holds. This
says nothing about whether it does the right thing. The tests cover that.

| Suite | Compares |
| --- | --- |
| `lexer`, `parser`, `inference` | Each stage on all sources in the repository with the parser and types of the seed or with stated results |
| `frontend` | Diagnostics, the linear solver and small bundles |
| `queries` | Requests about modules, and replies across edits |
| `corpus` | About 1,100 generated programs with their verdict, and accepted ones with the oracle |
| `cases`, `typed` | Fixtures with expected output or diagnostic |
| `native`, `examples` | Machine code with the oracle, and forecasts with measured use |
| `cli`, `bindgen` | The commands, the store and generated bindings |

The [oracle](../test/oracle/Oracle.hs) is an interpreter in Haskell for the
source language. It shares the [seed's](../self-host/seed/Seed.hs) parser and
no code with the checker, the optimizer or the backend. It has no types and checks each contract, assertion and match while
it runs. Run the suites with

```sh
self-host/check.sh                   # all of them
self-host/check.sh native queries    # some of them
self-host/check.sh native:"filtered pair"
```

See [self-host/README.md](../self-host/README.md#testing) for how to select a
compiler and for the rebuild that checks the fixed point.
