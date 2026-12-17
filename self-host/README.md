# A lexer written in newlang

[Lexer.surface](Lexer.surface) exposes
`lexSource :: List Nat -> Either Diagnostic (List Token)` for a parser to
call directly. Pass Unicode scalar values for one file and keep the file
name with the caller. [Scanner.surface](Scanner.surface) produces located
tokens including EOF. [Layout.surface](Layout.surface) inserts virtual
braces and semicolons. Positions start at line 1, column 1. Only LF starts
a new line and a tab occupies one column.

This is the first source pass in the [self-hosting plan](../docs/self-hosting.md).
The Haskell seed still builds it with the ordinary checked prelude. The
bootstrap subset will need the list and text operations it uses, including
`map`, `foldl`, `span`, `break`, `equalBy` and `isChar`.

## Try it

From the repository root, run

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

## What the comparison checks

[Check.hs](Check.hs) compiles the step once, supplies exact tree sizes and
a nonzero saved state, and compares its state and output with the expected
encoding of [Surface.Lexer](../src/Surface/Lexer.hs). It checks examples,
library modules, test inputs and all six lexer modules, including malformed
edits to each. The comparison matched 31,395 tokens across 163 files.
It also tests the compiled classifier on both ends of every pinned run
and on the remaining suffix, 5,566 checks in all.
Small cases also run through the IR interpreter with obligations enabled.
They cover ambiguous comment starts, qualification, string escapes,
Unicode, layout inside brackets, diagnostics and malformed raw requests.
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
