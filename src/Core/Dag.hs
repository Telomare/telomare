-- | Intern a Core tree in postorder for printing and hashing.
module Core.Dag (Node(..), Dag(..), emptyDag, intern, shareTerm, occurrences) where

import Control.Monad.State.Strict
import qualified Data.IntMap as IM
import qualified Data.IntMap.Strict as Strict
import qualified Data.Map.Strict as M
import Core.Sharing (foldSharedWith)
import Core.Term

data Node = NId | NZero | NFst | NSnd | NComp !Int !Int | NPair !Int !Int | NIter !Int
  deriving (Eq, Ord)

data Dag = Dag { dIds :: !(M.Map Node Int), dNodes :: !(IM.IntMap Node) }

-- IDs depend only on structural equality and first postorder occurrence.
-- Visiting an already interned subtree again cannot change the table.
intern :: Term -> State Dag Int
intern = foldSharedWith visit
  where
    visit go t = case t of
      Id -> node NId
      Zero -> node NZero
      Fst -> node NFst
      Snd -> node NSnd
      Comp a b -> two NComp a b
      Pair a b -> two NPair a b
      Iter h -> go h >>= node . NIter
      where
        two c a b = do
          i <- go a
          j <- go b
          node (c i j)
    node n = do
      d <- get
      case M.lookup n (dIds d) of
        Just i -> pure i
        Nothing -> do
          let i = M.size (dIds d)
          put (Dag (M.insert n i (dIds d)) (IM.insert i n (dNodes d)))
          pure i

-- Propagate the multiplicity of each parent to both children. Count
-- from the printed root only, excluding any preloaded library terms.
occurrences :: Int -> Dag -> IM.IntMap Integer
occurrences root dag = IM.foldrWithKey' step (IM.singleton root 1) (dNodes dag)
  where
    step i n counts = case IM.lookup i counts of
      Nothing -> counts
      Just k -> let add j = Strict.insertWith (+) j k in case n of
        NPair a b -> add a (add b counts)
        NComp a b -> add a (add b counts)
        NIter a -> add a counts
        _ -> counts

emptyDag :: Dag
emptyDag = Dag M.empty IM.empty

-- Reuse common fragments across independently built reports. The lazy
-- map ties each child reference to the same reconstructed node.
shareTerm :: Term -> Term
shareTerm t = terms IM.! root
  where
    (root,dag) = runState (intern t) emptyDag
    terms = IM.map expand (dNodes dag)
    expand n = case n of
      NId -> Id
      NZero -> Zero
      NFst -> Fst
      NSnd -> Snd
      NPair i j -> Pair (terms IM.! i) (terms IM.! j)
      NComp i j -> Comp (terms IM.! i) (terms IM.! j)
      NIter i -> Iter (terms IM.! i)
