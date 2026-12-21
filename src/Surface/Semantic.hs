{-# LANGUAGE DeriveAnyClass #-}
-- | Allocate slots in syntax order, never in the order of a map keyed
-- by source spellings. The inverse tables belong to this invocation only.
module Surface.Semantic
  ( Origins, empty, canonical, referenceKey, references, originalName, originalPos
  , mapDef, mapProgram, special, linked ) where

import Control.Monad (foldM)
import Control.Monad.State.Strict
import Data.Binary (Binary)
import Data.ByteString (ByteString)
import Data.Char (isLower)
import Data.Functor.Identity (runIdentity)
import qualified Data.IntMap.Strict as IM
import qualified Data.Map.Strict as M
import qualified Data.Set as S
import GHC.Generics (Generic)
import Surface.IR
import Surface.Resolve (patVars)
import Surface.Syntax

type Scope = M.Map String String
data Origins = Origins
  { slots :: M.Map Pos Pos
  , sites :: IM.IntMap Pos
  , globals :: Scope
  , refs :: IM.IntMap String
  , names :: Scope
  }

empty :: Origins
empty = Origins M.empty IM.empty M.empty IM.empty M.empty

-- The lexer cannot produce NUL. Keep aliases single words so they can
-- also occur in the specializer's diagnostic templates.
alias :: String -> String -> State Origins String
alias kind n = do
  i <- gets (M.size . names)
  let key = '\0' : kind ++ show i
  modify' (\o -> o {names = M.insert key n (names o)})
  pure key

reference :: String -> State Origins String
reference n = do
  known <- gets (M.lookup n . globals)
  case known of
    Just key -> pure key
    Nothing -> do
      key <- alias "g" n
      modify' (\o -> o {globals = M.insert n key (globals o),
                        refs = IM.insert (IM.size (refs o)) n (refs o)})
      pure key

references :: Origins -> [String]
references = IM.elems . refs

referenceKey :: Origins -> String -> String
referenceKey o n = M.findWithDefault n n (globals o)

originalName :: Origins -> String -> String
originalName o n = M.findWithDefault n n (names o)

-- Preserve equality of sites. The elaborator distinguishes code and
-- recursive edges by this identity, including synthetic shared sites.
site :: Pos -> State Origins Pos
site p | p == noPos = pure p
site p = do
  o <- get
  case M.lookup p (slots o) of
    Just q -> pure q
    Nothing -> do
      let i = 1 + IM.size (sites o)
          q = Pos "" i 0
      put o {slots = M.insert p q (slots o),sites = IM.insert i p (sites o)}
      pure q

originalPos :: Origins -> Pos -> Pos
originalPos o p
  | posLine p == 0 = noPos
  | otherwise = sites o IM.! posLine p

-- The type checker recognizes these syntactic forms before lookup.
special :: String -> Bool
special n = elem n ["assert","derive","structure","layer","roll","descend",
                    "Nat","False","True","L","R","Unit","Cons","Nil"]

canonical :: Bool -> (String -> Bool) -> Def -> State Origins Def
canonical typed global = walk typed site local external
  where
    local n | typed && special n = pure n
            | otherwise = alias "v" n
    external n | global n = reference n
               | otherwise = pure n

mapDef :: (Pos -> Pos) -> (String -> String) -> Def -> Def
mapDef pos name = runIdentity . walk False (pure . pos) (pure . name) (pure . name)

walk :: Monad m => Bool -> (Pos -> m Pos) -> (String -> m String)
     -> (String -> m String) -> Def -> m Def
