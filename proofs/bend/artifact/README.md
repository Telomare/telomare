# Proofs about the compiler's own output

The laws in [../LAWS.bend](../LAWS.bend) are about the Core semantics in
Spec.bend. The laws here are about a program the compiler actually
produced. [Counter.bend](Counter.bend) is the Core step of
examples/counter.tel, written by

    telomare compile examples/counter.tel --emit bend

It contains the same terms as `--emit core`, built from the constructors
of Spec.bend (Id, Drop, Fst, Snd, Both, Then, Iter). The CLI test fails
if the compiler's output stops matching the checked-in file, so the
proofs cannot drift from the compiler.

[LAWS.bend](LAWS.bend) states, and [PROOF.bend](PROOF.bend) proves:

| law | statement |
| --- | --- |
| add_trip | one trip of the loop body in `add` prepends a zero |
| add_loop | the loop runs the body once per right-spine node of its fuel (induction on the fuel) |
| add_trees | `add (a, b)` prepends one zero to `a` per right-spine node of `b`, for all trees |
| add_numerals | on numerals, `add` is addition |
| counter_step | the compiled step maps `(u, (s, i))` to `(s+i, s+i)` |

[Num.bend](Num.bend) has unary numbers, the numeral encoding and `shift`.
add_trees holds for any trees, not just numerals, so a compiler that
swapped the arguments of `add` is rejected even though addition commutes.

[check.sh](check.sh) runs the proofs, then checks in parallel that six
changes are rejected: four changes to the compiled program (swapped
arguments, a lost payload, a wrong loop flag, a wrong output), a wrong
law and a wrong induction step. The parent [check.sh](../check.sh) runs it.

Scope: this proves what the step computes. It does not prove the
compiler correct for other programs, and it does not cover the bounds.
Generating the module for a new example and proving its laws is the
same workflow; the proofs are written by hand.
