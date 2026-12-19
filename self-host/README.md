# A bootstrap compiler written in newlang

The compiler reads one module containing `step` and helpers.
It supports variables, wildcards in patterns, unit, tuples, local
values, lambdas, [tree callbacks](#tree-callbacks), Boolean conditionals, single-arm cases,
two-arm list cases and tail-recursive traversals. The primitives
are `fst`, `snd`, `extendTree`, `trimTree`, `fewerChildren`, `emptyTree`,
`forest`, `PackFix`, `firstOrLeaf`, `tailOrEmpty`, `reverse`, `nonempty` and `null`.
The checker supports guarded calls to `head` and `tail` and specializes `flip` and `foldl`
for [tree operations](#list-traversal). Both `foldl` and [`map`](#list-traversal)
accept lambdas and named helpers.
The supported fixed point is `Fix List`. Programs
using `import Boundary` still need the seed's module and type checkers.
The first [cost generator](#generating-a-digits-report) handles
straight-line steps, conditionals, list cases and list traversals such
as [SumList](../examples/surface/SumList.surface).
The [self-hosting plan](../docs/self-hosting.md) tracks
the larger language needed to compile the compiler itself.

## Try it

From the repository root, compile swap and run two inputs through it.

```sh
cabal build exe:newlang
out=$(mktemp -d)
printf 'step (_, (s, i)) = (i, s)\n' |
  cabal exec -- runghc -package=newlang -iself-host self-host/Bootstrap.hs > "$out/Swap.core"
cat "$out/Swap.core"
printf '2\n3\n' | cabal run -v0 newlang -- stream "$out/Swap.core"
```

The file contains `step = <snd ; snd, snd ; fst>`. The first output
is the initial state `0`. The second is the previous input `2`.
[Bootstrap.hs](Bootstrap.hs) uses the Haskell seed to build
[CoreMain.surface](CoreMain.surface). That newlang program compiles the
source on stdin. The host validates its reply and prints the Core file.

Use the same adapter on the [counter](../examples/counter.surface).

```sh
cabal exec -- runghc -package=newlang -iself-host self-host/Bootstrap.hs \
  < examples/counter.surface > "$out/Counter.core"
printf '2\n3\n0\n4\n' | cabal run -v0 newlang -- stream "$out/Counter.core"
```

The outputs are `2`, `5`, `5` and `9`. Each step saves the new total
and returns it as the output.

The [helper version](../examples/surface/HelperCounter.surface) produces
the same Core file. The helper can appear on either side of `step`.

```haskell
step (_, (s, i)) = (total s i, total s i)

total state input = extendTree state input
```

```sh
cabal exec -- runghc -package=newlang -iself-host self-host/Bootstrap.hs \
  < examples/surface/HelperCounter.surface > "$out/HelperCounter.core"
cmp "$out/Counter.core" "$out/HelperCounter.core"
```

The [reset counter](../examples/surface/ResetCounter.surface) tests
`fewerChildren emptyTree i`. The same inputs now produce `2`, `5`, `0` and `4`.

The [local version](../examples/surface/LetCounter.surface) resets the
previous state on zero before adding the input. Both uses of `total` refer to
the same definition. The reference to `previous` looks forward.

```haskell
step (_, (s,i)) =
  let total = extendTree previous i
      previous = if fewerChildren emptyTree i then s else emptyTree
  in (total,total)
```

```sh
cabal exec -- runghc -package=newlang -iself-host self-host/Bootstrap.hs \
  < examples/surface/ResetCounter.surface > "$out/ResetCounter.core"
printf '2\n3\n0\n4\n' | cabal run -v0 newlang -- stream "$out/ResetCounter.core"
cabal exec -- runghc -package=newlang -iself-host self-host/Bootstrap.hs \
  < examples/surface/LetCounter.surface > "$out/LetCounter.core"
printf '2\n3\n0\n4\n' | cabal run -v0 newlang -- stream "$out/LetCounter.core"
```

The [uncons example](../examples/surface/Uncons.surface) saves the head
and returns the tail. The [sum example](../examples/surface/SumList.surface)
visits every element. The following inputs produce `0`, `5` and `8`.

```sh
cabal exec -- runghc -package=newlang -iself-host self-host/Bootstrap.hs \
  < examples/surface/SumList.surface > "$out/SumList.core"
printf '[]\n[5]\n[3,1,4]\n' | cabal run -v0 newlang -- stream "$out/SumList.core"
```

The [last pair example](../examples/surface/LastPair.surface) uses
`\(a,b) -> (b,a)` to reorder a traversal result. It saves the last
element and outputs its predecessor. The saved state fills in missing
elements for short inputs. This stream produces `0`, `0`, `1` and `4`.

```sh
cabal exec -- runghc -package=newlang -iself-host self-host/Bootstrap.hs \
  < examples/surface/LastPair.surface > "$out/LastPair.core"
printf '[]\n[5]\n[3,1,4]\n[]\n' | cabal run -v0 newlang -- stream "$out/LastPair.core"
```

The [history example](../examples/surface/History.surface) uses a single
case arm to unpack the same result. It applies `remember` to the two
fields inside the arm and supplies the saved state outside the case.
On the same inputs it outputs `1`, `1`, `(5, 1)` and `(4, 4)`. The first
two outputs encode the pair `(0,0)` as the numeral `1`.

## Lexer protocol

[Lexer.surface](Lexer.surface) exposes
`lexSource :: List Nat -> Either Diagnostic (List Token)` for a parser to
call directly. Pass Unicode scalar values for one file and keep the file
name with the caller. [Scanner.surface](Scanner.surface) produces located
tokens including EOF. [Layout.surface](Layout.surface) inserts virtual
braces and semicolons. Positions start at line 1, column 1. Only LF starts
a new line and a tab occupies one column.

The Haskell seed still builds it with the ordinary checked prelude. The
bootstrap subset will need the list and text operations it uses, including
`map`, `foldl`, `span`, `break`, `equalBy` and `isChar`.

```sh
printf '%s\n' '(1,"step (_, (s, i)) = (i, s)")' '(1,"{-")' |
  cabal run -v0 newlang -- stream self-host/Main.surface
cabal test lexer-test --test-show-details=direct
cabal test lexer-test --test-show-details=direct --test-options=--arena
```

[Main.surface](Main.surface) provides a temporary single-file protocol.
It takes `(1, source)`, ignores the saved state and returns state zero.
The output is `(status, records)`. Each record is
`(line, column, tag, payload)` with a list payload. The CLI can display
these right-nested pairs as lists. For example, the second request above
prints `[2, [1, 1, 1]]`, an unterminated comment at line 1, column 1.

| Status | Records |
| --- | --- |
| 0 | Tokens in order. Tags 0–6 denote variable, constructor, natural, string, operator, keyword and symbol. Text is decoded. Naturals and symbols carry one number. Tags 7–9 denote virtual open, virtual close and EOF with empty payloads. |
| 1 | No records. Invalid version or source, including non-numeral elements, surrogate code points and values above U+10FFFF. |
| 2 | One diagnostic. Tag 0 carries the unexpected code point. Tags 1 and 2 point to the opening of an unterminated comment or string. |
| 4 | Scanner bound exhausted. The record points to the remaining input. This would indicate a progress bug. |

The decoder relies on the exact input size supplied by the host (§8.4).
After checking that the version spine has length one, it counts two pairs
for the request and version, then one list cell plus the numeral spine
length for each character. A nonzero head anywhere in a numeral adds
extra pairs to the host count. Every occurrence of a shared value counts
separately. This equality check works only for the complete request.
The decoder checks scalar ranges and builds classified characters in
the same pass. Scanning starts after validation so malformed requests
always take precedence over source diagnostics.

The scanner keeps a second cursor over the classified list as a structural
bound. Each call consumes one unit from that cursor and at least one
character from the input. This lets helpers return arbitrary suffixes
without requiring the prover to infer that `span` made progress. Layout
recurses on the token list and closes blocks by descending the stack.

## Parsing a module

[Parser.surface](Parser.surface) reads the located tokens from
`lexSource` and produces the trees in [Syntax.surface](Syntax.surface).
Definitions are separated by layout or semicolons. Each top-level definition
takes at least one argument. Patterns allow unqualified names, wildcards,
unit, grouping, tuples, `[]` and cons. Expressions
allow variable references including qualified names, unit, grouping,
tuples, application, lambdas with one or more patterns, `True`, `False`,
`PackFix`, `if … then … else …`,
`let … in …` with a block of named values and `case … of` with a block
of alternatives. In [nested blocks](../docs/self-hosting.md#nested-let-layout),
an `in` aligned with its `let` closes that binding group and leaves
the enclosing group open.
Both trees use `Fix`. As in the seed, `(a,b,c)`
means `(a,(b,c))` and `f x y` means `(f x) y`. Parentheses can group a
callee or an argument. Infix `mod` and `div` remain unsupported.
The parser keeps name positions and the comma for each pattern pair.
Name resolution and type checking come later, so duplicate binders
and unbound references still parse.

```sh
printf '%s\n' '(1,"step (_, (s, i)) = (i, s)")' '(1,"step x = (x,)")' |
  cabal run -v0 newlang -- stream self-host/Parse.surface
cabal test parser-test --test-show-details=direct
```

The [test adapter](Parse.surface) shares the lexer request and record
format. For each definition in source order it emits a definition record,
then the pattern and expression in preorder. The definition payload
starts with the arity followed by the name's code points. The parser
packs multiple parameters into a left-associated pattern. For example,
`f a b c` has arity three and pattern `((a,b),c)`. Pairs,
applications and wildcards use line and column zero in this encoding.

| Tag | Node | Children |
| --- | --- | --- |
| 0 | Definition | Pattern and body |
| 1, 2, 4 | Binder, wildcard, unit pattern | None |
| 3 | Pattern pair | Left and right patterns |
| 5, 7 | Reference, unit expression | None |
| 6 | Expression pair | Left and right expressions |
| 8 | Application | Callee and argument |
| 9 | Conditional at the `if` position | Guard, then arm, else arm |
| 10 | Empty list pattern | None |
| 11 | Cons pattern | Head and tail patterns |
| 12 | Case with arm count | Scrutinee, then pattern and body of each arm |
| 13 | Let with binding count | Local definitions in source order, then body |
| 14 | Local definition with name | Right-hand side |
| 15 | Lambda at the backslash, with arity | Packed parameter pattern and body |

Status 2 includes lexer errors. Parser diagnostic tags 4–11 indicate
the expected block start, name, argument, equals sign, expression,
comma or closing parenthesis, block end and end of file respectively.
The payload holds the actual token tag followed by its payload. Tag 12
reports a qualified binder. Tags 29 and 30 indicate a missing `then`
or `else` respectively. Tags 33 and 34 expect `of` and `->`. Tag 40
expects `in` after a local block. The second example above
returns `[2, [1, 13, 8, 6, 41]]` because the parser found `)` where
it needed another expression.

Status 3 reports a recognized unsupported token, such as a number,
an infix comparison or a parameter on a local function. It makes no claim about the
validity of the rest of the source. Status 4 with no records would
indicate that the adapter exhausted its tree traversal bound.

[ParserCheck.hs](ParserCheck.hs) compares both Core and the IR
interpreter with the typed seed parser on 196 modules, including 128
nested pairs, a 128-field tuple, a chain of 128 names and 32 nested
conditionals or lambdas. It checks 43 diagnostics and four malformed requests.
The arena forecast for the swap above is
19,897 instructions through lexing and 23,886 through parsing, including
the respective output encodings. Both fit the default limit.

## Resolving names

[Resolve.surface](Resolve.surface) collects all top-level names before
resolving any bodies. Each local use carries
the position of its binder and a path from the root of the argument.
For `step (_, (s, i)) = (i, s)`, the path to `i` is second then second.
The path to `s` is second then first. Binding the whole argument gives
an empty path. Wildcards and unit bind nothing.

The resolver visits the pattern from left to right before checking the
body. Parameters shadow top-level definitions, which shadow the
primitives. Each definition gets a fresh parameter scope. Each case
arm adds its own bindings after the scrutinee has been resolved. A
pattern can shadow an outer name but cannot bind it twice. A `let`
introduces all its names together. They shadow outer names throughout
the block, including every right-hand side. There are
no imports or implicit prelude names.

```sh
printf '%s\n' '(1,"step (_, (s, i)) = (i, s)")' '(1,"step (x,x) = x")' |
  cabal run -v0 newlang -- stream self-host/ResolveMain.surface
cabal test resolver-test --test-show-details=direct --test-options=--arena
```

The [adapter](ResolveMain.surface) emits each definition record followed
by its resolved body in preorder. It omits the pattern from this test
encoding. Pair and unit records keep tags 6 and 7. Tag 5 carries the
binder line and column followed by the path, with 0 for first and 1 for
second. Tag 8 denotes the definition itself. Tag 9 carries the side of a
kernel projection. Tag 10 denotes `extendTree` and tag 11 an application.
Tag 12 carries another definition's line, column and name.
Tags 13–16 denote `fewerChildren`, a Boolean literal (payload 0 or 1),
`emptyTree` and a conditional in guard, then, else order.
Tag 17 carries the case or lambda position, binder position and
projection path for a name introduced by that pattern. Tags 18 and
19 denote `forest` and `PackFix`.
Tag 20 carries the arm count and precedes the scrutinee and arm bodies.
Tag 21 carries the local binding count and precedes the right-hand
sides and body. Tag 22 carries the line and column of a local definition.
Tag 23 carries the lambda arity and precedes its body. Tag 24 denotes `trimTree`.
Tags 25 and 26 denote `flip` and `foldl`. Tag 27 carries the side of a
list projection, 0 for `firstOrLeaf` and 1 for `tailOrEmpty`.
Tag 28 carries the list test, 0 for `null` and 1 for `nonempty`.
Tag 29 carries the partial list projection, 0 for `head` and 1 for `tail`.
Tags 30 and 31 denote `map` and `reverse`.
Each reference record starts at the use position.

On a duplicate, status 2 with tag 13 points to the second binder and
carries the first binder's line and column followed by the name. Tag 14
points to an unbound use and carries the name. Repeated top-level or local names
require multiple clauses, so status 3 with tag 25 reports the second
definition and carries the first location and name. The traversal consumes
one unit per pattern or expression node from a shared budget per definition. Each
leaf has a token and there are fewer internal nodes than leaves.
The parser adapter supplies two units per token to cover implicit
applications. A short budget returns status 4 and no partial records.

[ResolverCheck.hs](ResolverCheck.hs) checks scope against the seed and
derives paths independently from the parsed pattern. Both Core and the
IR interpreter matched 193 modules and 21 name errors. The optional arena
probe also checks the output. Before adding `trimTree`, the swap took
26,195 forecast instructions.
For a pattern `(x1,x2,...,xn)`, the following counts include lexing,
parsing and writing the result.

| Binders | Return x1 | Return the whole tuple by name |
| ---: | ---: | ---: |
| 16 | 64,789 | 125,260 |
| 32 | 130,046 | 270,182 |
| 64 | 290,548 | 636,130 |
| 128 | 728,915 | 1,667,003 |

The resolver compares sums of code points before checking full local
names. Equal sums still require identical spellings. The association
list can require quadratic work to check distinct
binders. Wide tuples also have right-associated paths whose combined
length grows quadratically. Revisit both costs before extending this
representation to large scopes.

## Checking a step

[TypeCheck.surface](TypeCheck.surface) starts at `step`, which takes
one argument of type `((Nat,Nat),(Fix List,Fix List))`. The checker visits
every field in a pattern, including unused ones. A pair pattern needs
a pair type and a unit pattern needs `Unit`. Helpers can receive unit
even though the entry boundary has no unit fields.

For each local use, the checker follows the binder's path through the
input type. Unit expressions have type `Unit`, and a pair combines its
children's types. The result of `step` must be a pair, which can come directly
from a local. For example, `step (sizes,_) = sizes` returns `(Nat,Nat)`.

The checker accepts `fst` and `snd` on pairs. Both `extendTree` and `trimTree`
take two `Fix List` arguments and return `Fix List`. The comparison `fewerChildren` takes
the same arguments and returns `Bool`. An `if` requires
a `Bool` guard. Both arms must have the same type down to the last tuple
field, even when the guard is a literal.
The partial call `extendTree s` can be the callee in
`(extendTree s) i`. Functions cannot be stored as data. On success,
`checkModule` returns the entry position and a `CheckedStep` with a first-order body and its
inferred result type. A projection extends a local path, selects
a checked tuple field or stays attached to a conditional until lowering.

Each helper call collects arguments until it reaches the definition's
arity. The checker then binds the argument types and values, checks the
helper body and substitutes the result at the call. A helper such as
`keep x = x` can be used at different types in one module. Because
checking starts from concrete calls, a helper unreachable from `step`
is reported as unsupported. This avoids accepting an unchecked body.

```sh
printf '%s\n' '(1,"step (_, (s, i)) = (i, s)")' '(1,"step (_,a,b,c) = (a,b)")' |
  cabal run -v0 newlang -- stream self-host/TypeMain.surface
cabal test typecheck-test --test-show-details=direct
```

The [adapter](TypeMain.surface) returns one record at the definition
with tag 0 and the result type in preorder. Codes 0–5 denote
`Nat`, `Fix List`, `Unit`, pair, `Bool` and list. A list has one child, its
element type. Swap returns `[0, [1, 1, 0, 3, 1, 1]]`
for `(Fix List,Fix List)`. The second request tries to split the last raw input at
the third comma. It returns `[2, [1, 12, 16, 1]]`.

| Diagnostic tag | Location | Payload |
| --- | --- | --- |
| 15 | First definition in a module missing `step` | Name |
| 16 | Comma or projection argument that needs a pair | Outer type code |
| 17 | Unit pattern on a different type | Outer type code |
| 18 | Non-pair result | Outer type code |
| 19 | Function used as data | Name |
| 20 | Local with an invalid projection path | Empty, indicates an inconsistent resolved tree |
| 22 | Data value used or supplied as a function | Outer type code |
| 23 | Argument to `extendTree`, `trimTree`, `fewerChildren` or `forest`, or initial accumulator for a tree operation with a type other than `Fix List` | Outer type code |
| 26 | Wrong number of `step` parameters | Arity |
| 31 | Non-Boolean guard | Outer type code |
| 32 | `if` or `case` whose arms differ in type | First incompatible type codes in source order |
| 35 | List case, list projection, list test, `PackFix`, `reverse` or final `map` or `foldl` argument requiring a list | Outer type code |
| 37 | Tail call or fold changing a parameter type, or a list element of the wrong type | Expected and actual type codes at the first mismatch |

Unsupported status 3 includes recursion outside the traversal rule (tag 24 at
the callee), unreachable helpers (27 with the name) and unsupported
function uses (28 with the function name). These include passing a
named helper to another user-defined function and returning arbitrary closures.
Helpers and lambdas can take and return the same tree operations and
partially applied folds that locals can bind. A lambda
uses the backslash as its diagnostic name. Tag 36 covers patterns that require
additional matching or proof rules, including partial list matches.
Tag 41 points to a `let` whose local values depend on each other cyclically.
Tag 42 points to a call to `head` or `tail` without a known nonempty argument.

The checker spends one unit per pattern node, expression node,
combination, local binding, guard check and helper return. Comparing the types of two
arms also costs one unit per pair of type nodes visited.
The adapter gives checking and
lowering separate limits of four units per token for a single definition
and sixteen per token when helpers can expand the tree. The latter is
a work limit, since repeated calls can grow exponentially. Encoding
the result type allows seven type nodes per unit. Exhaustion returns
status 4 with no partial output.

[TypeCheckTest.hs](TypeCheckTest.hs) compares Core and IR with the seed
on result signatures and entry or type errors. It also checks error
precedence, invalid paths and work limits. Before adding `trimTree`, the
swap took 30,681 forecast arena instructions through type checking and
result encoding.

### Lambdas

The checker saves a lambda's lexical scope, including enclosing case
and local bindings. At a complete call it matches the packed arguments
and checks the body in that scope. For example, `(\a (b,c) -> (a,c)) s x`
binds `a` to `s` and `c` to the second field of `x`. A parameter may
shadow an outer name. The argument expressions still use the caller's
bindings. No function value survives into Core.

The bootstrap accepts variable, wildcard, tuple and unit parameters.
A [seed compiler issue](../docs/self-hosting.md#what-did-lambda-patterns-expose)
appeared when matching a tuple returned from a recursive helper.

### Tree callbacks

A nonrecursive helper or lambda can take a tree operation as a parameter.
For example, `twice` applies the same operation twice, with the first
argument of `trimTree` fixed to the caller's state.

```haskell
step (_, (s,i)) = (s,twice (trimTree s) i)
twice f x = f (f x)
```

The checker binds the operation at the parameter's source position.
It leaves a unit in the packed argument so paths to neighboring data
fields stay valid. A wildcard discards the operation. Other patterns
cannot destructure it. The callee can forward the operation, apply it,
or return it for later use. The captured operands and tests survive
as data in the generated step.

[StepChecks.hs](StepChecks.hs) exercises both orders of application,
multiple callbacks, comparisons, guarded list parameters and partial
folds. Returning a callback from a helper with an empty-list
parameter exposed a [seed specialization failure](../docs/self-hosting.md#saving-a-function-returned-by-an-empty-list-helper).

### Guarded list parameters

A direct test of a list can justify an empty or cons parameter pattern
in a lambda or a nonrecursive helper. For example, both calls below
match the shape established by the guard.

```haskell
step (_, (s,i)) =
  let xs = forest i
  in if null xs then (\[] -> (s,s)) xs else pick s xs

pick a (x:_) = (a,x)
```

Each argument carries its own evidence until the call is complete.
The checker pairs arguments with their patterns from right to left.
A parameter naming the entire list inherits the fact and can forward
it to another helper. A proven cons supplies the two fields used by
a list case. Its tail needs a fresh test. A loop checks its parameter
patterns independently of the initial call because later iterations
can supply different lists.

The caller can apply a returned tree operation immediately or save
it in a local. [Saving the result of a guarded lambda](../docs/self-hosting.md#saving-the-result-of-a-guarded-lambda)
exercises the seed's match check and capture of the head.

### Single-arm cases

For `case x of (a,b) -> body`, the checker visits the scrutinee once,
checks the entire pattern and binds its fields in the scope of the body.
Variables, wildcards, unit and nested tuples work here. A lone `[]` or
cons pattern needs a preceding test of the same list. For example,
the `else` branch below establishes that `xs` has a head and a tail.

```haskell
step (_, (s,i)) =
  let xs = forest i
  in if null xs then (s,i) else
       let f = case xs of x:_ -> extendTree x
       in (s,f s)
```

Both branches of `null`, `nonempty` and two-arm list cases record the
list shape by binding position. A variable matching the entire list
inherits that shape. The tail and a shadowing binding need fresh evidence.
The checker uses the known shape to bind the fields directly. It reports
unsupported pattern (tag 36) if the proof is missing. Moving `f` above
the guard [exposed a seed issue](../docs/self-hosting.md#eager-matches-that-return-functions).

With one exhaustive arm, the compiler knows which body to use. That
body can supply a partially applied function to an enclosing call, as
in `(case pair of (a,_) -> extendTree a) i`. The argument `i` keeps its
outer scope. Only the fully applied addition reaches Core. This
[exposed a seed error](../docs/self-hosting.md#applying-the-result-of-a-match)
when a recursive call produces the pair.

### Local values

The resolver records each use of a local value by its definition's
position. The checker keeps only dependencies within the current block.
Each round schedules every definition whose dependencies are satisfied
and removes those sites from the pending dependencies. At most one
round per definition is needed. If no definition is ready, the checker
reports a cycle even when the body never uses the cyclic values.

Every right-hand side is checked once per specialization, including
unused values. The checker substitutes checked values at their uses.
The Core table shares identical code, but evaluating two uses can still
cost twice as much. Lowering keeps its work limit because repeated
pairing can expand a small block into an exponential tree.

A local can name `extendTree`, `trimTree` or `fewerChildren` with zero or one argument
supplied. A conditional or list case can select operations with the same
result type and remaining arity. The checker retains the test and any
first operand until the last argument arrives. It then emits first-order
arithmetic and conditional expressions. Storing a function in a tuple or
returning it as state or output remains an error. The [conditional
example](../docs/self-hosting.md#partially-applying-a-conditional)
exposed a seed specialization failure.

### List traversal

`forest` exposes the children of a `Fix List` as a list along its right
spine. This subset supports `PackFix` on that list type. Both erase to identity.
The checker accepts an empty and a cons arm in either order. A final
wildcard or variable may cover the remaining shape.

`firstOrLeaf` returns the first tree in a forest, or `emptyTree` for
an empty forest. `tailOrEmpty` returns the remaining list, or the empty
list. Both compile directly to projections, which return zero on empty
input. The resolver keeps them separate from tuple projections even
when a [local binding shadows `fst` or `snd`](../docs/self-hosting.md#local-names-capturing-list-projections).

The checker accepts `head xs` and `tail xs` in the nonempty branch of
a direct `nonempty xs` or `null xs` test or a two-arm list case on `xs`.
It records the binding site of `xs` and any variable matching the entire
nonempty list. A new binding with the same spelling needs its own test.
So does the remaining list bound by a cons pattern. With that evidence,
the calls compile to the same projections as `firstOrLeaf` and `tailOrEmpty`.

`map` checks its callback against the list's element type even for an
empty input. It can change that type to any supported data type, including
a pair or another list. For example, this step returns a list of the
children of each input child.

```haskell
step (_, (s,i)) = (s,map forest (forest i))
```

A test or case on `map f xs` establishes the same empty or nonempty
shape for `xs`. Conversely, a guard on `xs` also covers `head (map f xs)`.
The rule follows only fully applied uses of the prelude definition.
It says nothing about the shape of individual elements. The checker
can discard the traversal in `null (map f xs)` and `nonempty (map f xs)`
after checking `f`. Capturing `xs` under such a guard exposed a
[seed proof failure](../docs/self-hosting.md#capturing-a-list-tested-through-map).

The generated `map` saves its input list once. One loop applies the
callback from left to right and prepends each result to an accumulator.
A second loop restores source order. Both use the input spine plus one
final tick as their bound. The first loop keeps captures alongside the
accumulator so nested callbacks can refer to enclosing values. For a
partially applied arithmetic operation, the compiler saves the first
operand and any operation or argument order flags before iteration.
This keeps the [cost report](#generating-a-digits-report) for a choice
between `extendTree s` and `trimTree i` within the template work limit.

`reverse` preserves the element type, including pairs and nested lists.
It uses the same loop that restores source order in `map`. The compiler
evaluates the input once and adds a cell to its spine for the final
stop tick. The tail of that fuel supplies the initial list. Each tick
prepends one element to the result until the remaining list is empty.
The [loop builder](Arithmetic.surface) passes a function returned by
`resultPath` to the loop. This exercises the seed's handling of
[helpers with multiple clauses](../docs/self-hosting.md#passing-the-result-of-a-multi-clause-helper).

The bootstrap checks `null (reverse xs)` and `nonempty (reverse xs)`
directly on `xs`. As with `map`, evidence about emptiness works in
both directions. For instance, this step returns the last child when
one exists. The seed now [proves the empty case](../docs/self-hosting.md#testing-a-reversed-list-for-emptiness)
from the specialized fold.

```haskell
step (_, (s,i)) =
  let xs = forest i
  in if nonempty xs then (s,head (reverse xs)) else (s,i)
```

`foldl` can take a binary tree operation, a `Fix List` accumulator and a
`List (Fix List)`. The operation can be `extendTree`, `trimTree` or a
choice between them. For example, the following step trims the current
accumulator by each child in turn.

```haskell
step (_, (s,i)) = (s,foldl trimTree s (forest i))
```

`flip` reverses the arguments of either operation or of `fewerChildren`.
The checker tracks argument order while specializing a call. For a
fixed operation the loop carries just the remaining list and accumulator.
If the operation or order depends on the caller, the loop also carries
the two tests as data. This supports [deeply nested flips](../docs/self-hosting.md#fixed-callbacks-at-the-specialization-depth-limit)
without building a chain of closures.

A lambda or named helper with two parameters left to supply can fold
over a list with any supported data accumulator. For example, these
two definitions of `step` both keep the last two values, starting with
the saved state in both fields.

```haskell
step (_, (s,i)) = foldl (\(a,_) x -> (x,a)) (s,s) (forest i)
```

```haskell
step (_, (s,i)) = foldl advance (s,s) (forest i)
advance (a,_) x = (x,a)
```

The checker matches the parameters against the accumulator and item,
then compares the full result type with the initial accumulator type.
A named callback follows the same recursion and pattern checks as a
direct call. It can take earlier arguments, including a tree operation
as in `foldl (use (flip trimTree)) s (forest i)` with `use f a x = f a x`.
The loop carries the caller's input alongside the accumulator so
earlier arguments and lambda captures keep their original bindings.
Only these fixed arguments keep evidence that a list is
[nonempty](../docs/self-hosting.md#capturing-a-guarded-list-in-a-fold)
or [empty](../docs/self-hosting.md#capturing-an-empty-list-in-a-named-fold-callback).
The accumulator and item can change on each iteration. A fold with
a named or lambda callback still needs both data arguments before it
can be bound to a local value.

[Traversal.surface](Traversal.surface) recognizes two-argument helpers
whose body matches one parameter against `[]` and `x:xs` in either order.
After `[]`, a variable or wildcard can also handle the nonempty list.
The empty arm returns the result. The other arm must end in a direct
self-call with the tail in the same argument position. The accumulator
can be a tuple, and the result can have a different type.

The checker accepts the tail bound by a cons pattern, or `tail` or `tailOrEmpty`
applied to the list just tested. It checks the resolved binding, so
a variable matching the whole list works too. An unguarded projection,
one on another parameter or a call to a shadowing definition cannot
establish descent. The distinction exposed a [seed termination
issue](../docs/self-hosting.md#projecting-the-tail-of-a-nonempty-list).

A helper can also use `if nonempty xs then next else done` or
`if null xs then done else next`. The resolver distinguishes the
library predicates from shadowing definitions. For a direct test of
the list parameter, the checker uses the [same traversal](../docs/self-hosting.md#boolean-guards-on-list-traversals)
as a list case. The self-call can pass `tailOrEmpty xs`, [`tail xs`](../docs/self-hosting.md#recursion-through-a-partial-list-helper)
or the tail bound by a single cons match on the tested parameter, as in
`if null xs then a else case xs of x:ys -> f ys (extendTree a x)`.
Outside this loop rule, both tests produce ordinary
Booleans, so a long list still yields just `True` for `nonempty`.

The loop starts with the argument pair and a fuel value formed by
prefixing a zero to the list. Each nonempty step returns a continue
tag and the next arguments. The extra unit pays for the empty case,
which returns a stop tag and the result.

## Generating Core

[Lower.surface](Lower.surface) takes a `CheckedStep`. An empty binding
path emits `id`. Longer paths compose `fst` and `snd` in order from the
root, so reading the input size emits `fst ; snd`. Unit, `emptyTree` and
`False` emit `zero`. `True` emits `<zero, zero>` and tuples emit pairs.
The [fold](TreeFold.surface) threads the node table through children
in source order before adding their parent.

[Arithmetic.surface](Arithmetic.surface) builds the Core definition of
`add` from Appendix A. `extendTree s i` prefixes one zero to `s` for each
pair on the right spine of `i`. This gives addition on numerals and
preserves the original tail on other trees. `trimTree s i` drops that many
pairs from the right spine of `s`, stopping at zero. `fewerChildren s i` compares the
lengths of the two right spines. The first use of each primitive emits
its definition. Later uses share its root within the same table.
The conditional builder passes the `else` arm to Core's zero branch
and the `then` arm to its nonzero branch. Only the selected arm runs.

[Core.surface](Core.surface) stores each distinct node once. The
[adapter](CoreMain.surface) returns status 0 with a header
`(line,column,7,[root])` at the definition, followed by zero-based rows
`(0,0,tag,children)`. Every child index must refer to an earlier row.

| Tag | Core form | Children |
| --- | --- | --- |
| 0, 1, 2, 3 | Identity, zero, first, second | None |
| 4 | Composition | First function, then second function |
| 5 | Pair | Left and right functions |
| 6 | Iteration | Body |

Swap uses five rows. Row 0 is `snd`, row 1 composes 0 with itself,
row 2 is `fst`, row 3 composes 0 with 2 and root 4 pairs 1 with 3.
[CoreReply.hs](CoreReply.hs) checks the entire table, including the
root and every reference. Earlier diagnostics pass through unchanged.
Status 2 with tag 21 indicates an inconsistent primitive definition.
Status 4 indicates the generator exhausted its expression traversal bound.

```sh
printf '%s\n' '(1,"step (_, (s, i)) = (i, s)")' |
  cabal run -v0 newlang -- stream self-host/CoreMain.surface
cabal test coregen-test --test-show-details=direct --test-options=--arena
```

[CoreGenTest.hs](CoreGenTest.hs) checks sharing and Core file round trips,
then executes the generated steps on 25 boundaries each against the seed's
IR and Core. For the partial arithmetic call, guarded lambda,
recursion on `tail xs` and shadowed tuple projections it compares the
exact Core produced by both compilers from the same source. Both compilers handle the
same folds with twelve and thirteen flips. The test checks the exact terms
for swap and all four counters and runs them across successive inputs.
Uncons and sum match the seed's
Core exactly. The sum test also checks a list of 128 ones. The identity
map and reversal tests check order and length on lists of up to 128 elements. The last
pair and history tests check state and output across four successive inputs.

Before adding `trimTree`, the default arena ran the compiler at 31,673
forecast instructions for
swap, 113,630 for counter, 142,635 for the helper version, 422,251 for
reset, 546,258 for the local version, 113,589 for uncons, 320,729 for
sum, 610,809 for the last pair, 670,523 for history and 237,593 for
16 nested calls to `extendTree`.
For 128 nested pairs the counts were 765,375 for right nesting and
984,323 for left nesting.

No existing row can refer to the newest row, so a parent with that child
can skip the search for duplicates. Other lookups still scan a list and
can make the total work quadratic.

## Generating a digits report

[ReportMain.surface](ReportMain.surface) runs the same front end and
lowering as the step adapter. [Predict.surface](Predict.surface) walks
the emitted Core table backwards to select instructions, then translates
each selected row once in forward order. Reusing a report still charges
both calls when two children share a row.

The translator supports identity, zero, projections, pairs, composition,
and the exact library roots for addition, subtraction and less-than. It recognizes
these roots by interning the definitions in the input table. It matches
the complete Core encoding of a conditional before examining individual
iterators. [ReportLoop.surface](ReportLoop.surface) accounts for each arm
as a loop that exits after at most one trip. [ReportDemand.surface](ReportDemand.surface)
computes which child descriptions the loop retains. The seed infers the
termination measure for `grow` before checking its callers in `Predict`
thanks to [dependency-ordered verification](../experiments/verification-order/README.md).

For a complete traversal loop, [ReportOrigins.surface](ReportOrigins.surface)
tries groups of two to four fields. It tracks which fields must keep
their whole storage in the group and which need only their elements.
Each candidate gets 4,096 work-list transitions, including visits to
nested loops. The [bounded unfolding retry](../experiments/recursive-callbacks/README.md)
requires a known spine, so these runtime iterations still need a shared
budget. [ReportGroup.surface](ReportGroup.surface) computes the shared
limit at entry and refines the storage bounds after each trip. For
`SumList` the seed and bootstrap both select three fields and keep the
whole second field. The resulting report has 1,678 distinct nodes.

Projections after a traversal, `extendTree` or `trimTree` extend the right-associated
Core chain. For a loop, the first `snd` after the iterator belongs to
the loop. For arithmetic, the planner matches the factors of the interned
definition in order. In either case it translates the remaining projections
as a separate sequence, preserving their time and storage costs. The
planner visits only the original rows even when matching against library
definitions added to the table. Unrecognized iterations return status 3,
tag 38.

[ReportBlocks.surface](ReportBlocks.surface) implements the width,
inherited space and fresh storage calculations for the standard digits
report. [ReportBuild.surface](ReportBuild.surface) compiles each fixed
template with a budget of 4,096 visits. Its reversed chains omit identities
and delay composition until a parent needs a single row. A composition
frame can hold two trailing primitives such as consecutive projections.
It adds them in source order after compiling the prefix. This saves
child visits while preserving row order. For the [callback test](StepChecks.hs)
that passes a choice of `flip trimTree` or `extendTree` to a helper
using `foldl`, this reduces the loop template from 4,618 visits to
4,039.

[ReportIndex.surface](ReportIndex.surface) keeps the report rows in
first-use order. To find duplicates it checks the four primitives without
arguments in a short list and indexes other nodes by nine bits of a hash
of their arguments. It allocates branches only as needed and compares
the entire node within each bucket. A collision cannot change row numbers.

A generated report uses the same row format as a step, with header tag 8. An
inconsistent block or reference gives status 2, tag 39. Budget exhaustion
gives status 4. The host checks the table and prints the unsimplified
predictor with its model and schema.

```sh
out=$(mktemp -d)
printf 'step (_, (s, i)) = (i, s)\n' |
  cabal exec -- runghc -package=newlang -iself-host self-host/Bootstrap.hs --digits > "$out/Swap.cost.core"
cabal run -v0 newlang -- eval "$out/Swap.cost.core" '((2,3),(2,3))'
cabal exec -- runghc -package=newlang -iself-host self-host/Bootstrap.hs --digits \
  < examples/surface/LetCounter.surface > "$out/LetCounter.cost.core"
cabal run -v0 newlang -- eval "$out/LetCounter.cost.core" '((2,3),(2,3))'
cabal test report-test --test-show-details=direct
```

Swap returns `(5, 12)`. Its report has 10,722 tree nodes and 845 distinct
nodes before simplification. The local counter returns bounds of
`(89, 20)` for time and total space, including both uses of `total`.
[ReportTest.hs](ReportTest.hs) compares
the generated terms with the seed's translation of the emitted step and
checks bounds on 16 boundaries per program. The cases include one and
two projections after a list traversal and both fields of a list obtained
from `extendTree`. The translator's main expression nests nearly 40,000
bindings. The seed now [eliminates them](../experiments/let-optimization/README.md)
without rescanning each body. The explicit signature
of `predict` exercises the prover's handling of
[unused symbolic inputs](../experiments/predictor-proof/README.md).

For a faster check while editing the translator, run

```sh
cabal test report-test --test-options=--ir
```

This runs the two self-hosted compilers in the IR interpreter. Both modes
compare all reports with the seed, round-trip the predictors and run
them as Core on all 16 boundaries. Run the default test to exercise the
compilers' own lowering to Core as well.

Only `report-test` uses a 64 MiB GHC allocation area to reduce garbage
collection during generation. To use a smaller area on a memory-constrained
machine, run `cabal test report-test --test-options='+RTS -A4m -RTS'`.

## What the lexer comparison checks

[Check.hs](Check.hs) compiles the step once, supplies exact tree sizes and
a nonzero saved state, and compares its state and output with the expected
encoding of [Surface.Lexer](../src/Surface/Lexer.hs). It checks examples,
library modules, test inputs and the bootstrap compiler, including
malformed edits to each. The comparison matched 58,619 tokens across 200 files.
It also tests the compiled classifier on both ends of every pinned run
and on the remaining suffix, 5,566 checks in all.
Small cases also run through the IR interpreter with obligations enabled.
They cover ambiguous comment starts, qualification, string escapes,
Unicode, layout inside brackets, diagnostics and malformed raw requests.
For nested lets, the lexer test checks the position of each token with
the inner `in` before, at and after the binding column. Both compilers
also run the [same nested example](../test/cases/ok_nested_let.surface).
For well-formed requests a separate client calls `lexSource` directly
and compares both tokens and source diagnostics with the step.

The optional arena probe uses `advanceVal` on the step with the default
65,536 cells. It reports refusals separately and checks each completed
result. The observations below are for the Unicode lexer with 406,569
Core tree nodes. They are capacity observations for these inputs only.

| Instructions per file | Counter | Tic-tac-toe | Prelude |
| --- | --- | --- | --- |
| 2 million (default) | matched | matched | InstructionLimit |
| 7 million | matched | matched | matched |
| Forecast instructions | 38,717 | 1,894,078 | 6,886,797 |

## Design findings

The [lexer experiments](../experiments/lexer-design/README.md) isolate the
constructor-order failure and measure alternatives for validating raw
text and looking up Unicode classes.

* The seed uses Unicode case, alphanumeric and whitespace classes.
  [Classes.surface](Classes.surface) freezes their non-ASCII runs as
  data from GHC 9.12.4. The step classifies each character once in
  newlang. Each group covers up to 24 consecutive runs. Each block
  covers up to 12 groups. The widths let lookup skip whole blocks
  and groups. The current table has ten blocks. When changing the bootstrap
  Unicode version, review the output of
  `runghc self-host/GenerateClasses.hs > self-host/Classes.surface`.
* With `Tok` ordered as in the seed, checking `walk` used to exhaust
  the case budget. [Instance proof slicing](../experiments/proof-search/README.md)
  lets both orders pass. Putting `End`, `Keyword`, `Symbol` and `Op`
  first still gives a smaller Core tree. The explicit token encoding
  keeps this choice invisible to the caller.

## Numeric patterns

The first scanner carried a Boolean to remember a preceding dash.
[The regression case](../test/cases/ok_numeric_patterns.surface) shows
why direct lookahead used to be difficult.

```haskell
comment n (45:125:_) = n
comment n (10:xs) = comment (n + 1) xs
comment n (_:xs) = comment n xs
comment n [] = n
```

At `478de8a`, the compiler expanded 45 and 125 into successive
zero-headed pairs. Checking the example exceeded six seconds. Replacing
the literals with 1, 2 and 3 exposed a separate termination issue. On a
lone dash the first row learns that the tail is empty. The third row
still recurses on that tail. Forgetting its origin caused a spurious
termination error. Preserving the path and using
[checked literal comparisons](../docs/compiler.md#matching-numeric-literals)
let the example pass in about 0.12 seconds. The scanner now uses
lookahead for both block comments and escape sequences.

The comparison trades a cheap early mismatch for much smaller code
on large literals. To reproduce the following measurements, save this
program as `Single.surface`.

```haskell
match 125 = 1
match _ = 0
step (_,(_,i)) = (0,match (readNat 0 i))
```

```sh
newlang ir Single.surface | wc -l
printf '0\n125\n' | newlang stream Single.surface --backend interpreter --model digits --measure
```

The printed IR shrank from 1,276 lines to 27. The table shows execution
costs in the digits model, including the input decoder.

| Input | Structural time | Comparison time | Structural peak space | Comparison peak space |
| --- | ---: | ---: | ---: | ---: |
| 0 | 57 | 251 | 7 | 15 |
| 125 | 112,904 | 5,316 | 903 | 40 |

The structural test can reject zero immediately. Equality builds the
constant even on a miss. With the literal changed to 1,114,111 the old
checker exhausted a 1,500,000 KiB virtual memory limit. The new checker
used about 19 MiB of resident memory. The compact compilation does not
remove the cost of constructing large numbers on the reference machine.
