-- | Target-independent binding schema extracted from an ordinary @.surface@ module.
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
  , extractSchema
  ) where

import Control.Monad (forM, when)
import Control.Monad.State.Strict
import Data.Graph (SCC(..), stronglyConnComp)
import qualified Data.Map.Strict as M
import qualified Data.Set as S

import Surface.Compile (Loaded(..))
import Surface.Parser (TypedModule(..))
import Surface.Syntax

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

data Scope = Scope
  { scDatas :: M.Map String DataDecl
  , scAliases :: M.Map String (Pos,Expr)
  }

-- Read the checked source declarations before structural erasure. An
-- imported abstract domain does not grant access to its constructor tags.
buildScope :: Loaded -> Either String (Scope, Bool)
buildScope Loaded{} = Left "bindgen requires checked source declarations"
buildScope CheckedSources{ldSources = sources, ldMain = name} = do
  src <- maybe (Left ("unknown main module " ++ name)) Right (M.lookup name sources)
  let m = typedBody src
      visible provider d = case exports provider of
        Nothing -> True
        Just names ->
          let public = map snd names
              constructor c = ("constructor " ++ c) `elem` public ||
                              (c `elem` public && c `notElem` map fst (parameters provider))
          in ddName d `elem` public && (("structure " ++ ddName d) `elem` public ||
                                       all (constructor . fst) (ddCons d))
      imported = [d | (_,i) <- modImports m, Just provider <- [M.lookup i sources],
                      d <- modData (typedBody provider), visible provider d]
      datas = M.fromList [(ddName d,d) | d <- imported ++ modData m]
      aliases = M.fromList [(n,(p,e)) | (p,n,e) <- wireAliases src]
  pure (Scope datas aliases,any ((== "step") . defName) (modDefs m))

type ResolveM = StateT (M.Map String TypeDef) (Either String)

resolveEntry :: Scope -> String -> ResolveM Type
resolveEntry scope name
  | Just (p,e) <- M.lookup name (scAliases scope) = resolveExpr scope p e
  | M.member name (scDatas scope) = resolveData scope noPos name
  | otherwise = lift (Left ("bindgen: module must define " ++ name))

resolveExpr :: Scope -> Pos -> Expr -> ResolveM Type
resolveExpr scope pos expr = case expr of
  EVar _ "Nat" -> pure TNat
  EVar _ "Bool" -> pure TBool
  EVar _ "Char" -> pure TChar
  EVar _ "Text" -> pure TText
  EVar _ "Raw" -> pure TAny
  EPair a b -> TPair <$> resolveExpr scope pos a <*> resolveExpr scope pos b
  EVar p name -> resolveData scope p name
  EApp (EVar _ "List") t -> TList <$> resolveExpr scope pos t
  _ -> lift (Left (show pos ++ ": unsupported type expression in bindgen: " ++ show expr))

resolveData :: Scope -> Pos -> String -> ResolveM Type
resolveData scope pos name = do
  seen <- gets (M.member name)
  if seen then pure (TData name) else do
    dd <- case M.lookup name (scDatas scope) of
      Just d -> pure d
      Nothing -> lift (Left (show pos ++ ": unknown data type " ++ name))
    when (null (ddCons dd)) $
      lift (Left (show (ddPos dd) ++ ": data type " ++ name ++ " has no constructors"))
    -- Reserve the entry before resolving fields to break recursive cycles.
    let placeholder = TypeDef name (all (null . snd) (ddCons dd)) S.empty []
    modify' (M.insert name placeholder)
    ctors <- forM (zip [0..] (ddCons dd)) $ \(tag, (cname, fexprs)) -> do
      fields <- mapM (resolveExpr scope (ddPos dd)) fexprs
      pure (Ctor cname tag fields)
    let td = TypeDef name (all (null . ctorFields) ctors) S.empty ctors
    modify' (M.insert name td)
    pure (TData name)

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

extractSchema :: Loaded -> Either String Schema
extractSchema l = do
  (scope, hasStep) <- buildScope l
  ((inp, out), defs) <- runStateT ((,) <$> resolveEntry scope "Input" <*> resolveEntry scope "Output") M.empty
  pure (Schema (ldMain l) (orderDefs defs) inp out hasStep)
