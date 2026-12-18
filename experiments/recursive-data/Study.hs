-- Compile the same programs with and without the experimental descent rule.
module Main where

import Control.Monad (forM_, unless)
import Data.List (isInfixOf, isPrefixOf)
import qualified Data.Map.Strict as M
import System.Environment (getArgs)
import System.IO (BufferMode(LineBuffering), hSetBuffering, stdout)

import Core.Content (termId)
import Core.Cost
import Core.Eval
import Core.Report
import Core.Term (termSize)
import Core.Value
import Surface.Compile
import Surface.Interp (interp)
import Surface.Parser (parseTyped)

data Expect = Always | Extended | Reject String

fixtures :: [(String, Expect, [String])]
fixtures =
  [ ("Regular", Always, types "a" ++ walk ++
      ["step (_, (s,i)) = (s, size (Call (Args [Lit i, Call (Args [Lit i])])))"])
  , ("Growing", Always, growing ++ ["step (_, (s,i)) = (s, sample i)"])
  , ("GrowWalk", Reject "infinite type", growing ++ walk ++
      ["step (_, (s,i)) = (s, size (sample i))"])
  , ("SwapBack", Always,
      ["data Expr a b = Lit a b | Call (Args b a)"
      ,"data Args a b = Args (List (Expr b a))"
      ,"size (Lit _ _) = 1"
      ,"size (Call (Args xs)) = 1 + sum (map size xs)"
      ,"step (_, (s,i)) = (s, size (Call (Args [Lit i True, Call (Args [Lit i False])])))"])
  , ("Inline", Always, expr ["total (Call (Args xs)) = sum (map total xs)"])
  , ("Helper", Extended, expr
      ["total (Call args) = totals args", "totals (Args xs) = sum (map total xs)"])
  , ("Forest", Extended,
      ["data Rose = Rose Forest", "data Forest = Forest (List Rose)"
      ,"size (Rose f) = 1 + forest f", "forest (Forest xs) = sizes xs"
      ,"sizes [] = 0", "sizes (x:xs) = size x + sizes xs"
      ,"emptyTree = Rose (Forest [])", "grow [] = emptyTree"
      ,"grow (_:xs) = Rose (Forest [emptyTree, grow xs])"
      ,"step (_, (s,i)) = (s, size (grow (forest i)))"])
  , ("Tree", Always,
      ["size (PackFix []) = 1", "size (PackFix (l:r)) = 1 + size l + size (PackFix r)"
      ,"step (_, (s,i)) = (s,size i)"])
  , ("SplitTree", Extended,
      ["size x = walk x", "walk (PackFix []) = 1"
      ,"walk (PackFix (l:r)) = 1 + size l + size (PackFix r)", "step (_, (s,i)) = (s,size i)"])
  , ("Spine", Extended, spine "more xs")
  , ("Duplicate", Reject termination, spine "more xs + more xs")
  , ("Rebuilt", Reject termination,
      ["count xs = more xs", "more [] = 0", "more (x:xs) = count (x:xs)", entry])
  , ("Cycle", Reject termination, ["count xs = more xs", "more xs = count xs", entry])
  , ("PartialCycle", Reject termination,
      ["count xs = more xs", "more xs = case xs of", "  [] -> 0"
      ,"  (x:rest) -> if Nat x then count xs else count rest", entry])
  ]
  where
    types t = ["data Expr a = Lit a | Call (Args a)", "data Args a = Args (List (Expr " ++ t ++ "))"]
    growing = types "(List a)" ++ ["sample x = Call (Args [Lit [x], Call (Args [Lit [[x]]])])"]
    walk = ["size (Lit _) = 1", "size (Call (Args xs)) = 1 + sum (map size xs)"]
    expr body = ["data Expr = Lit Nat | Call Args", "data Args = Args (List Expr)", "total (Lit n) = n"]
      ++ body ++ ["sample i = Call (Args [Lit (readNat 0 i), Call (Args [Lit 2]), Call (Args [])])"
                 ,"step (_, (s,i)) = (s, total (sample i))"]
    spine body = ["count xs = " ++ body, "more [] = 0", "more (_:xs) = 1 + count xs", entry]
    entry = "step (_, (s,i)) = (s,count (forest i))"

