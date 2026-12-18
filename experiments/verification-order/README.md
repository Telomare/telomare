# Verification order and termination inference

Run `cabal build exe:newlang` and then `sh experiments/verification-order/check.sh`.
Both copies of the client should pass. With seed `ee1be80`, the script
prints `count decreasing argument 1` for Grow, accepts ZClient and fails
on Client with `cannot bound the recursion of @Grow.count`. The two
clients have identical contents. Adding `count n decreasing n` before
the equations in Grow makes both pass.

At that revision, [checkAll](../../src/Surface/Typed.hs) enumerated proof
candidates in module name order and then declaration order. Checking a
client's signature also checks the recursive functions it uses. If the
client came first, the retry tried measures on the caller while the
callee still lacked its inferred measure.

[verifyInterfaces](../../src/Surface/Typed/Verify.hs) now orders the linked
definitions by dependency, following references in bodies and contracts.
It includes generated helpers in the graph even when they have no
signature to verify. The [tests](../../test/Main.hs) cover both module
names, both declaration orders in one module and a provider that fails
to decrease its argument.

The bootstrap compiler exposed this problem when checking `Predict.rowsOf`.
The seed can now infer the measure for `ReportDemand.grow` before checking
that caller.
