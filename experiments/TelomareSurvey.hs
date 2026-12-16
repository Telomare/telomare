-- runghc -XGHC2021 -Wno-x-partial -isrc -iarena experiments/TelomareSurvey.hs
module Main where

import qualified Backend.Arena.Graph as G
import Core.Library (compile)
import Core.Term (Term, termSize)
import Core.Text (dagSize)
import Data.List (intercalate, isSuffixOf, sort)
import qualified Data.IntSet as S
import System.Directory (listDirectory)
import Surface.Compile (cCost, cStep, compileFile)

-- Before slot assignment every SSA identifier is unique. Record all
-- ordinary uses (including captures), RightOf definitions and tag tests.
data Uses = Uses [Int] [Int] [Int]

collect :: (a -> Uses) -> G.Block a -> Uses
collect outputs (G.Block instrs result) = foldr visit (outputs result) instrs
  where
    merge (Uses a b c) (Uses x y z) = Uses (a++x) (b++y) (c++z)
    returned r = Uses [r] [] []
    visit (dst,G.Simple op) (Uses u rs cs) =
      Uses (G.uses op ++ u) (case op of G.RightOf _ -> dst:rs; _ -> rs) cs
    visit (_,G.Choose c l h) rest = merge (Uses [] [] [c])
      (merge (collect returned l) (merge (collect returned h) rest))
    visit (_,G.Loop n s _ body) rest =
      merge (collect (\(flag,y) -> Uses [n,s,y] [] [flag]) body) rest

row :: String -> String -> Term -> IO ()
row name kind t = do
  let graph = G.lower G.Branch (compile True t)
      Uses vals rights guards = collect (\r -> Uses [r] [] []) graph
      onlyTests = S.difference (S.fromList guards) (S.fromList vals)
      eligible = filter (`S.member` onlyTests) rights
  putStrLn (intercalate "," ([name,kind,show (termSize t)] ++ map show
    [dagSize t,length guards,length rights,length eligible]))

main :: IO ()
main = do
  files <- sort . filter (".surface" `isSuffixOf`) <$> listDirectory "examples"
  putStrLn "file,kind,termNodes,distinctTerms,tagUses,rightProjections,testOnlyRights"
  mapM_ (\name -> do
    c <- compileFile ("examples/" ++ name) >>= either fail pure
    row name "step" (cStep c)
    row name "reference-predictor" (cCost c)) files
