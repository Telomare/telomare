-- | Verify public promises independently of the actual client. The
-- synthetic step is never passed to code generation or cost analysis.
module Surface.Typed.Verify (Candidate, verifyInterfaces) where

import Control.Monad (foldM, unless)
import Data.Bifunctor (first)
import Data.List (isInfixOf, stripPrefix)
import qualified Data.Map.Strict as M
import qualified Data.Set as S
import Surface.Elab (elaborateProof)
import Surface.Lower (checkMeasureDependencies, checkTermination)
import Surface.Prove (prove)
import Surface.Resolve (fvExpr, patVars, resolveProgram, resRecursive)
import Surface.Syntax
import Surface.Typed.Conditions (suggest)
import Surface.Typed.Types

type Candidate = (String,Def,Type,Bool)

-- A fresh tree covers even representations the client cannot construct.
-- Numerals, booleans, products and positive inputs can be represented more
-- precisely. Callback results are independently arbitrary at each invocation.
arbitrary :: Pos -> Type -> Expr
arbitrary p ty = case ty of
  T "->" [_,b] -> ELam p [PWild] (arbitrary p b)
  T "," [a,b] -> EPair (arbitrary p a) (arbitrary p b)
  T "NonEmpty" [a] -> EPair (arbitrary p a) anyTree
  _ | ty == nat -> numeral 0
    | ty == positive -> numeral 1
    | ty == unit -> ENat 0
    | ty == bool -> EIf p anyTree (ENat 1) (ENat 0)
    | otherwise -> anyTree
  where
    anyTree = EVar p "@universal"
    numeral n = EApp (EApp (EVar p "+") (ENat n)) anyTree

inputs :: Type -> [Type]
inputs (T "->" [a,b]) = a:inputs b
inputs _ = []

host :: Def -> Type -> Def
host d ty = Def "step" site [Clause site [PWild] (ELet site vars body)] Nothing Nothing
  where
    site = Pos ("<signature of " ++ defName d ++ ">") 1 1
    actuals = zip [1..] (inputs ty)
    var i = "@arg" ++ show i
    vars = [let p = site {posLine = i+1}
            in Def (var i) p [Clause p [] (arbitrary p t)] Nothing Nothing | (i,t) <- actuals]
    args = [EVar site (var i) | (i,_) <- actuals]
    call = foldl EApp (EVar (defPos d) (defName d)) args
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

verifyInterfaces :: Module -> [Candidate] -> M.Map String Module -> Either String (M.Map String Module)
verifyInterfaces prelude candidates modules = foldM verify modules candidates
  where
    recursive = resRecursive (resolveProgram prelude modules "")
    -- @universal is a special proof binder in the elaborator. Its name
    -- is impossible to spell as a source identifier.
    marker = Def "@universal" noPos [Clause noPos [] (ENat 0)] Nothing Nothing
    proofPrelude = prelude {modDefs = marker:modDefs prelude}
    verify mods (owner,d,t,promised)
      | defName d == "step" || null (inputs t) = Right mods
      | not promised && not rec, Nothing <- inferred = Right mods
      | otherwise = first ((show (defPos d) ++ ": checking " ++ label ++ "\n") ++) $
          case attempt d of
            Right () -> Right mods
            Left msg
              | rec && "no argument gets structurally smaller" `isInfixOf` msg ->
                  case [candidate | candidate <- ranked d t, Right () <- [attempt candidate]] of
                    chosen:_ -> Right (install chosen)
                    [] -> Left msg
              | not promised, Just h <- inferred, Just req <- hdRequires h
              , let params = S.fromList (map snd (concatMap patVars (hdParams h)))
              , not (S.disjoint params (fvExpr req)) -> do
                  let guarded = d {defHeader = Just h}
                  attempt guarded
                  Right (install guarded)
              | otherwise -> Left msg
      where
        label = case stripPrefix ("@" ++ owner ++ ".@law.") (defName d) of
          Just name -> "law " ++ name
          Nothing -> defName d
        inferred = suggest (M.fromList [(defName x,x) | m <- M.elems mods,x <- modDefs m]) d
        rec = defPos d `S.member` recursive
        install candidate = M.adjust (\m -> m {modDefs = map replace (modDefs m)}) owner mods
          where replace old | defName old == defName d = candidate
                            | otherwise = old
        attempt candidate = do
          let substitute m = m {modDefs = host candidate t : filter ((/= "step") . defName) (modDefs m)}
          ir <- elaborateProof proofPrelude (M.adjust substitute owner (install candidate)) owner
          checkMeasureDependencies ir
          let (failures,linear) = prove ir
          unless (null failures) (Left (unlines (map show failures)))
          checkTermination linear ir
