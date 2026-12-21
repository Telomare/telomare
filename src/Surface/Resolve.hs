-- | Name resolution (spec 13.2): purely lexical, right after parsing. It
-- reports unbound names, warns about shadowing and unused definitions
-- (13.4), and finds which definitions are recursive (item 11).
module Surface.Resolve
  ( Resolved (..), resolveProgram
  , fvExpr, fvDef, fvTypedDef, contractNames, reachableDefs, patVars, dataDefs, builtinNames
  ) where

import Control.Monad (forM_, when)
import Control.Monad.State.Strict
import Data.Graph (SCC (..), stronglyConnComp)
import qualified Data.Map as M
import qualified Data.Set as S

import Surface.Syntax

data Resolved = Resolved
  { resRecursive :: S.Set Pos       -- ^ definitions that can reach themselves
  , resWarnings :: [String]
  , resErrors :: [String]
  }

builtinNames :: [String]
builtinNames = ["+", "-", "*", "/", "%", "==", "/=", "<", "<=", ">", ">=", "fst", "snd"]

patVars :: Pat -> [(Pos, String)]
patVars p = case p of
  PVar q x -> [(q, x)]
  PPair a b -> patVars a ++ patVars b
  PCon _ _ ps -> concatMap patVars ps
  _ -> []

fvExpr :: Expr -> S.Set String
fvExpr = freeExpr Linked

-- Type annotations become executable predicates after linking. A public
-- source contract also exposes constructor names used only in patterns.
data References = Source | Contract | Linked deriving Eq

contractNames :: [Pat] -> [Expr] -> S.Set String
contractNames _ [] = S.empty
contractNames ps xs = under Contract ps (S.unions (map (freeExpr Contract) xs))

under :: References -> [Pat] -> S.Set String -> S.Set String
under mode ps body =
  let vars = S.fromList (map snd (concatMap patVars ps))
      names (PCon _ n args) = n : concatMap names args
      names (PPair a b) = names a ++ names b
      names _ = []
      free = body `S.difference` vars
  in if mode == Contract then S.union free (S.fromList (concatMap names ps)) else free

freeExpr :: References -> Expr -> S.Set String
freeExpr mode e = case e of
  EVar _ x -> S.singleton x
  ENat _ -> S.empty
  EUnreachable -> S.empty
  EApp a b -> S.union (fvExpr a) (fvExpr b)
  ELam _ ps b -> under mode ps (fvExpr b)
  ELet _ ds b -> S.unions (fvExpr b : map (freeDef mode) ds) `S.difference` S.fromList (map defName ds)
  EIf _ a b c -> S.unions [fvExpr a, fvExpr b, fvExpr c]
  ECase _ s alts ->
    S.unions (fvExpr s : [ under mode [p] (fvExpr b) | (p, b) <- alts ])
  EPair a b -> S.union (fvExpr a) (fvExpr b)
  EAnn _ a b | mode == Linked -> S.union (fvExpr a) (fvExpr b)
             | otherwise -> fvExpr a
  where fvExpr = freeExpr mode

-- | Free names of a definition (its own name included if it recurses).
fvDef :: Def -> S.Set String
fvDef = freeDef Linked

-- A type variable sharing a term's spelling does not add a recursive
-- edge. In the linked language the same fields hold executable predicates.
fvTypedDef :: Def -> S.Set String
fvTypedDef = freeDef Source

freeDef :: References -> Def -> S.Set String
freeDef mode d = S.unions (map clause (defClauses d) ++ [hdr, sig])
  where
    fvExpr = freeExpr mode
    clause c = under mode (clPats c) (fvExpr (clBody c))
    hdr = case defHeader d of
      Nothing -> S.empty
      Just h -> under mode (hdParams h) $ S.unions
        [fvExpr x | Just x <- [hdRequires h, hdEnsures h, hdDecreasing h]]
    sig | mode == Linked = maybe S.empty (S.unions . map fvExpr) (defSig d)
        | otherwise = S.empty

-- | Transitive dependencies within one scope, including the roots.
reachableDefs :: M.Map String Def -> [String] -> S.Set String
reachableDefs defs = reach S.empty
  where
    reach seen [] = seen
    reach seen (n:ns)
      | S.notMember n seen, Just d <- M.lookup n defs =
          reach (S.insert n seen) (S.toList (fvDef d) ++ ns)
      | otherwise = reach seen ns

-- | The predicate a data declaration generates (9.3c).
dataDefs :: DataDecl -> Def
dataDefs (DataDecl p name cons) = Def name p (map clause cons ++ [Clause p [PWild] (ENat 0)]) Nothing Nothing
  where
    clause (c, fields) =
      let vars = [ "x" ++ show k | k <- [1 .. length fields] ]
          checks = [ EApp f (EVar p v) | (f, v) <- zip fields vars ]
          body = case checks of
            [] -> ENat 1
            _ -> foldr1 (\a b -> EIf p a b (ENat 0)) checks
      in Clause p [PCon p c [ PVar p v | v <- vars ]] body

data RS = RS
  { rsEdges :: M.Map Pos (S.Set Pos)
  , rsUsed :: S.Set Pos
  , rsErrs :: [String]
  , rsWarns :: [String]
  , rsDefs :: [(Pos, String, Bool)]       -- ^ position, name, report if unused
  }

type Scope = M.Map String (Maybe Pos)
type R = State RS

