-- | Target-independent binding schema extracted from an ordinary @.nl@ module.
--
-- A module designates its host boundary with @Input@ and @Output@ (either as
-- @data@ declarations or predicate aliases such as @Output xs = List Action xs@
-- or @Output = List Action@). Only the types transitively reachable from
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

import Control.Monad (forM, unless, when)
import Control.Monad.State.Strict
import Data.Graph (SCC(..), stronglyConnComp)
import qualified Data.Map.Strict as M
import qualified Data.Set as S

import Surface.Compile (Loaded(..))
import Surface.Resolve (Resolved(..), fvExpr, resolveProgram)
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
  , scAliases :: M.Map String Def
  }

-- Build the lexical type/alias scope visible to the main module.
buildScope :: Loaded -> Either String (Scope, Bool)
buildScope l = do
  let res = resolveProgram (ldPrelude l) (ldModules l) (ldMain l)
  unless (null (resErrors res)) (Left (unlines (resErrors res)))
  mainMod <- maybe (Left ("unknown main module " ++ ldMain l)) Right (M.lookup (ldMain l) (ldModules l))
  let fromMod m = Scope
        (M.fromList [(ddName d, d) | d <- modData m])
        (M.fromList [(defName d, d) | d <- modDefs m])
      merge a b = Scope (M.union (scDatas a) (scDatas b)) (M.union (scAliases a) (scAliases b))
      pre = fromMod (ldPrelude l)
  imported <- forM (modImports mainMod) $ \(p, name) ->
    case M.lookup name (ldModules l) of
      Just m -> Right (fromMod m)
      Nothing -> Left (show p ++ ": unknown module " ++ name)
  let scope = foldl merge (fromMod mainMod) (imported ++ [pre])
      hasStep = any ((== "step") . defName) (modDefs mainMod)
  pure (scope, hasStep)

type ResolveM = StateT (M.Map String TypeDef) (Either String)

-- Extract a type expression from a single-clause predicate alias:
--   Alias = Expr
--   Alias x = Expr x   (where x is not free in Expr)
aliasExpr :: Def -> Either String Expr
aliasExpr d = case defClauses d of
  [Clause _ [] body] -> Right body
  [Clause _ [PVar _ v] (EApp f (EVar _ v'))]
    | v == v', not (S.member v (fvExpr f)) -> Right f
  _ -> Left (show (defPos d) ++ ": " ++ defName d
             ++ " must be a data declaration or a simple type alias for bindgen")

resolveEntry :: Scope -> String -> ResolveM Type
resolveEntry scope name
  | Just _ <- M.lookup name (scDatas scope) = resolveData scope S.empty noPos name
  | Just d <- M.lookup name (scAliases scope) = do
      e <- lift (aliasExpr d)
      resolveExpr scope (S.singleton name) (defPos d) e
  | otherwise = lift (Left ("bindgen: module must define " ++ name))

resolveExpr :: Scope -> S.Set String -> Pos -> Expr -> ResolveM Type
resolveExpr scope visiting pos expr = case expr of
  EVar _ "Nat" -> pure TNat
  EVar _ "Bool" -> pure TBool
  EVar _ "Char" -> pure TChar
  EVar _ "Text" -> pure TText
  EVar _ "Any" -> pure TAny
  EVar p name
    | S.member name visiting -> lift (Left (show p ++ ": cyclic type alias " ++ name))
    | Just _ <- M.lookup name (scDatas scope) -> resolveData scope visiting p name
    | Just d <- M.lookup name (scAliases scope) -> do
        e <- lift (aliasExpr d)
        resolveExpr scope (S.insert name visiting) (defPos d) e
    | otherwise -> lift (Left (show p ++ ": unsupported type name in bindgen: " ++ name))
  EApp (EVar _ "List") t -> TList <$> resolveExpr scope visiting pos t
  EApp (EApp (EVar _ "Pair") a) b -> TPair <$> resolveExpr scope visiting pos a <*> resolveExpr scope visiting pos b
  _ -> lift (Left (show pos ++ ": unsupported type expression in bindgen: " ++ show expr))

resolveData :: Scope -> S.Set String -> Pos -> String -> ResolveM Type
resolveData scope visiting pos name = do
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
      fields <- mapM (resolveExpr scope visiting (ddPos dd)) fexprs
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