walk typed pos local external = definition M.empty
  where
    use sc n = maybe (external n) pure (M.lookup n sc)
    bind sc ns = do
      -- Repeated bindings must stay repeated so a bad pattern cannot
      -- hit the entry for one with distinct variables.
      let add m n | M.member n m = pure m
                  | otherwise = do k <- local n; pure (M.insert n k m)
      inner <- foldM add M.empty ns
      pure (M.union inner sc)
    patterns sc ps = do
      inner <- bind sc (map snd (concatMap patVars ps))
      let pat (PVar p n) = PVar <$> pos p <*> use inner n
          pat (PPair a b) = PPair <$> pat a <*> pat b
          pat (PCon p n xs) = PCon <$> pos p <*> pure n <*> mapM pat xs
          pat p = pure p
      (inner,) <$> mapM pat ps
    definition sc (Definition n p cs h sig ranks) =
      Definition <$> use sc n <*> pos p <*> mapM (clause sc) cs <*> traverse (header sc) h
                 <*> traverse (types sc) sig <*> pure ranks
    clause sc (Clause p ps e) = do
      (inner,ps') <- patterns sc ps
      Clause <$> pos p <*> pure ps' <*> expr inner e
    header sc (Header p ps a b c) = do
      (inner,ps') <- patterns sc ps
      let part = traverse (expr inner)
      Header <$> pos p <*> pure ps' <*> part a <*> part b <*> part c
    -- Lowercase variables in a signature bind in their own namespace.
    -- Linked signatures and annotations are runtime predicates instead.
    types sc es
      | not typed = mapM (expr sc) es
      | otherwise = do
          let vars (EVar _ n@(c:_)) | isLower c = [n]
              vars (EApp a b) = vars a ++ vars b
              vars (EPair a b) = vars a ++ vars b
              vars _ = []
              tvs = M.fromListWith min (zip (concatMap vars es) [0::Int ..])
          mapM (expr (M.map (("t\0" ++) . show) tvs)) es
    expr sc e = case e of
      EVar p n -> EVar <$> pos p <*> use sc n
      ENat{} -> pure e
      EUnreachable -> pure e
      EApp a b -> EApp <$> go a <*> go b
      ELambda p coverage ps b -> do
        (inner,ps') <- patterns sc ps
        ELambda <$> pos p <*> pure coverage <*> pure ps' <*> expr inner b
      ELet p ds b -> do
        inner <- bind sc (map defName ds)
        ELet <$> pos p <*> mapM (definition inner) ds <*> expr inner b
      EIf p a b c -> EIf <$> pos p <*> go a <*> go b <*> go c
      ECase p a alts -> do
        let branch (pat,b) = do
              (inner,ps) <- patterns sc [pat]
              (head ps,) <$> expr inner b
        ECase <$> pos p <*> go a <*> mapM branch alts
      EPair a b -> EPair <$> go a <*> go b
      EAnn p a b -> EAnn <$> pos p <*> go a <*> (head <$> types sc [b])
      where go = expr sc

-- All provenance-bearing fields of the IR, including nested assertions.
mapProgram :: (Pos -> Pos) -> (String -> String) -> (String -> String) -> Program -> Program
mapProgram pos name message prog = prog
  { progInsts = IM.map inst (progInsts prog), progStepPos = pos (progStepPos prog)
  , progMain = block (progMain prog) }
  where
    inst i = i {instName = name (instName i),instPos = pos (instPos i),
                instBody = block (instBody i),instMeasure = block <$> instMeasure i}
    block (Block ss a) = Block (map stmt ss) a
    oblig (Oblig p msg) = Oblig (pos p) (message msg)
    stmt s = case s of
      SLet x (RIf a b c) -> SLet x (RIf a (block b) (block c))
      SLet{} -> s
      SUniversal{} -> s
      SOblig o b -> SOblig (oblig o) (block b)
      SAssume b -> SAssume (block b)
      SFail o -> SFail (oblig o)
      SDecr p i j a b -> SDecr (pos p) i j a b

-- Each definition has a local content hash, with free references numbered
-- by first occurrence. Link these by graph index so cycles, repeated uses
-- and two distinct copies of the same body are all unambiguous. A second
-- table records which sites coincide across generated definitions.
data Graph = Graph [Node] [StoreLayout] deriving (Generic,Binary)
data Node = Node
  { bodyHash :: ByteString
  , intrinsicName :: String
  , privileged :: Bool
  , storeId :: Int
  , dependencies :: [Int]
  , sharedSites :: [Pos]
  } deriving (Generic,Binary)
data StoreLayout = StoreLayout
  { eagerBindings :: [Int]
  , imports :: [Int]
  , enumerations :: [DataDecl]
  } deriving (Generic,Binary)

linked :: (Def -> ByteString) -> String -> Module -> M.Map String Module -> String
       -> Maybe (Graph,Module,M.Map String Module,String,Program -> Program)
linked hash entry pre mods owner
  | M.notMember owner mods || M.size index /= length defs || M.notMember entry index = Nothing
  | any (any (not . null . snd) . ddCons) (concatMap modData stores) = Nothing
  | otherwise = Just (Graph nodes bindings,assemble pre,M.map assemble reachable,global entry,restore)
  where
    -- Typed definitions have unique symbols. Only the kernel retains
    -- primitive enumeration declarations. Preserve store order for eager
    -- values, but do not pull unused functions into the executable key.
    -- Number modules from the host in import order. Moving a module or
    -- changing its filename must not renumber the dependency graph.
    visitModules _ [] = []
    visitModules seen (n:ns)
      | S.member n seen = visitModules seen ns
      | otherwise = n : visitModules (S.insert n seen) (map snd (modImports (mods M.! n)) ++ ns)
    modules = visitModules S.empty [owner]
    reachable = M.restrictKeys mods (S.fromList modules)
    stores = pre : map (mods M.!) modules
    defs = concatMap modDefs stores
    index = M.fromList [(defName d,d) | d <- defs]
    eager m = [defName d | d <- modDefs m, defArity d == 0]
    visit _ [] = []
    visit seen (n:ns)
      | S.member n seen = visit seen ns
      | otherwise =
          let (d,o) = runState (canonical False (flip M.member index) (index M.! n)) empty
          in (n,d,o) : visit (S.insert n seen) (references o ++ ns)
    ordered = visit S.empty (entry : concatMap eager stores)
    ids = M.fromList [(n,i) | (i,(n,_,_)) <- zip [0..] ordered]
    -- These names have semantics in evaluation, unlike diagnostic labels.
    fixed n = elem n ["step","@universal","Nat","same"]
    global n | fixed n = n
             | otherwise = "\0d" ++ show (ids M.! n)
    local n k = global n ++ "." ++ k
    rename n o k = case M.lookup k (names o) of
      Nothing -> k
      Just x | referenceKey o x == k -> global x
             | otherwise -> local n k
    node (n,d,o) = do
      ps <- traverse site (sites o)
      let move p | p == noPos = p
                 | otherwise = ps IM.! posLine p
          body = mapDef move (rename n o) d
          intrinsic = elem n ["Nat","same"] && posFile (defPos (index M.! n)) == "<prelude>"
          body' | intrinsic = body {defPos = (defPos body) {posFile = "<prelude>"}}
                | otherwise = body
          -- Include intrinsic roles in the hash even when bodies agree.
          role = if fixed n then n else ""
          edges = map (ids M.!) (references o)
      pure (Node (hash d) role intrinsic (owners M.! n) edges (IM.elems ps),(n,body'))
    enum d = do
      p <- site (ddPos d)
      pure d {ddPos = p}
    -- The import graph determines which stores run, and in what order.
    moduleIds = M.fromList (zip modules [1..])
    owners = M.fromList [(defName d,i) | (i,m) <- zip [0..] stores,d <- modDefs m]
    store m = do
      ds <- mapM enum (modData m)
      pure (StoreLayout (map (ids M.!) (eager m)) (map ((moduleIds M.!) . snd) (modImports m)) ds)
    ((pairs,bindings),origins) =
      runState ((,) <$> mapM node ordered <*> mapM store stores) empty
    nodes = map fst pairs
    bodies = M.fromList (map snd pairs)
    assemble m = m {modDefs = [b | d <- modDefs m, Just b <- [M.lookup (defName d) bodies]],
                    modData = [d {ddPos = M.findWithDefault noPos (ddPos d) (slots origins)} | d <- modData m]}
    labels = M.fromList [(rename n o k,x) | (n,_,o) <- ordered, (k,x) <- M.toList (names o)]
    label n = M.findWithDefault n n labels
    restore = mapProgram (originalPos origins) label (unwords . map label . words)
