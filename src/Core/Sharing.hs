-- | Stable names can skip a visit to a shared Haskell input during
-- import. Structural interning decides node IDs.
module Core.Sharing (importShared) where

import Control.Monad.ST
import Control.Monad.ST.Unsafe (unsafeIOToST)
import Control.Monad.State.Strict
import qualified Data.IntMap.Strict as IM
import Data.STRef
import System.Mem.StableName

-- Use the full hash during this import. A bounded window can evict a
-- shared compiler loop before the next caller and expand its entire
-- call tree again. Check names for equality so a collision costs only
-- a visit. Neither names nor the table escape. The interner must be
-- idempotent. Subsequent passes memoize by structural ID.
importShared :: Traversable f => (a -> f a) -> (f b -> State st b) -> a -> State st b
importShared view insert root = state $ \initial -> runST $ do
  table <- newSTRef IM.empty
  let go !x = do
        name <- lift (unsafeIOToST (makeStableName x))
        let slot = hashStableName name
        cache <- lift (readSTRef table)
        case IM.lookup slot cache of
          Just (key,i) | key == name -> pure i
          _ -> do
            children <- traverse go (view x)
            !i <- state (runState (insert children))
            lift (modifySTRef' table (IM.insert slot (name,i)))
            pure i
  runStateT (go root) initial
