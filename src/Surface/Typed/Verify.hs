-- | Verify public promises independently of the actual client. The
-- synthetic step is never passed to code generation or cost analysis.
module Surface.Typed.Verify (Candidate, verifyInterfaces) where

import Control.Monad (foldM)
import Control.Monad.Except (MonadError, catchError, throwError)
import Data.Graph (flattenSCCs, stronglyConnComp)
import Data.List (isInfixOf, isPrefixOf, stripPrefix)
import qualified Data.Map.Strict as M
import Data.Maybe (catMaybes)
import qualified Data.Set as S
import Surface.Elab (specialize)
import Surface.ProofCache (Checker, Goal(Promise), checkProgram)
import Surface.Resolve (fvDef, fvExpr, patVars, reachableDefs, resolveProgram, resRecursive)
import Surface.Syntax
import Surface.Typed.Conditions (suggest)
import Surface.Typed.Equation (Algebra, methods, methodType)
import Surface.Typed.Types

type Candidate = (String,Def,Type,Bool,M.Map String Algebra)

-- A fresh tree covers even representations the client cannot construct.
-- Numerals, booleans, products and positive inputs can be represented more
-- precisely. Callback results are independently arbitrary at each invocation.
arbitrary :: M.Map String Algebra -> Pos -> Type -> Expr
arbitrary algebras p ty = case ty of
  T "->" [_,b] -> ELam p [PWild] (anyOf b)
  T "," [a,b] -> EPair (anyOf a) (anyOf b)
  T "NonEmpty" [a] -> EPair (anyOf a) anyTree
  T k [a] | Just alg <- M.lookup k algebras ->
    ELam p [PVar p "@select"] (foldl EApp (EVar p "@select")
       [anyOf (methodType a template) | (_,_,template) <- methods alg])
  _ | ty == nat -> numeral 0
    | ty == positive -> numeral 1
    | ty == unit -> ENat 0
    | ty == bool -> EIf p anyTree (ENat 1) (ENat 0)
    | otherwise -> anyTree
  where
    anyOf = arbitrary algebras p
    anyTree = EVar p "@universal"
    numeral n = EApp (EApp (EVar p "+") (ENat n)) anyTree

inputs :: Type -> [Type]
inputs (T "->" [a,b]) = a:inputs b
inputs _ = []

host :: M.Map String Algebra -> Def -> Type -> Def
host algebras d ty = Def "step" site [Clause site [PWild] (ELet site vars body)] Nothing Nothing
  where
    site = Pos ("<signature of " ++ defName d ++ ">") 1 1
    actuals = zip [1..] (inputs ty)
    var i = "@arg" ++ show i
    vars = [let p = site {posLine = i+1}
            in Def (var i) p [Clause p [] (arbitrary algebras p t)] Nothing Nothing | (i,t) <- actuals]
    args = [EVar site (var i) | (i,_) <- actuals]
    applied = foldl EApp (EVar (defPos d) (defName d)) args
    -- A proof host needs a data result. Force a returned static bundle
    -- with a selector that discards its fields after checking the call.
    consume (T "->" [_,b]) = consume b
    consume (T k [_]) | Just a <- M.lookup k algebras =
      EApp applied (ELam site (map (const PWild) (methods a)) (ENat 0))
    consume _ = applied
    call = consume ty
    body = case defHeader d of
      Just h | Just req <- hdRequires h ->
        let pre = foldl EApp (ELam (hdPos h) (hdParams h) req) (take (defArity d) args)
        in EIf site pre call (ENat 0)
      _ -> call

-- Try the unmodified program first, including the ordinary structural
-- origin check. If it has no structural bound, try a finite set of natural
-- projections. Every candidate goes through the same decrease prover.
ranked :: Def -> Type -> [Def]
ranked d ty = case hdDecreasing hdr of
  Just _ -> []
  Nothing -> [d {defHeader = Just hdr {hdDecreasing = Just (EVar p x)}} |
                (PVar _ x,t) <- zip (hdParams hdr) (inputs ty), t == nat || t == positive]
  where
    p = defPos d
    params = [PVar p ("@rank" ++ show i) | i <- [1..defArity d]]
    hdr = maybe (Header p params Nothing Nothing Nothing) id (defHeader d)

