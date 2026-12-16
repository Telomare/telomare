-- Scope checking over an elaborated interface. The fold and the provider's
-- representation are deliberately absent from this module.
module Scope (Scope, domainOf, Interface(..), simple, hide) where

import Control.Monad (forM_, when)
import Control.Monad.State.Strict (gets)
import qualified Data.IntMap.Strict as IM
import Unify

newtype Scope = Scope Int deriving Eq

domainOf :: Scope -> Ty
domainOf (Scope i) = Rigid i

-- A normalized signature with its free local term references and nested
-- signatures (requirements, aliases, contracts, outstanding obligations).
-- The shape is recursive because a requirement may itself have a contract.
data Interface = Interface
  { signature :: Ty
  , references :: [(Scope,String)]
  , parts :: [(String,Interface)]
  }

simple :: Ty -> Interface
simple t = Interface t [] []

-- Resolve every path before looking for the private identity. In particular,
-- unifying an older unknown with a younger one can hide the dependency.
hide :: (Scope -> Infer Interface) -> Infer Interface
hide body = do
  stamp <- freshId
  let scope = Scope stamp
      check path t = do
        solved <- resolve t
        when (contains (domainOf scope) solved) $
          reject ("private domain escapes through " ++ path ++ ": " ++ pretty solved)
        pure solved
      visit path (Interface t refs children) = do
        solved <- check path t
        forM_ refs $ \(owner,name) -> when (owner == scope) $
          reject ("private name " ++ name ++ " escapes through " ++ path)
        nested <- mapM (\(label,item) -> (,) label <$> visit (path ++ "." ++ label) item) children
        pure (Interface solved refs nested)
  outward <- body scope >>= visit "result"
  older <- gets (filter (< stamp) . IM.keys . snd)
  forM_ older $ \i -> check ("outer ?" ++ show i) (U i)
  pure outward
