-- Internal metadata for a whole step returning an additive binary
-- recurrence. The two children are in machine evaluation order.
module Surface.Recursion where

import Core.Term (Term)

data Child = Minus !Int | Quotient !Int | Complement !Int
data Plan = Plan
  { threshold :: !Int, constantBase :: !(Maybe Int), bias :: !Int
  , first :: !Child, second :: !Child, linear :: !Bool
  }

-- Compiled is a public record. Keep the original term with the plan so
-- replacing cStep cannot accidentally apply it to different code.
data Link = Link Term Plan
