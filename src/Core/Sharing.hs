-- | Stable names can skip a visit to a shared Haskell input during
-- import. Structural interning decides node IDs.
module Core.Sharing (importShared) where

import Control.Monad.ST
import Control.Monad.ST.Unsafe (unsafeIOToST)
import Control.Monad.State.Strict
import qualified Data.IntMap.Strict as IM
import Data.Bits ((.&.))
import Data.STRef
import System.Mem.StableName

-- Keep a bounded window even for large unshared inputs. Compare names
-- for equality so a collision or eviction only costs a visit. Neither
-- names nor the mutable table escape the import. The interner must be
-- idempotent. Subsequent passes memoize by structural ID without eviction.
importShared :: Traversable f => (a -> f a) -> (f Int -> State st Int) -> a -> State st Int
importShared view insert root = state $ \initial -> runST $ do
  table <- newSTRef IM.empty
  let go !x = do
        name <- lift (unsafeIOToST (makeStableName x))
        let slot = hashStableName name .&. 0x1ffff
        cache <- lift (readSTRef table)
        case IM.lookup slot cache of
          Just (key,i) | key == name -> pure i
          _ -> do
            children <- traverse go (view x)
            !i <- state (runState (insert children))
            lift (modifySTRef' table (IM.insert slot (name,i)))
            pure i
  runStateT (go root) initial
