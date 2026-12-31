# Linear arithmetic

The verifier asks one question: do these inequalities over natural numbers
contradict each other? [Linear](../self-host/Linear.tel) answers "yes" or
"don't know". This page shows that a "yes" is right. A wrong "don't know" can
only cause a valid program to be rejected.

A row is a linear expression c + Σ kᵢxᵢ with integer coefficients and states
that it is at least zero. All variables are natural numbers. To prove a goal
r ≥ 0 from some rows, the verifier adds −1 − r ≥ 0 and asks for a
contradiction. This is exact, because r is an integer.

## Differences

Most rows compare two lengths, or one length with a constant. They have the
form y ≥ x + d, with a vertex for each variable and a vertex 0 that is fixed
at zero. The solver keeps the least value of each vertex that satisfies all
rows so far.

A new row adds an edge from x to y. If y is too small it is raised to x + d,
and then the vertices that depend on y, until nothing changes.

* Every raise is forced. By induction, each value is a lower bound in every
  solution.
* If nothing is left to raise, the values themselves satisfy all rows. So
  the rows are consistent, and the answer "no contradiction" is exact here.
* If vertex 0 has to be raised, there is no solution.
* Every raise goes back to the new edge. If it reaches x, there is a cycle
  of rows which says that x is greater than itself. There is no solution.

After 512 raises for one row, or at the first row of another form, the solver
switches to elimination. All original rows are still there.

## Elimination

To eliminate x, take every row where x has a positive coefficient, a·x + L ≥ 0,
and every row where it has a negative one, −b·x + U ≥ 0. Add x ≥ 0 to the
first kind. Each pair implies

    b·L + a·U ≥ 0

without x. Every solution of the old rows satisfies the new ones. So if the
new rows are contradictory, the old ones were too. A row whose constant is
negative and that has no positive coefficient is a contradiction, since the
variables are natural numbers.

Before that, each row is divided by the greatest common divisor of its
coefficients, and its constant is rounded down. The variable part is an
integer, so the row says the same as before over the integers. This is how
2x = 1 is refuted.

The converse does not hold. Rows can have a rational solution but no integer
one, and elimination does not see this in general. The solver also gives up
if a step has more than 512 pairs of rows or leaves more than 512 rows.

## Small ranges

Before it reports a claim, the verifier tries one more thing. A row such as
c − Σ kᵢxᵢ ≥ 0 with positive kᵢ bounds each xᵢ by c/kᵢ. If the smallest such
bound is below 32, it substitutes every value in the range. The rows
are contradictory if they are for each of them.

## What the rows leave out

A product of two unknowns is a new variable. The rows know that it is at
least as large as each factor if both are positive. For a division by an
unknown they know that the quotient is at most the dividend and the remainder
less than the divisor. Equality of [polynomials](obligations.md#polynomials)
is decided separately.

`FrontCheck.checkDifferenceBounds` tests the incremental solver, including
the switch to elimination. The arithmetic goals in
`test/corpus` compare complete programs with their results on small inputs.