verifyInterfaces :: MonadError String m => Checker m -> Module -> [Candidate]
                 -> M.Map String Module -> m (M.Map String Module)
verifyInterfaces check prelude candidates modules = do
  verified <- foldM verify modules ordered
  -- A store evaluates all its nullary bindings on entry. Check those
  -- together once, including ones unused by any individual proof.
  mapM_ (checkStore verified) (M.toList verified)
  pure verified
  where
    -- A caller's proof specializes its dependencies, so install their
    -- inferred measures and preconditions first. Follow the same linked
    -- references as checkProof, including contracts and generated helpers
    -- that have no proof candidate of their own.
    byName = M.fromList [(defName d,c) | c@(_,d,_,_,_) <- candidates]
    ordered = catMaybes $ flattenSCCs $ stronglyConnComp
      [(M.lookup (defName d) byName,defName d,S.toList (fvDef d))
      | m <- M.elems modules, d <- modDefs m]
    recursive = resRecursive (resolveProgram prelude modules "")
    -- @universal is a special proof binder in the elaborator. Its name
    -- is impossible to spell as a source identifier.
    marker = Def "@universal" noPos [Clause noPos [] (ENat 0)] Nothing Nothing
    proofPrelude = prelude {modDefs = marker:modDefs prelude}
    checkStore mods (owner,m) = case [defName d | d <- modDefs m, defArity d == 0, defName d /= "step"] of
      [] -> pure ()
      roots -> checkProof (owner ++ " constants") mods owner
                 (Def "step" noPos [Clause noPos [PWild] (ENat 0)] Nothing Nothing) roots
    -- Typed definitions have unique resolved names. Follow their free
    -- references (including contracts) without rebuilding the entire
    -- prelude's store for each synthetic host. Retain declaration order.
    checkProof label mods owner entry roots = do
      -- The program's step is the sole unqualified client definition.
      -- Replace it even when proving a different module.
      let withoutStep m = m {modDefs = filter ((/= "step") . defName) (modDefs m)}
          linked = M.adjust (\m -> m {modDefs = entry : modDefs m}) owner (M.map withoutStep mods)
          index = M.fromList [(defName d,d) | m <- proofPrelude : M.elems linked, d <- modDefs m]
          used = reachableDefs index ("step":roots)
          keep m = m {modDefs = filter ((`S.member` used) . defName) (modDefs m)}
      (ir,_) <- specialize check (Promise label) Nothing (keep proofPrelude) (M.map keep linked) owner
      _ <- checkProgram check (Promise label) ir
      pure ()
    verify mods (owner,d,t,promised,algebras)
      | defName d == "step" = pure mods
      | null (inputs t), not (("@" ++ owner ++ ".@impl.") `isPrefixOf` defName d) = pure mods
      | not promised && not rec, Nothing <- inferred = pure mods
      | otherwise = ((attempt d >> pure mods) `catchError` retry) `catchError` \msg ->
          throwError (show (defPos d) ++ ": checking " ++ label ++ "\n" ++ msg)
      where
        retry msg
          | rec && "no argument gets structurally smaller" `isInfixOf` msg =
              tryRanks msg (ranked d t)
          | not promised, Just h <- inferred, Just req <- hdRequires h
          , let params = S.fromList (map snd (concatMap patVars (hdParams h)))
          , not (S.disjoint params (fvExpr req)) = do
              let guarded = d {defHeader = Just h}
              attempt guarded
              pure (install guarded)
          | otherwise = throwError msg
        tryRanks msg [] = throwError msg
        tryRanks msg (candidate:rest) =
          (attempt candidate >> pure (install candidate)) `catchError` const (tryRanks msg rest)
        label = case stripPrefix ("@" ++ owner ++ ".@law.") (defName d) of
          Just name -> "law " ++ name
          Nothing -> defName d
        inferred = suggest (M.fromList [(defName x,x) | m <- M.elems mods,x <- modDefs m]) d
        rec = defPos d `S.member` recursive
        install candidate = M.adjust (\m -> m {modDefs = map replace (modDefs m)}) owner mods
          where replace old | defName old == defName d = candidate
                            | otherwise = old
        attempt candidate = checkProof label (install candidate) owner (host algebras candidate t) []
