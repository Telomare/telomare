module ShapeChecks (shapeChecks) where

import Control.Monad (forM_)
import qualified Data.IntMap.Strict as IM
import qualified Data.IntSet as IS

import Core.Selection (boundary)
import Core.Value
import Surface.Interp (interp)
import Surface.IR
import qualified Surface.Shape as Shape
import Surface.Syntax (noPos)
import Surface.Termination (dependencyGroups)

shapeChecks :: (String -> Bool -> String -> IO ()) -> IO ()
shapeChecks check = do
  -- Each link swaps the arguments. The base returns its second parameter.
  let link i =
        let body | i == 0 = Block [] (AVar "y")
                 | otherwise = result (call (i-1) (AVar "y") (AVar "x"))
        in Inst i "link" noPos ["x","y"] body Nothing False False False
      chain = IM.fromList [(i,link i) | i <- [0..1024]]
      facts = Shape.summaries (dependencyGroups chain) chain
  check "shape summaries follow argument positions through shared dependencies"
    (all (\(i,ps) -> ps == IS.singleton (if even i then 1 else 0)) (IM.toList facts)
      && IM.size facts == IM.size chain) ""
  let rules = Shape.lower (IM.singleton 0 (link 0))
      replay claim = Shape.check IM.empty rules (IM.singleton 0 claim)
  check "replay rejects unsupported zero implications"
    (replay (Shape.From (IS.singleton 1)) && not (replay (Shape.From (IS.singleton 0)))
      && not (replay Shape.Always) && not (replay (Shape.From (IS.singleton 2)))) ""

  -- Either argument suffices, but the all-zero call can still return zero.
  let choice = RIf (AVar "x") (Block [] (ANat 1)) (Block [] (AVar "y"))
      choose = (link 0) { instBody = result choice }
      caller = (link 1) { instBody = result (call 0 (ANat 0) (ANat 0)) }
      insts = IM.fromList [(0,choose),(1,caller)]
  check "all positions together do not imply unconditional evidence"
    (Shape.summaries (dependencyGroups insts) insts ==
      IM.fromList [(0,IS.fromList [0,1]),(1,IS.empty)]) ""

  -- Search and replay share the translation. Check the implications
  -- independently by running the original recursive programs.
  let trees 0 = [zeroV]
      trees n = [pairV x y | k <- [0..n-1], x <- trees k, y <- trees (n-1-k)]
      values = concatMap trees [0..3 :: Int] ++ map natV [4,7,8]
  forM_ loops $ \p -> do
    let insts = progInsts p
        rules = Shape.lower insts
        claims = Shape.infer IM.empty rules
        summary = Shape.summaries (dependencyGroups insts) insts
    check "recursive shape claims replay"
      (Shape.check IM.empty rules claims && Shape.conditional rules claims == summary) (ppProgram p)
    forM_ values $ \a -> forM_ values $ \xs -> do
      v <- either fail pure (interp p (boundary a xs))
      let zeros = IS.fromList [i | (i,x) <- zip [0..] [a,xs], isZero x]
      check "a zero result forces each claimed argument to zero"
        (not (isZero v) || (claims IM.! 0 /= Shape.Always && (summary IM.! 0) `IS.isSubsetOf` zeros))
        (ppProgram p ++ show (a,xs))

result :: Rhs -> Block
result rhs = Block [SLet "r" rhs] (AVar "r")

call :: Int -> Atom -> Atom -> Rhs
call i a xs = RCall i [a,xs] [Nothing,Nothing] Nothing

-- Vary the base case and both updates independently. Every recursive
-- call consumes a tail, even when the update discards the accumulator.
loops :: [Program]
loops = [program base yes no | base <- [a,ANat 0,ANat 1,xs], yes <- updates, no <- updates]
  where
    a = AVar "a"
    xs = AVar "xs"
    updates = [RAtom a,RAtom xs,RAtom (ANat 0),RAtom (ANat 1),RPair a xs,RFst xs,RSnd xs,RSnd a]
    program base yes no =
      let step = Block [ SLet "h" (RFst xs), SLet "t" (RSnd xs)
                       , SLet "u" (RIf (AVar "h") (result yes) (result no))
                       , SLet "v" (call 0 (AVar "u") (AVar "t")) ] (AVar "v")
          body = result (RIf xs step (Block [] base))
          inst = Inst 0 "go" noPos ["a","xs"] body Nothing False False False
      in Program (IM.singleton 0 inst) (result (call 0 a xs)) ("sa","sx","a","xs") noPos
