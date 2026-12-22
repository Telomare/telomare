# Exact linear arithmetic for §12.2 rule 5

[Surface.Linear](../src/Surface/Linear.hs) decides whether a finite
conjunction of inequalities over naturals has a solution. Coefficients
and constants are arbitrary integers. Under unbounded computation the
procedure terminates and gives the correct answer in both directions.

At the interface, refuting premises together with −1−L ≥ 0 proves
L ≥ 0. Equalities use both directions. Splitting tests reduces Boolean
combinations to conjunctions. The symbolic executor also splits truncated
subtraction at zero. Multiplication by a constant is linear. Division
by a fixed positive constant k can use a = kq + r with 0 ≤ r < k.
A product of two unknowns or division by an unknown uses weaker facts.
The theorem concerns the linear system actually supplied by the prover.
Proving that a particular surface program generates sufficient facts is a
separate question.

## Domain and normalization

Add x ≥ 0 for every original variable exactly once. All subsequent
variables range over signed integers. Changing coordinates can turn
an originally nonnegative coordinate into a negative one. Its original
domain remains enforced by transforming the domain row with all others.

For A·x + c ≥ 0 with nonempty coefficients divide A by the positive
gcd g and replace c by floor(c/g). The new variable part is integral,
so this is an equivalence, including for negative c. Among rows with
identical coefficients retain the least constant. Constant rows check
directly. If all remaining constants are nonnegative the zero vector
works. Opposite rows with constants c,d require c+d ≥ 0. Equality forces
both rows tight. Every nonconstant normalized row has coprime coefficients.

## Eliminating a primitive equation

Take a forced equation or one of the boundary equations below. Its
coefficients have gcd one. Choose the smallest absolute nonzero
coefficient k and orient the equation positively at that variable x.

For k = 1 substitute the exact integer solution for x by subtracting
each row's x coefficient times the equation. All remaining assignments
extend uniquely. For k > 1 write the equation as

    kx + kQ(y) + R(y) = 0

by dividing every other coefficient and the constant by k with floor
rounding. Replace the old x by x′ − Q(y) in every row and in the equation.
This is an integer bijection. The new equation is kx′ + R(y) = 0.
Every other variable coefficient lies in [0,k−1], and at least one
is nonzero by coprimality. The gcd stays one because adding multiples
of k preserves common divisors. The minimum pivot strictly decreases,
so the unit substitution is eventually reached. This avoids losing
divisibility by treating a rational solution as integral.

## Projecting inequalities

For the chosen x write each lower row as p = ax + L and upper row as
n = −bx + U, with a,b positive. Keep rows independent of x. Every
feasible assignment satisfies all pairwise bounds

    bp + an = bL + aU ≥ 0.

These are precisely the conditions for the rational interval in x to
be nonempty. If either side has only unit coefficients, that endpoint
is integral. If a side is absent, an integer can always be chosen far
enough in the unbounded direction. Thus ordinary projection is exact in
these cases. In general an infeasible projection refutes the original.

For a sufficient test strengthen each pairwise bound to

    bL + aU ≥ (a−1)(b−1).

Given a solution of this projection, round the greatest lower endpoint
up to an integer x. Its attaining lower row has 0 ≤ p ≤ a−1. If some
upper row failed, n ≤ −1 would give bp + an ≤ b(a−1)−a, one less than
the strengthened bound. Thus the rounded integer satisfies every row.

If neither test decides, fix any feasible values of the other variables.
The least feasible integer x has some lower row with slack p in [0,a−1],
since otherwise x−1 works. Dually the greatest feasible integer has some
upper row with slack n in [0,b−1]. Either family covers every feasible
projection. Choose the cheaper family and try each slack value as an
equation with all rows retained. Opposite rows sum to c+d, so neither
slack can exceed that width. Each equation has primitive coefficients
because only the constant changed. A successful branch gives a witness,
and failure of all branches proves impossibility.

Before enumerating slacks, the solver may choose a smaller exhaustive
range. For Σ aᵢxᵢ ≤ c with c ≥ 0 and positive coefficients, explicit
nonnegative bounds for every involved coordinate imply
0 ≤ xᵢ ≤ floor(c/aᵢ). Each candidate is a unit equation. The solver
compares the number of values to the number of slack equations. This
alternative requires the sign evidence even after coordinate changes.

Every recursive projection removes a variable. Each boundary branch
removes a variable after finitely many equation reductions. Branching
is finite. This proves termination by induction on variable count.
The proof gives no small complexity bound. Projection can multiply
row counts, and boundary enumeration can grow with coefficient values.

## Connected constraints and testing

The prover adds constraints only after checking consistency. Previously
accepted disconnected components have solutions independent of the new
constraint or goal. Their assignments can be combined with any solution
of the connected component. This justifies the variable-closure filter
in `cone`. The argument requires the invariant that existing arithmetic
constraints are jointly satisfiable in every surviving world.

Run `cabal test --offline linear-test` for a deterministic comparison
against exhaustive enumeration in boxes of dimension one through four,
large integer cases and lists exceeding the old cutoff. Run
`cabal test --offline obligation-test` for [surface checks](../test/proofs/Completeness.hs)
against exact arithmetic and affine induction results. These checks support the
implementation audit. The mathematical argument is independent of the
finite test ranges.
