-- A refutation checker. No Surface statements, tree operations or calls.
module Logic (Formula(..), Problem, Proof(..), replay, unpack, variables) where

import qualified Data.IntSet as IS
import Surface.Linear (Lin, lvars, unsat)

-- A row means that its expression is nonnegative. Empty conjunctions
-- are true, empty disjunctions false. A problem includes the negated goal.
data Formula = Row Lin | All [Formula] | Any [Formula] deriving (Eq,Show)
type Problem = [Formula]
data Proof = Clash | Cases Int [Proof] deriving (Eq,Show)

variables :: Formula -> IS.IntSet
variables (Row l) = lvars l
variables (All fs) = IS.unions (map variables fs)
variables (Any fs) = IS.unions (map variables fs)

unpack :: Problem -> ([Lin],[[Formula]])
unpack = foldr add ([],[])
  where
    add (Row l) (rows,choices) = (l:rows,choices)
    add (All fs) rest = foldr add rest fs
    add (Any fs) (rows,choices) = (rows,fs:choices)

-- Index into this goal's choices, then prove every alternative impossible.
-- A certificate cannot supply a premise, a branch condition or a new row.
replay :: Problem -> Proof -> Bool
replay problem proof = case proof of
  Clash -> unsat rows
  Cases i children -> case splitAt i choices of
    (before,arms:after) | i >= 0 ->
      let rest = map Row rows ++ map Any (before ++ after)
      in length arms == length children &&
         and (zipWith (\arm p -> replay (arm:rest) p) arms children)
    _ -> False
  where (rows,choices) = unpack problem
