-- | Target-independent binding schema extracted from an ordinary @.tel@ module.
--
-- A module designates its host boundary with @Input@ and @Output@ (either as
-- @data@ declarations or wire aliases such as @wire Output = List Action@). Only the types transitively reachable from
-- @Input@ and @Output@ are exported to the host; internal state types stay
-- private.
--
-- Layout follows spec §9.3:
--   * A @data@ declaration whose constructors all have zero fields encodes as
--     a bare numeral @0, 1, ...@ ('tdBare' = True).
--   * Any other @data@ declaration encodes as @(tag, [field1, ..., fieldN])@
--     ('tdBare' = False).
module Bindgen.Schema
  ( Schema(..)
  , TypeDef(..)
  , Ctor(..)
  , Type(..)
  , orderDefs
  ) where

import Data.Graph (SCC(..), stronglyConnComp)
import qualified Data.Map.Strict as M
import qualified Data.Set as S


data Type
  = TNat
  | TBool
  | TChar
  | TText
  | TAny
  | TList Type
  | TPair Type Type
  | TData String
  deriving (Eq, Ord, Show)

data Ctor = Ctor
  { ctorName :: String
  , ctorTag :: Int
  , ctorFields :: [Type]
  } deriving (Eq, Ord, Show)

data TypeDef = TypeDef
  { tdName :: String
  , tdBare :: Bool                -- ^ True iff all constructors have 0 fields (bare numeral)
  , tdCycleGroup :: S.Set String  -- ^ Non-empty iff this type is directly or mutually recursive
  , tdCtors :: [Ctor]
  } deriving (Eq, Ord, Show)

data Schema = Schema
  { scName :: String
  , scDefs :: [TypeDef]           -- ^ Reachable data declarations in topological order
  , scInput :: Type
  , scOutput :: Type
  , scHasStep :: Bool
  } deriving (Eq, Show)

typeRefs :: Type -> S.Set String
typeRefs t = case t of
  TList a -> typeRefs a
  TPair a b -> S.union (typeRefs a) (typeRefs b)
  TData n -> S.singleton n
  _ -> S.empty

orderDefs :: M.Map String TypeDef -> [TypeDef]
orderDefs defs = concatMap annotate sccs
  where
    edges td = S.toList (S.unions [typeRefs f | c <- tdCtors td, f <- ctorFields c])
    sccs = stronglyConnComp [(td, tdName td, edges td) | td <- M.elems defs]
    annotate (AcyclicSCC td)
      | tdName td `elem` edges td = [td { tdCycleGroup = S.singleton (tdName td) }]
      | otherwise = [td]
    annotate (CyclicSCC tds) =
      let grp = S.fromList (map tdName tds)
      in [td { tdCycleGroup = grp } | td <- tds]
