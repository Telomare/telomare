-- | Intern a Core tree in postorder for printing and hashing.
module Core.Dag (Node(..), Dag(..), emptyDag, intern) where

import Control.Monad.State.Strict
import qualified Data.IntMap as IM
import qualified Data.Map.Strict as M
import Core.Term

data Node = NId | NZero | NFst | NSnd | NComp !Int !Int | NPair !Int !Int | NIter !Int
  deriving (Eq, Ord)

data Dag = Dag { dIds :: !(M.Map Node Int), dNodes :: !(IM.IntMap Node), dUses :: !(IM.IntMap Int) }

intern :: Term -> State Dag Int
intern t = case t of
  Id -> node NId
  Zero -> node NZero
  Fst -> node NFst
  Snd -> node NSnd
  Comp a b -> two NComp a b
  Pair a b -> two NPair a b
  Iter h -> intern h >>= node . NIter
  where
    two c a b = do
      i <- intern a
      j <- intern b
      node (c i j)
    node n = do
      d <- get
      case M.lookup n (dIds d) of
        Just i -> do
          put d { dUses = IM.insertWith (+) i 1 (dUses d) }
          pure i
        Nothing -> do
          let i = M.size (dIds d)
          put d { dIds = M.insert n i (dIds d), dNodes = IM.insert i n (dNodes d)
                , dUses = IM.insert i 1 (dUses d) }
          pure i

emptyDag :: Dag
emptyDag = Dag M.empty IM.empty IM.empty