termination :: String
termination = "cannot bound the recursion"

-- Enumerate all ordered binary trees up to five pairs, plus deep inputs.
trees :: Int -> [Val]
trees 0 = [zeroV]
trees n = [pairV a b | k <- [0..n-1], a <- trees k, b <- trees (n-1-k)]

boundary :: Val -> Val -> Val
boundary s i = pairV (pairV (N (nodeCount s)) (N (nodeCount i))) (pairV s i)

checkProgram :: String -> Compiled -> IO ()
checkProgram name c = do
  let term = cStep c
      inputs = concatMap trees [0..5] ++ [N 32,iterate (\x -> pairV x zeroV) zeroV !! 32]
      run = evalWith True term
      reference = interp (cIR c)
  forM_ inputs $ \i -> forM_ [zeroV, pairV (N 1) (N 2)] $ \s -> do
    let x = boundary s i
        expected = case name of
          "Spine" -> Just (spineLen i)
          "Forest" -> Just (2 * spineLen i + 1)
          "SplitTree" -> Just (2 * nodeCount i + 1)
          "Helper" -> Just (maybe 0 id (asNat i) + 2)
          _ -> Nothing
    unless (Right (run x) == reference x) (fail (name ++ " disagrees with IR on " ++ showVal x))
    forM_ expected $ \n -> unless (run x == pairV s (N n)) (fail (name ++ " wrong result on " ++ showVal x))
  forM_ [Reference,Digits] $ \model -> do
    let predict = preparePredictor (predictor model Standard term)
    forM_ [zeroV,N 2,pairV (N 1) zeroV] $ \i -> do
      let x = boundary zeroV i
          (r,Cost t s) = measure model term x
          p = predict x
          bounds k v = maybe False (>= k) (asNat v)
      unless (Right r == reference x && bounds t (fstV p) && bounds s (sndV p))
        (fail (name ++ " failed " ++ show model ++ " on " ++ showVal i))
  let (_,Cost t s) = measure Digits term (boundary zeroV (N 2))
  putStrLn (unwords [name, "accepted", show (termSize term), show t, show s])

main :: IO ()
main = do
  hSetBuffering stdout LineBuffering
  mode:report:cases <- getArgs
  results <- mapM checkCase cases
  writeFile report (unlines results)
  putStrLn ("Checked " ++ show (length cases) ++ " existing cases")
  putStrLn (mode ++ " (accepted rows show Core nodes, digits time and space at input 2)")
  forM_ fixtures $ \(name,expect,src) -> do
    let result = do
          parsed <- parseTyped (name ++ ".surface") (unlines src)
          (loaded,_) <- fromSources (M.singleton name parsed) name
          compileLoaded loaded
        rejection = case expect of
          Reject e -> Just e
          Extended | mode == "baseline" -> Just termination
          _ -> Nothing
    case (rejection,result) of
      (Nothing,Right c) -> checkProgram name c
      (Just msg,Left e) | msg `isInfixOf` e -> putStrLn (name ++ " rejected: " ++ msg)
      (_,Left e) -> fail (name ++ ": " ++ e)
      (_,Right _) -> fail (name ++ " unexpectedly accepted")

-- Detect changes to existing step IDs or rejection diagnostics.
checkCase :: FilePath -> IO String
checkCase file = do
  src <- readFile file
  let directive = "-- expect-error: "
      errors = [drop (length directive) l | l <- lines src, directive `isPrefixOf` l]
  result <- compileFile file
  case (errors,result) of
    ([],Right c) -> pure (file ++ " " ++ show (termId (cStep c)))
    ([msg],Left e) | msg `isInfixOf` e -> pure (file ++ " " ++ e)
    (_,Left e) -> fail (file ++ ": " ++ e)
    (_,Right _) -> fail (file ++ " unexpectedly accepted")
