module Predicate (Predicate(..), universal) where

import Structure

newtype Predicate a = Predicate { holds :: a -> Bool }

universal :: Algebra Predicate
universal = Algebra
  { unit = Predicate (const True)
  , both = \p q -> Predicate $ \(x,y) -> holds p x && holds q y
  , choice = \p q -> Predicate (either (holds p) (holds q))
  , named = const id
  }