resolveProgram :: Module -> M.Map String Module -> String -> Resolved
resolveProgram prelude mods mainName =
  let st = execState run (RS M.empty S.empty [] [] [])
      nodes = [ (p, p, S.toList ts) | (p, ts) <- M.toList (rsEdges st) ]
      recs = S.fromList (concat
        [ case scc of
            CyclicSCC ps -> ps
            AcyclicSCC p | p `S.member` M.findWithDefault S.empty p (rsEdges st) -> [p]
                         | otherwise -> []
        | scc <- stronglyConnComp nodes ])
      used = rsUsed st
      unused = [ show p ++ ": warning: " ++ n ++ " is defined but never used"
               | (p, n, True) <- rsDefs st, not (p `S.member` used)
               , n `notElem` ["step", "Input", "Output"], take 1 n /= "@" ]
  in Resolved recs (reverse (rsWarns st) ++ unused) (reverse (rsErrs st))
  where
    base = M.fromList [ (n, Nothing) | n <- builtinNames ]
    run = do
      psc <- store False False base prelude
      let pre = M.union psc base
      forM_ (M.toList mods) $ \(name, m) -> do
        imported <- fmap M.unions $ mapM (\(p, i) -> case M.lookup i mods of
          Just im -> pure (M.fromList (exports im))
          Nothing -> do
            report p ("unknown module " ++ i)
            pure M.empty) (modImports m)
        store True (name == mainName) (M.union imported pre) m
    exports m = [ (defName d, Just (defPos d)) | d <- modDefs m ]
             ++ [ (ddName d, Just (ddPos d)) | d <- modData m ]
             ++ [ (c, Nothing) | d <- modData m, (c, _) <- ddCons d ]
    -- returns the store's own bindings
    store warn isMain outer m = do
      let own = M.fromList (exports m)
          defs = modDefs m ++ map dataDefs (modData m)
      when warn $ forM_ (modDefs m) $ \d ->
        when (defName d `M.member` outer) $
          warning (defPos d) (defName d ++ " shadows an existing definition")
      modify (\s -> s { rsDefs = [ (defPos d, defName d, isMain) | d <- modDefs m ] ++ rsDefs s })
      mapM_ (def (M.union own outer)) defs
      pure own

report, warning :: Pos -> String -> R ()
report p msg = modify (\s -> s { rsErrs = (show p ++ ": " ++ msg) : rsErrs s })
warning p msg = modify (\s -> s { rsWarns = (show p ++ ": warning: " ++ msg) : rsWarns s })

bindVars :: Scope -> [Pat] -> R Scope
bindVars sc ps = do
  let vs = concatMap patVars ps
  forM_ vs $ \(p, x) ->
    when (x `M.member` sc && take 1 x /= "_") $ warning p (x ++ " shadows an existing name")
  let dups = [ (p, x) | (k, (p, x)) <- zip [0 :: Int ..] vs, x `elem` map snd (take k vs) ]
  forM_ dups $ \(p, x) -> report p (x ++ " is bound twice in one pattern")
  pure (M.union (M.fromList [ (x, Nothing) | (_, x) <- vs ]) sc)

def :: Scope -> Def -> R ()
def sc d = do
  -- Form recursive groups at the scope where the names are bound.
  -- A local helper calling its enclosing function contributes a free
  -- reference to that function. It need not become a separate recursive
  -- instance with a measure of its own. Keep occurrence tracking for
  -- unused-name warnings independent of this graph.
  let deps = S.fromList [p | n <- S.toList (fvDef d), Just (Just p) <- [M.lookup n sc]]
  modify (\s -> s { rsEdges = M.insertWith S.union (defPos d) deps (rsEdges s) })
  forM_ (defClauses d) $ \c -> do
    sc' <- bindVars sc (clPats c)
    expr sc' (clBody c)
  forM_ (defHeader d) $ \h -> do
    sc' <- bindVars sc (hdParams h)
    mapM_ (expr sc') [ x | Just x <- [hdRequires h, hdEnsures h, hdDecreasing h] ]
  forM_ (defSig d) (mapM_ (expr sc))

expr :: Scope -> Expr -> R ()
expr sc e = case e of
  EVar p x -> case M.lookup x sc of
    Nothing -> report p ("unbound name " ++ x)
    Just (Just dp) -> modify (\s -> s {rsUsed = S.insert dp (rsUsed s)})
    Just Nothing -> pure ()
  ENat _ -> pure ()
  EUnreachable -> pure ()
  EApp a b -> expr sc a >> expr sc b
  ELam _ ps b -> do
    sc' <- bindVars sc ps
    expr sc' b
  ELet _ ds b -> do
    forM_ ds $ \d -> do
      when (defName d `M.member` sc) $ warning (defPos d) (defName d ++ " shadows an existing name")
      modify (\s -> s { rsDefs = (defPos d, defName d, True) : rsDefs s })
    let sc' = M.union (M.fromList [ (defName d, Just (defPos d)) | d <- ds ]) sc
    mapM_ (def sc') ds
    expr sc' b
  EIf _ a b c -> mapM_ (expr sc) [a, b, c]
  ECase _ s alts -> do
    expr sc s
    forM_ alts $ \(p, b) -> do
      sc' <- bindVars sc [p]
      expr sc' b
  EPair a b -> expr sc a >> expr sc b
  EAnn _ a b -> expr sc a >> expr sc b
