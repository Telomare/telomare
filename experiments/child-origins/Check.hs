-- Reuse the scoped traversal's wire adapter and the two Haskell oracles.
module Check (main, corpus, input) where

import Control.Monad (forM, forM_, unless, when)
import Control.Monad.State.Strict (runState)
import Data.Graph (SCC(..), stronglyConnComp)
import qualified Data.IntMap as IM
import qualified Data.IntSet as IS
import Data.List (isInfixOf)
import qualified Data.Map.Strict as M
import Data.Maybe (isJust)
import qualified Data.Set as S
import Numeric.Natural (Natural)
import System.Environment (getArgs)
import System.FilePath (takeBaseName, (</>))
import System.IO (BufferMode(LineBuffering), hSetBuffering, stdout)
import Core.Cost
import Core.Eval (evalWith)
import Core.Value
import qualified Main as Study
import Surface.Compile
import Surface.Elab (elaborate)
import Surface.IR
import Surface.Interp (interp)
import Surface.Parser (parseTyped, typedBody)
import Surface.Resolve (fvDef, fvTypedDef)
import Surface.Syntax

-- Count the recovered origins even when the group as a whole fails.
calls :: Block -> [(Int,[Maybe CallOrigin])]
calls (Block ss _) = concatMap one ss
  where
    one (SLet _ (RCall i _ os _)) = [(i,os)]
    one (SLet _ (RIf _ l r)) = calls l ++ calls r
    one _ = []

inspect :: FilePath -> Int -> IO ()
inspect file expected = do
  Study.declines file
  l <- loadProgram file >>= either fail pure
  (p,_) <- either fail pure (elaborate (ldPrelude l) (ldModules l) (ldMain l))
  [i] <- pure [f | f <- IM.elems (progInsts p), instName f == "@Fused.walkWith"]
  let groups = stronglyConnComp
        [(n,n,IS.toList (blockCalls (instBody f))) | (n,f) <- IM.toList (progInsts p)]
      members = [g | CyclicSCC ns <- groups, instId i `elem` ns, g <- ns]
      edges = [(g,os) | (g,os) <- calls (instBody i), g `elem` members]
      -- Parameter 2 is the wire input. collect recurses on its last argument.
      direct = [os !! 2 | (g,os) <- edges, g == instId i]
      lists = [last os | (g,os) <- edges, instName (progInsts p IM.! g) == "@Syntax.collect"]
      strict (Just (CallOrigin 2 _)) = True
      strict _ = False
      summary = (length direct, length (filter strict direct), length lists, length (filter isJust lists))
  print (file,summary)
  unless (summary == (13,expected,2,0)) (fail "unexpected Fused origins")

input :: Val -> Val
input i = pairV (pairV (N (nodeCount s)) (N (nodeCount i))) (pairV s i)
  where s = pairV (N 2) (N 1)

small :: FilePath -> Natural -> IO ()
small file answer = do
  c <- Study.build file
  let x = input (N 4)
      v = evalWith True (cStep c) x
      exponential = any ("exponential" `isInfixOf`) (cWarnings c)
  unless (sndV v == N answer && interp (cIR c) x == Right v &&
          exponential == (takeBaseName file == "Duplicate")) (fail file)

main :: IO ()
main = do
  hSetBuffering stdout LineBuffering
  (mode:work:files) <- getArgs
  let proto = mode /= "stock"
      file n = work </> n ++ ".surface"
  small (file "Known") 4
  forM_ ["Parent","Mixed","Unchecked","Ambiguous"] (Study.declines . file)
  forM_ [("Tagged",4),("Agree",4),("Duplicate",16)] $ \(n,k) ->
    if proto then small (file n) k else Study.declines (file n)
  inspect (file "Fused") (if mode == "capture" then 13 else 0)
  inspect (work </> "first/Fused.surface") (if proto then 13 else 0)
  unless proto (Study.declines (file "Delayed"))
  let visitor = if proto then "Delayed" else "Consumer"
      label = mode ++ "/" ++ visitor
  c <- Study.build (file visitor)
  corpus label c files

corpus :: String -> Compiled -> [FilePath] -> IO ()
corpus label c files = do
  let core = evalWith True (cStep c)
      check name d flag oracle = do
        let (wire,table) = runState (Study.def d) M.empty
            x = input (pairV (N flag) wire)
            expected = S.map (table M.!) (oracle d)
            out = core x
            ids = fromListV (sndV out)
        unless (fstV out == pairV (N 2) (N 1) && S.fromList ids == expected &&
                length ids == S.size expected && interp (cIR c) x == Right out)
          (fail (show (name,flag,expected,out)))
        when (flag == 0 && name `elem` ["Recursion.cata","Cases.group","Scope.visit"]) $ do
          let (v,Cost t peak) = measure Digits (cStep c) x
          unless (v == out) (fail name)
          print (label,name,t,peak)
  ns <- forM files $ \path -> do
    m <- readFile path >>= either fail pure . parseTyped path
    let ds = modDefs (typedBody m)
    forM_ ds $ \d -> do
      let test = check (takeBaseName path ++ "." ++ defName d) d
      test 0 fvTypedDef
      test 1 fvDef
    pure (length ds)
  l <- loadProgram "examples/surface/TreeFolds.surface" >>= either fail pure
  let linked = concatMap modDefs (ldPrelude l : M.elems (ldModules l))
  forM_ linked $ \d -> check (defName d) d 1 fvDef
  putStrLn (label ++ " matched " ++ show (sum ns) ++ " parsed and " ++ show (length linked) ++ " linked definitions")
