-- | A traversal-local cache for folds over shared, immutable syntax.
-- A stable name is only a shortcut for an already computed result.
-- Missing sharing, hash collisions and eviction must all be harmless.
module Core.Sharing (foldShared, foldSharedWith) where

import Control.Monad.ST
import Control.Monad.ST.Unsafe (unsafeIOToST)
import Control.Monad.State.Strict
import Data.Bits ((.&.))
import qualified Data.IntMap.Strict as IM
import Data.STRef
import System.Mem.StableName

-- Keep only a bounded window, even for a large, completely unshared
-- input. Compare names for equality, never just their hash. The only IO
-- observes the identity of a forced node. Neither names nor mutable
-- tables escape the traversal. The stateful form is only for idempotent
-- interning: revisiting a node must give the same result and leave the
-- accumulated state unchanged. Count occurrences separately on the DAG.
foldSharedWith :: (forall m. Monad m => (a -> StateT st m b) -> a -> StateT st m b)
               -> a -> State st b
foldSharedWith visit root = state $ \initial -> runST $ do
  table <- newSTRef IM.empty
  let go !x = do
        name <- lift (unsafeIOToST (makeStableName x))
        let slot = hashStableName name .&. 0x1ffff
        cache <- lift (readSTRef table)
        case IM.lookup slot cache of
          Just (key,y) | key == name -> pure y
          _ -> do
            !y <- visit go x
            lift (modifySTRef' table (IM.insert slot (name,y)))
            pure y
  runStateT (go root) initial

foldShared :: (forall m. Monad m => (a -> m b) -> a -> m b) -> a -> b
foldShared visit root = evalState (foldSharedWith visit root) ()
