module Checks (checks) where

import Control.Monad (forM, unless)
import qualified Data.IntMap.Strict as IM
import qualified Data.IntSet as IS
import Data.Either (isRight)
import Text.Printf (printf)
import Core.Library (Prim(..),allPrims)
import Core.Value
import Surface.IR
import Surface.Interp (interp)
import Surface.Syntax (noPos)
import Certificate
import Extract
import Logic
import Search

ob :: Oblig
ob = Oblig noPos "test"

program :: [Stmt] -> Program
program ss = Program IM.empty (Block ss (ANat 0)) ("ns","ni","s","i") noPos

checks :: IO ()
checks = do
  let expect name b = unless b (fail name)
      split = [Any [Any [],Any []]]
      leaf = Cases 0 []
      yes = Block [] (ANat 1)
      no = Block [] (ANat 0)
      nested = program [SOblig ob (Block [SOblig ob yes] (ANat 1))]
      valid p = maybe False (check p) (propose p)
      cert qs = check nested (Certificate IM.empty IM.empty qs IM.empty)
  expect "valid case split" (replay split (Cases 0 [leaf,leaf]))
  expect "missing arm" (not (replay split (Cases 0 [leaf])))
  expect "invalid choice" (all (\i -> not (replay split (Cases i [leaf,leaf]))) [-1,1])
  expect "spurious contradiction" (not (replay [] Clash))
  expect "obligation coverage" (cert [leaf,leaf] && not (cert [leaf]) && not (cert [leaf,leaf,leaf]))
  expect "late assumption" (not (valid (program [SOblig ob no,SAssume no])))
  expect "fresh universal" (not (valid (program [SUniversal "u",SOblig ob (Block [] (AVar "u"))])))
  let branch = SLet "x" (RIf (AVar "s") (Block [SAssume no] (ANat 0)) yes)
  expect "guarded join" (valid (program [branch,SOblig ob (Block [] (AVar "x"))]))
  expect "assumption leaked" (not (valid (program [branch,SFail ob])))
  let f = Inst 0 "zero" noPos ["x"] no Nothing False False False
      p = (program []) {progInsts = IM.singleton 0 f}
      forgery i = Certificate (IM.singleton i (Affine 0 1,leaf)) IM.empty [] IM.empty
  expect "forged or absent lemma" (not (check p (forgery 0) || check p (forgery 1)))
  let pre = IM.singleton 0 0
      unused = SLet "u" (RCall 0 [ANat 1] [Nothing] Nothing)
      hidden = p {progMain = Block [SAssume (Block [unused] (ANat 1))] (ANat 0)}
      fakePre = Certificate IM.empty pre [] IM.empty
      contract = p {progInsts = IM.singleton 0 f {instContract = True}}
  expect "unchecked precondition inside assumption" (not (check hidden fakePre))
  expect "restricted public contract" (not (check contract fakePre))
  -- At rank 3 the two children of rank 2 decrease but their sum is 4.
  let x = AVar "x"
      t = AVar "tail"
      recurse name = [SDecr noPos 0 0 t x,SLet name (RCall 0 [t] [Nothing] Nothing)]
      calls = Block (SLet "tail" (RSnd x) : recurse "a" ++ recurse "b") (ANat 0)
      binary = f {instMeasure = Just (Block [] x),
                  instBody = Block [SLet "r" (RIf x calls no)] (AVar "r")}
      branching = p {progInsts = IM.singleton 0 binary}
  case propose branching of
    Nothing -> fail "individual decreases"
    Just q@(Certificate ls ps qs _) -> do
      expect "exponential fuel" (verify branching q == Just IS.empty)
      expect "forged linear bound" (not (check branching (Certificate ls ps qs (IM.singleton 0 leaf))))
  -- Samples 0 and 1 agree with the identity. A nonzero head breaks it.
  let biased = f {instBody = Block [SLet "h" (RFst x),
                       SLet "r" (RIf (AVar "h") no (Block [] x))] (AVar "r")}
  expect "misleading samples" (sample biased 0 == Just 0 && sample biased 1 == Just 1 &&
       search 128 (induction p biased (Affine 0 1)) == Nothing)
  let arbitrary = f {instBody = Block [SUniversal "r"] (AVar "r")}
      twoCalls = (program
        [ SLet name (RCall 0 [ANat 1] [Nothing] Nothing) | name <- ["a","b"] ])
        {progInsts = IM.singleton 0 arbitrary}
      appendTest (Block ss out) = Block (ss ++
        [SOblig ob (Block [SLet "eq" (RPrim PEq (AVar "a") (AVar "b"))] (AVar "eq"))]) out
  expect "shared independent universal results"
    (not (valid twoCalls {progMain=appendTest (progMain twoCalls)}))
  -- A tree and a numeral with identical spine lengths may have different heads.
  let headFn = f {instBody = Block [SLet "y" (RFst (AVar "x"))] (AVar "y")}
      unequal = (program
        [ SLet "t" (RPair (ANat 1) (ANat 0))
        , SLet "a" (RCall 0 [AVar "t"] [Nothing] Nothing)
        , SLet "b" (RCall 0 [ANat 1] [Nothing] Nothing)
        , SOblig ob (Block [SLet "eq" (RPrim PEq (AVar "a") (AVar "b"))] (AVar "eq")) ])
        {progInsts = IM.singleton 0 headFn}
  expect "tree identity" (not (valid unequal))
  results <- forM generated $ \g -> do
    let safe = all (isRight . interp g) inputs
    case propose g of
      Just proof -> do
        expect "generated replay failed" (check g proof)
        expect ("counterexample to " ++ ppProgram g) safe
        pure (True,safe)
      Nothing -> pure (False,safe)
  let count pair = length (filter (==pair) results)
  expect "empty control set" (count (True,True) > 0 && count (False,False) > 0)
  printf "generated=%d inputsEach=%d proved=%d counterexamples=%d inconclusive=%d\n"
    (length results) (length inputs) (count (True,True)) (count (False,False)) (count (False,True))

-- All ordered pairs of trees with at most three nodes each.
inputs :: [Val]
inputs = [pairV (pairV (N (nodeCount s)) (N (nodeCount i))) (pairV s i)
         | s <- trees, i <- trees]
  where
    trees = concatMap exact [0..3]
    exact :: Int -> [Val]
    exact 0 = [N 0]
    exact n = [pairV a b | k <- [0..n-1], a <- exact k, b <- exact (n-1-k)]

-- For every guard and predicate, check the implication in both arms.
generated :: [Program]
generated =
  [program (bindings ++ [SLet "check" (RIf guard y n)])
  | guard <- atoms, predicate <- atoms
  , let skip = Block [] (ANat 0)
        test = Block [SOblig ob (Block [] predicate)] (ANat 0)
  , (y,n) <- [(test,skip),(skip,test)]]
  where
    s = AVar "s"
    i = AVar "i"
    rhs = [RFst s,RSnd s,RFst i,RSnd i,RPair i s] ++
          [RPrim prim i b | prim <- allPrims, b <- [s,ANat 0,ANat 2]]
    names = map (("v" ++) . show) [0 :: Int ..]
    base = zip names rhs
    parts = [proj (AVar x) | (x,RPrim PDivmod _ _) <- base, proj <- [RFst,RSnd]]
    bindings = zipWith SLet names (rhs ++ parts)
    atoms = [s,i,ANat 0,ANat 1] ++ [AVar x | SLet x _ <- bindings]
