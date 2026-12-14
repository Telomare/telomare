-- Compare literal evaluation with the compiler and emit closed Bend equalities.
module Main where

import qualified Backend.Arena.Graph as G
import qualified Backend.Arena.Machine as M
import Control.Monad (forM_, unless)
import Core.Cost (Model(Reference), Cost(..), measure, measureAllocation)
import qualified Core.Report as R
import Numeric.Natural (Natural)
import Core.Eval (eval, evalWith, preparePredictor)
import Core.Library (Code(..), compile)
import Core.Opt (simplify)
import Core.Term
import Core.Text (parseTerm, printTerm)
import Core.Value
import Literal (plain)

-- Translate raw constructors without recognizing any control patterns.
term :: Term -> String
term Id = "S.Id{}"
term Fst = "S.Fst{}"
term Snd = "S.Snd{}"
term Zero = "S.Drop{}"
term (Comp f g) = "S.Then{" ++ term f ++ "," ++ term g ++ "}"
term (Pair f g) = "S.Both{" ++ term f ++ "," ++ term g ++ "}"
term (Iter f) = "S.Iter{" ++ term f ++ "}"

-- Serialize the actual selected reference instructions independently.
code :: Code -> String
code KZero = "M.Clear{}"
code KFst = "M.First{}"
code KSnd = "M.Second{}"
code (KPair a b) = "M.Fork{" ++ code a ++ "," ++ code b ++ "}"
code (KRepeat h) = "M.Loop{" ++ code h ++ "}"
code (KSeq []) = "M.Pass{}"
code (KSeq [c]) = code c
code (KSeq (c:cs)) = "M.Seq{" ++ code c ++ "," ++ code (KSeq cs) ++ "}"
code (KPrim p) = error ("unexpected reference intrinsic " ++ show p)

tree :: Val -> String
tree x | isZero x = "S.Zero{}"
       | otherwise = "S.Pair{" ++ tree (fstV x) ++ "," ++ tree (sndV x) ++ "}"

count :: Natural -> String
count 0 = "B.None{}"
count n = "B.Next{" ++ count (n-1) ++ "}"

terms :: [Term]
terms = [Id, Fst, Snd, Zero, swap, Iter Id, Iter Zero, Iter suc,
         cond Fst Snd Id, Iter (cond Fst Id (Pair Zero Snd)),
         Iter (cond Snd Id (Pair Zero Snd)), -- near miss for Fst guard
         Comp (Comp Snd (Repeat (stop suc))) Fst,
         Pair Id Id >>> Repeat (Pair Snd Snd) >>> suc]
     ++ map Repeat [Zero, Id, stop suc, go suc, Pair Snd Snd, cond Id (stop one) (go Snd)]

inputs :: [Val]
inputs = [zeroV,N 3,N 8,N 16,listV [zeroV,zeroV,N 1]] ++ [pairV n s | n <- [zeroV,N 1,N 3,listV [N 2,N 1]],
                         s <- [zeroV,N 3,pairV (N 1) (N 2)]]

main :: IO ()
main = do
  let h = Pair Snd Snd
  unless (compile False (Repeat h) == KRepeat (compile False h)) (fail "fusion missing")
  putStrLn "import ./Spec.bend as S\nimport ./Machine.bend as M"
  putStrLn "import ./Budget.bend as B\nimport ./Charges.bend as C"
  forM_ (zip [0::Int ..] terms) $ \(i,t) -> do
    t' <- either fail pure (parseTerm (printTerm "t" t))
    let flat = M.flatten (either (error . show) id (M.prepare (G.lower (compile True t'))))
        arena x = fst (fst (M.executeFlat M.OnFull 1024 (M.defaultWords 1024) (M.fuelSlots flat) flat x))
        -- Supply the step boundary required by the actual cost program.
        step = Snd >>> Snd >>> t'
        predict = preparePredictor (R.predictor Reference R.WithAllocation step)
    forM_ (zip [0::Int ..] inputs) $ \(j,x) -> do
      let y = plain t x
      unless (all (== y) [eval t x,evalWith True t' x,eval (simplify t') x]
              && arena x == Right y) (fail (show (t,x,y)))
      let boundary = pairV (pairV zeroV (N (nodeCount x))) (pairV zeroV x)
          (_,Cost time space) = measure Reference step boundary
      report <- either fail pure (R.decodeReport R.WithAllocation (predict boundary))
      forM_ [("time",time),("space",space),("allocation",measureAllocation Reference step boundary)] $
        \(field,actual) -> unless (maybe False (>= actual) (R.lookupBound field report))
          (fail (show (field,actual,report,t,x)))
      let emit label expr = putStrLn ("def " ++ label ++ "_" ++ show i ++ "_" ++ show j
            ++ "() -> {" ++ expr ++ "," ++ tree x ++ ") == " ++ tree y ++ " : S.Tree}:\n  {==}")
      emit "source" ("S.eval(" ++ term t')
      emit "selected" ("M.run(" ++ code (compile False t'))
      let selected = code (compile False t')
          charge label metric n = putStrLn ("def " ++ label ++ "_" ++ show i ++ "_" ++ show j
            ++ "() -> {C.charge(" ++ selected ++ "," ++ tree x ++ ",C." ++ metric
            ++ "{},C.Measure{},S.Zero{}) == " ++ count n ++ " : B.Count}:\n  {==}")
      charge "work" "Time" (costTime (snd (measure Reference t' x)))
      charge "allocated" "Allocation" (measureAllocation Reference t' x)
