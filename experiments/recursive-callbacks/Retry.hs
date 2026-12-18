-- Run against the seed and an isolated elaborator prototype.
module Main (main) where

import Control.Monad (forM_, unless)
import Data.Char (isLower)
import Data.List (intercalate, isInfixOf, isSuffixOf, sort)
import qualified Data.Map as M
import System.Directory (listDirectory)
import System.Environment (getArgs)
import Core.Eval (evalWith)
import Core.Term (termSize)
import Core.Value
import Surface.Compile
import Surface.Interp (interp)
import Surface.Parser (parseTyped)
import Surface.ProofCache (fingerprint)

-- Compare both proof and execution IR, plus complete error and warning text.
corpus :: IO ()
corpus = do
  files <- sort <$> listDirectory "test/cases"
  forM_ [f | f@(h:_) <- files, isLower h, ".surface" `isSuffixOf` f] $ \f -> do
    result <- compileFile ("test/cases/" ++ f)
    case result of
      Left msg -> print (f,msg)
      Right c -> print (f,cWarnings c,fingerprint (cIR c,cErased c))

walk :: String -> Either String Compiled
walk rhs = do
  m <- parseTyped "Walk.surface" (unlines
    [ "walk [] n = n + 1", "walk (y:ys) n = " ++ rhs
    , "step (_, (s,i)) = (s,walk (rawList i) 0)" ])
  (loaded,_) <- fromSources (M.singleton "Walk" m) "Walk"
  compileLoaded loaded

reject :: String -> Either String Compiled -> IO ()
reject reason result = case result of
  Left msg | reason `isInfixOf` msg -> pure ()
           | otherwise -> fail msg
  Right _ -> fail ("expected " ++ reason)

-- Check the state and result on numeral spines and ordinary pairs.
execute :: String -> Compiled -> (Val -> Val) -> IO ()
execute label c answer = do
  forM_ (map N [0..5] ++ [listV [N 2,N 0,N 4],pairV (N 3) (N 1)]) $ \i -> do
    let input = pairV (pairV (N 3) (N (nodeCount i))) (pairV (N 3) i)
        want = pairV (N 3) (answer i)
    unless (interp (cIR c) input == Right want && evalWith True (cStep c) input == want)
      (fail (label ++ " disagrees on " ++ showVal i))
  putStrLn (label ++ "  " ++ show (termSize (cStep c)) ++ " Core nodes")

probe :: Bool -> IO ()
probe retry = do
  let file n = compileFile ("experiments/recursive-callbacks/" ++ n ++ ".surface")
      unbounded = reject "cannot bound the recursion"
      badCheck = reject "must satisfy its annotation"
      foldOn list = "foldl (\\r _ -> walk ys r) n " ++ list
      units n = "[" ++ intercalate "," (replicate n "()") ++ "]"
  direct <- file "Direct" >>= either fail pure
  execute "direct" direct (const (N 1))
  file "Nested" >>= unbounded
  folded <- file "Fold"
  if not retry then do
    unbounded folded
    unbounded (walk (foldOn "[]"))
  else do
    left <- either fail pure folded
    right <- either fail pure (walk "foldr (\\_ r -> walk ys r) n [()]")
    forM_ [("foldl",left),("foldr",right)] $ \(label,c) -> do
      execute label c (const (N 1))
      unless (cStep c == cStep direct) (fail (label ++ " differs from direct Core"))
    empty <- either fail pure (walk (foldOn "[]"))
    execute "empty" empty (\i -> if isZero i then N 1 else zeroV)
    twice <- either fail pure (walk (foldOn (units 2)))
    execute "twice" twice (\i -> N (2 ^ spineLen i))
    unless (any (isInfixOf "exponential") (cWarnings twice)) (fail "missing fuel warning")
    field <- either fail pure (walk "foldl (\\r h -> walk ys (r + spine h)) n [y]")
    execute "runtime elements" field (\i -> N (1 + sum (map spineLen (fromListV i))))
    _ <- either fail pure (walk (foldOn (units 8)))
    unbounded (walk (foldOn (units 9)))
    -- Each singleton costs two expansions, including the base case.
    let many k = walk (intercalate " + " (replicate k (foldOn "[()]")))
    _ <- either fail pure (many 16)
    unbounded (many 17)
    unbounded (walk (foldOn "ys"))
    unbounded (walk "foldl (\\r _ -> walk (y:ys) r) n [()]")
    unbounded (walk "foldl (\\r _ -> let v = walk (y:ys) r in 0) n [()]")
    badCheck (walk "foldl (\\r _ -> assert (\\_ -> False) (walk ys r)) n [()]")
    badCheck (walk (foldOn "[assert (\\_ -> False) ()]"))
    badCheck (walk "foldl (\\r _ -> walk ys r) (assert (\\_ -> False) n) []")

main :: IO ()
main = getArgs >>= \args -> case args of
  ["corpus"] -> corpus
  ["stock"] -> probe False
  ["retry"] -> probe True
  _ -> fail "expected corpus, stock or retry"
