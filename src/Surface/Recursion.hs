-- Internal metadata for a whole step returning an additive binary
-- recurrence. The two children are in machine evaluation order.
module Surface.Recursion where

data Child = Minus !Int | Quotient !Int | Complement !Int
data Plan = Plan
  { threshold :: !Int, constantBase :: !(Maybe Int), bias :: !Int
  , first :: !Child, second :: !Child, linear :: !Bool
  }
