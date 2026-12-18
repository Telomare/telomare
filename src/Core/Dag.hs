-- | Structural Core IDs are local to a table. Children precede parents.
-- Stable names are used only when importing a Haskell tree.
module Core.Dag
  ( Node(..), Dag(..), Graph(..), Build, emptyDag, insertNode, intern
  , fromTerm, canonical, internCanonical, toTerm, shareTerm, compose
  , foldNodes, memoNodes, Query, Memo, memoContexts, memoWhen, occurrences, weights, treeSize
  ) where

import Control.Monad.State.Strict
import qualified Data.IntMap as IM
import qualified Data.IntMap.Strict as Strict
import qualified Data.Map.Strict as M
import Core.Sharing (importShared)
import Core.Syntax

data Dag = Dag
  { dIds :: !(M.Map (Node Int) Int)
  , dNodes :: !(IM.IntMap (Node Int))
  }

data Graph = Graph { rootId :: !Int, graphDag :: !Dag }
type Build = State Dag

emptyDag :: Dag
emptyDag = Dag M.empty IM.empty

insertNode :: Node Int -> Build Int
insertNode n = do
  d <- get
  case M.lookup n (dIds d) of
    Just i -> pure i
    Nothing -> do
      let i = M.size (dIds d)
      put (Dag (M.insert n i (dIds d)) (IM.insert i n (dNodes d)))
      pure i

-- Visiting an already interned subtree cannot change first postorder IDs.
intern :: Term -> Build Int
intern = importShared view insertNode

fromTerm :: Term -> Graph
fromTerm t = uncurry Graph (runState (intern t) emptyDag)

-- A lazy table lets a consumer skip unneeded children, with one result
-- per distinct node even when multiple edges point to it.
foldNodes :: (Node a -> a) -> Dag -> IM.IntMap a
foldNodes f d = results
  where results = IM.map (f . fmap (results IM.!)) (dNodes d)

-- For rewrites which allocate new IDs or need to inspect a whole chain.
-- Memoize only visited nodes, separately for each pass.
type Rewrite m a = StateT (IM.IntMap a) m a

memoNodes :: Monad m => ((Int -> Rewrite m a) -> Int -> Rewrite m a) -> Int -> m a
memoNodes visit root = evalStateT (go root) IM.empty
  where
    go i = do
      hit <- gets (IM.lookup i)
      case hit of
        Just x -> pure x
        Nothing -> do
          x <- visit go i
          modify' (Strict.insert i x)
          pure x

type Memo ctx a m = StateT (M.Map (Int,ctx) a) m
type Query node ctx m a = node -> ctx -> Memo ctx a m a

-- | A node may be visited with different inputs, for example an output
-- demand or a composition suffix. Share one cache across all queries in
-- the driver, scoped to a single graph and its fixed analysis parameters.
-- The visitor can cache failure by returning it as a value. Its effects
-- run only on cache misses, so they must be safe to skip on repeated visits.
memoContexts :: (Monad m, Ord ctx)
             => (node -> Int)
             -> (Query node ctx m a -> Query node ctx m a)
             -> (Query node ctx m a -> Memo ctx a m b)
             -> m b
memoContexts = memoWhen (const True)

-- | Cheap leaves can be faster to evaluate than to look up, especially
-- when their context is large. Bypassed visits still use the same query
-- for their children.
memoWhen :: (Monad m, Ord ctx)
         => (node -> Bool) -> (node -> Int)
         -> (Query node ctx m a -> Query node ctx m a)
         -> (Query node ctx m a -> Memo ctx a m b)
         -> m b
memoWhen cache nodeId visit driver = evalStateT (driver go) M.empty
  where
    go node ctx | not (cache node) = visit go node ctx
    go node ctx = do
      let key = (nodeId node,ctx)
      hit <- gets (M.lookup key)
      case hit of
        Just x -> pure x
        Nothing -> do
          x <- visit go node ctx
          modify' (M.insert key x)
          pure x

-- Reindex reachable nodes in left-to-right postorder. Printing seeds
-- the destination with the library so abbreviation numbers stay stable.
copy :: Graph -> Build Int
copy (Graph root d) = memoNodes visit root
  where visit go i = traverse go (dNodes d IM.! i) >>= lift . insertNode

-- Both inputs are canonical. Reassociate by walking just the right spine
-- of the left operand, never the contents of a pair.
compose :: Int -> Int -> Build Int
compose a b = do
  ns <- gets dNodes
  case (ns IM.! a,ns IM.! b) of
    (NId,_) -> pure b
    (_,NId) -> pure a
    (NComp x y,_) -> compose y b >>= insertNode . NComp x
    _ -> insertNode (NComp a b)

canonical :: Term -> Graph
canonical t = uncurry Graph (runState (internCanonical t) emptyDag)

-- Most generated terms are canonical already. Import them straight into
-- the destination. Otherwise discard the temporary IDs before copying
-- reachable normalized nodes, preserving deterministic postorder numbers.
internCanonical :: Term -> Build Int
internCanonical t = do
  initial <- get
  root <- intern t
  nodes <- gets dNodes
  if any (changes nodes) nodes then do
    put initial
    copy (uncurry Graph (runState (normalize nodes root) emptyDag))
  else pure root
  where
    changes nodes (NComp a b) = case nodes IM.! a of
      NId -> True
      NComp{} -> True
      _ -> nodes IM.! b == NId
    changes _ _ = False

-- Thread the normalized suffix through a composition. Building each left
-- prefix separately can allocate quadratically many intermediate nodes.
-- The suffix belongs in the key because a shared prefix can have several
-- continuations, and a shared chain of identities can collapse to one.
normalize :: IM.IntMap (Node Int) -> Int -> Build Int
normalize nodes root = do
  ident <- insertNode NId
  let visit go i suffix = case nodes IM.! i of
        NId -> pure suffix
        NComp a b -> go b suffix >>= go a
        n -> do
          headId <- traverse (`go` ident) n >>= lift . insertNode
          if suffix == ident then pure headId else lift (insertNode (NComp headId suffix))
  memoContexts id visit (\go -> go root ident)

toTerm :: Graph -> Term
toTerm (Graph root d) = foldNodes rebuild d IM.! root

shareTerm :: Term -> Term
shareTerm = toTerm . fromTerm

weights :: Dag -> IM.IntMap Integer
weights = foldNodes (foldl' (+) 1)

treeSize :: Graph -> Integer
treeSize (Graph root d) = weights d IM.! root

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
