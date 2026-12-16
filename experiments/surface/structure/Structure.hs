{-# LANGUAGE RankNTypes #-}
-- Static signature shared by declarations and their consumers.
module Structure (Algebra(..)) where

data Algebra k = Algebra
  { unit   :: k ()
  , both   :: forall a b. k a -> k b -> k (a,b)
  , choice :: forall a b. k a -> k b -> k (Either a b)
  , named  :: forall a. String -> k a -> k a
  }
