-- Infer which occurrences of the field domain really have to agree.
-- The declaration and its executable algebra stay unchanged.
module IndexedFamily (inferIndexed, verifyIndexed) where

import Control.Monad (forM_, replicateM, unless)
import Control.Monad.State.Strict (get, put, runState, state, mapStateT)
import Data.Bifunctor (first)
import Data.List (nub)
import Families
import Scope
import Unify

-- Specialize each K in a requirement pointwise. In the requirement,
-- indices 0 and 1 stand for the left and right component domains.
-- In the family, each index stands for an independent instantiation.
check :: Library -> Ty -> [Ty] -> [Ty] -> Infer ()
check lib family left right = forM_ lib $ \(Req name spec impl) ->
  mapStateT (first ((name ++ ": ") ++)) $
    impl >>= unify (expand (spec (Index 0) (Index 1)))
  where
    component i side = (if side == 0 then left else right) !! i
    expand (K d) = atIndices (\i -> atIndices (component i) d) family
    expand (Bin op a b) = Bin op (expand a) (expand b)
    expand t = t

-- No equation from the probe is evidence. Check the handlers again
-- with distinct, rigid left and right components for every index.
verifyIndexed :: Library -> Ty -> Infer ()
verifyIndexed lib family = do
  let slots (Index i) = [i]
      slots (Bin _ x y) = slots x ++ slots y
      slots _ = []
      ids = nub (slots family)
      n = length ids
      bind 0 fields = do
        let (left,right) = splitAt n fields
        check lib family left right
        pure (simple one)
      bind k fields = hide $ \s -> bind (k-1) (domainOf s:fields)
  unless (operation family && ids == [0..n-1]) (reject "expected a normalized operation family")
  _ <- bind (2*n) []
  pure ()

inferIndexed :: Library -> Infer Ty
inferIndexed lib = do
  unary <- inferFamily lib
  let number _ = state (\i -> (Index i,i+1))
      (loose,n) = runState (indicesWith number unary) 0
  before <- get
  fields <- replicateM n fresh
  -- One flexible domain per occurrence, shared by the two components
  -- during probing. A constraint in either component joins the slots.
  check lib loose fields fields
  solved <- mapM resolve fields
  let classes = zip (nub solved) (map Index [0..])
      name i = maybe (reject "missing index") pure (lookup (solved !! i) classes)
  candidate <- indicesWith name loose
  put before
  verifyIndexed lib candidate
  pure candidate
