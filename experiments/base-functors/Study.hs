module Main where

import Control.Monad (forM, forM_, unless)
import Data.List (isInfixOf)
import Data.Maybe (fromMaybe)
import Numeric.Natural (Natural)
import System.Environment (getArgs)
import System.IO (BufferMode(LineBuffering), hSetBuffering, stdout)

import Core.Content (termId)
import Core.Cost
import Core.Eval (evalWith, preparePredictor)
import Core.Report
import Core.Term (termSize)
import Core.Value
import Generate (generate)
import Surface.Compile
import Surface.Interp (interp)

emit :: String -> FilePath -> IO String
emit ty file = readFile file >>= either fail pure . generate ty file

expectError :: String -> String -> Either String a -> IO ()
expectError name reason result = case result of
  Left msg | reason `isInfixOf` msg -> putStrLn (name ++ " rejected as expected")
  Left msg -> fail (name ++ ": " ++ msg)
  Right _ -> fail (name ++ " unexpectedly accepted")

-- Only called in the runner's scratch directory.
prepare :: IO ()
prepare = do
  emit "Tree" "Tree.surface" >>= writeFile "Augmented.surface"
  forM_ [("Tree","Trees"),("Tree","ReadOnly"),("Tree","Opaque"),("Chain","Chains")] $
    \(ty,name) -> do
      generated <- emit ty (name ++ ".input")
      let file = name ++ ".surface"
      if name == "Trees" then do
        example <- readFile file
        unless (example == generated) (fail "stale generated Trees.surface")
      else writeFile file generated
  forM_ [("collision","generated layer name collision",
           "data T = A | B T\ndata TF r = C r"),
         ("mutual","mutual recursion","data T = A U | B T\ndata U = C T"),
         ("nested","recursive fields must refer directly","data T = A | B (List T)")] $
    \(name,reason,source) -> expectError name reason (generate "T" name source)

boundary :: Val -> Val -> Val
boundary s i = pairV (pairV (N (nodeCount s)) (N (nodeCount i))) (pairV s i)

number :: Val -> Natural
number = fromMaybe 0 . asNat

sample :: Int -> Val
sample n = listV (take n (cycle [N 2,N 1,N 3,N 0]))

examples :: [(String,Val -> Val)]
examples = [(name,N . sum . map number . fromListV)
           | name <- ["Named","Explicit","Convert","Bounded"]] ++
           [(name,\i -> pairV (N 2) (if number i == 3 then N 1 else zeroV))
           | name <- ["Tree","Augmented"]] ++
           [(name,N . (+1) . number) | name <- ["ReadClient","ClosedClient"]] ++
           [("TwoMaps",N . (+3) . number),("Original",\i -> N (2 * number i + 2)),
            ("RoundTrip",\i -> let x = listV (map (N . number) (fromListV i))
                               in pairV x (pairV (N 5) x))]

exercise :: (String,Val -> Val) -> IO (String,String)
exercise (name,answer) = do
  c <- compileFile (name ++ ".surface") >>= either fail pure
  let term = cStep c
      inputs = [sample n | n <- [0,1,4,16]] ++ [N 3,N 7,pairV (N 1) (N 2),listV [pairV (N 2) zeroV,N 3]]
  forM_ inputs $ \i -> forM_ [zeroV,pairV (N 1) (N 2)] $ \s -> do
    let x = boundary s i
        expected = pairV s (answer i)
    unless (interp (cIR c) x == Right expected && evalWith True term x == expected)
      (fail (name ++ " wrong answer on " ++ showVal i))
  forM_ [Reference,Digits] $ \model -> do
    let predict = preparePredictor (predictor model Standard term)
    forM_ (take 2 inputs) $ \i -> do
      let x = boundary zeroV i
          (v,Cost t s) = measure model term x
          p = predict x
          bound n z = maybe False (>= n) (asNat z)
      unless (v == pairV zeroV (answer i) && bound t (fstV p) && bound s (sndV p))
        (fail (name ++ " predictor failed for " ++ show model))
  let (_,Cost t s) = measure Digits term (boundary zeroV (sample 16))
  putStrLn (unwords [name,show (termSize term),show t,show s])
  pure (name,show (termId term))

negatives :: [(String,String,[String])]
negatives =
  [ ("opaque","private name projectTree",["import Opaque","leak = projectTree"])
  , ("embed","private name embedTree",["import ReadOnly","build = embedTree"])
  , ("structure","no visible structure for Tree",["import ReadOnly","build = roll (structure Tree)"])
  , ("constructor","private name Leaf",["import ReadOnly","leak (Leaf n) = n"])
  , ("cast","cannot unify Tree a with Fix",["import Trees","import Fixed",
       "cast :: Tree a -> Fix (TreeF a)","cast t = t"])
  , ("inverse","an equation needs one abstract interface parameter",["import Trees",
       "law inverse t = embedTree (projectTree t) === t"])
  , ("wrongMap","cannot prove law wrong.identity",["import Trees",
       "swapMap h (LeafF n) = LeafF n","swapMap h (NodeF l r) = NodeF (h r) (h l)",
       "implementation wrong :: Functor (TreeF a) where","  fmap = swapMap"])
  , ("unchanged",termination,["import Schemes","import Trees",
       "again x = NodeF x x","add (LeafF n) = n","add (NodeF l r) = l + r",
       "test :: Tree Nat -> Nat","test = cataWith treeFOps again add"])
  , ("unfold",termination,["import Schemes","import Chains",
       "split [] = EndF","split (x:xs) = LinkF (readNat 0 x) xs",
       "build :: List Raw -> Chain","build = anaWith chainFOps embedChain split"])
  ]
  where termination = "cannot bound the recursion of @Schemes.hylo"

study :: IO ()
study = do
  prepare
  forM_ negatives $ \(name,reason,src) -> do
    let file = "Reject.surface"
    writeFile file (unlines (src ++ ["step (_, (s,i)) = (s,i)"]))
    compileFile file >>= expectError name reason
  putStrLn "Program Core-nodes digits-time peak-space at length 16"
  ids <- forM examples exercise
  writeFile "steps.txt" (unlines [name ++ " " ++ key | (name,key) <- ids])
  forM_ [("Named","Explicit"),("ReadClient","ClosedClient"),("Tree","Augmented")] $ \(a,b) ->
    case (lookup a ids,lookup b ids) of
      (Just x,Just y) | x == y -> putStrLn (a ++ " and " ++ b ++ " have identical Core")
      _ -> fail (a ++ " and " ++ b ++ " differ")

main :: IO ()
main = do
  hSetBuffering stdout LineBuffering
  args <- getArgs
  case args of
    ["generate",ty,file] -> emit ty file >>= putStr
    [] -> study
    _ -> fail "expected no arguments or generate TYPE FILE"
