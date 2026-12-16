-- Library with no knowledge of any particular declaration.
module Render (Render(..), rendering) where

import Structure

newtype Render a = Render { render :: a -> String }

rendering :: Algebra Render
rendering = Algebra
  { unit = Render (const "")
  , both = \p q -> Render $ \(x,y) -> render p x ++ ", " ++ render q y
  , choice = \p q -> Render (either (render p) (render q))
  , named = \name p -> Render $ \x -> name ++ "(" ++ render p x ++ ")"
  }
