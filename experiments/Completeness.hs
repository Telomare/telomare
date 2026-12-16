-- cabal exec --offline -- runghc experiments/Completeness.hs
module Main (main) where

import Control.Monad (forM, forM_, when)
import Data.List (isInfixOf)
import qualified Data.Map as M
import Core.Value
import Surface.Compile
import Surface.Interp
import Surface.Parser
import Surface.Prelude

-- True means the obligation has a direct derivation in the accompanying note.
cases :: [(String, Bool, String)]
cases =
  [ ("known pattern", True, known patternDown 1)
  , ("known arithmetic guard", True, known arithmeticDown 1)
  , ("wrong result", False, known arithmeticDown 2)
  , ("branch fact", True, branch "y" "i" "s")
  , ("constant divisor", True, branch "3" "i" "s")
  , ("reversed arguments", False, branch "y" "s" "i")
  , ("contract precondition", True, unlines
      [ "p x y = x % y == 0", "f x y requires p x y", "f x y = x"
      , "step (_, (s, i)) = (s, if p i s then f i s else 0)" ])
  , ("known shape", True, "step (_, (s, i)) = (s, if Nat i then (fst i :: (\\r -> r == 0)) else 0)")
  , ("explicit summary", True, ones True 1)
  , ("false summary use", False, ones True 2)
  , ("inferred equality", True, ones False 1)
  , ("false equality", False, ones False 2)
  , ("prefix 4096", True, prefix 4096)
  , ("prefix 4097", True, prefix 4097)
  , ("larger integer gap", True, "step ((a,b), (s, i)) = (s, (20 * a + 21 * b :: (\\r -> not (r == 379))))")
  ]
  where
    patternDown = "down 0 = 1\ndown (_ : xs) = down xs"
    arithmeticDown = "down n decreasing n\ndown n = if n < 1 then 1 else down (n - 1)"
    goal call n = "step (_, (s, i)) = (s, (" ++ call ++ " :: (\\r -> r == " ++ show (n :: Int) ++ ")))"
    known def n = def ++ "\n" ++ goal "down 2" n
    branch divisor x y = "p x y = x % " ++ divisor ++ " == 0\nstep (_, (s, i)) = (s, if p i s then (" ++ x ++ " :: (\\x -> p x " ++ y ++ ")) else 0)"
    ones stated n = (if stated then "ones n ensures \\r -> r == 1\n" else "") ++
      "ones 0 = 1\nones (_ : xs) = ones xs\n" ++ goal "ones i" n
    prefix n = goal ("fst ((1, i) + " ++ show (n :: Int) ++ ")") 0

main :: IO ()
main = do
  pre <- either fail pure (parseModule "<prelude>" (kernelSource ++ "not x = x == 0\n"))
  let compile src = do
        m <- either fail pure (parseModule "<probe>" src)
        pure (compileLoaded (Loaded pre (M.singleton "Probe" m) "Probe"))
      check valid src = do
        compiled <- compile src
        case compiled of
          Left e | "cannot prove" `isInfixOf` e -> pure False
                 | otherwise -> fail (src ++ "\n" ++ e)
          Right c -> do
            when (not valid) (fail ("accepted false obligation\n" ++ src))
            let vals = map natV [0..4] ++ [pairV (natV 2) (natV 1)]
            forM_ vals $ \s -> forM_ vals $ \i -> do
              let x = pairV (pairV (natV (nodeCount s)) (natV (nodeCount i))) (pairV s i)
              either fail (const (pure ())) (interp (cIR c) x)
            pure True
  forM_ cases $ \(name,valid,src) -> do
    ok <- check valid src
    putStrLn (name ++ if ok then " accepted" else if valid then " MISSED" else " rejected (control)")
  -- The result length is base + delta * length(input). Equality of
  -- affine functions requires equal coefficients. A lower bound on all
  -- naturals requires both coefficients of the difference nonnegative.
  let affine =
        [ (valid, def ++ "(f i :: (\\r -> r " ++ op ++ " " ++ show a ++
                  " + " ++ show c ++ " * i)))", def ++ "f i)")
        | base <- [0..2 :: Int], delta <- [0..2 :: Int]
        , a <- [0..2], c <- [0..2]
        , (op,valid) <- [("==",base == a && delta == c),(">=",base >= a && delta >= c)]
        , let def = "f 0 = " ++ show base ++ "\nf (_ : xs) = f xs + " ++
                    show delta ++ "\nstep (_, (s, i)) = (s, " ]
  forM_ affine $ \(valid,src,plain) -> do
    ok <- check valid src
    when (valid && not ok) (fail ("missed induction\n" ++ src))
    when ok $ do
      annotated <- compile src >>= either fail pure
      bare <- compile plain >>= either fail pure
      when (cStep annotated /= cStep bare) (fail ("changed step\n" ++ src))
  putStrLn ("Affine induction checks passed: " ++ show (length affine))
  -- Refine either operand in both directions after testing the result.
  let refinements =
        [ "step (_, (s, i)) = (s, if " ++ p ++ " then (if " ++ v ++
          " then " ++ a ++ " else " ++ a ++ ") else 0)"
        | op <- ["+","-","*","%","/"], v <- ["s","i"]
        , test <- ["Nat (","(\\x -> x == 0) ("]
        , let p = test ++ "i " ++ op ++ " s)"
              a = "(i :: (\\y -> " ++ p ++ "))" ]
  forM_ refinements $ \src -> do
    ok <- check True src
    when (not ok) (fail ("lost a branch fact\n" ++ src))
  putStrLn ("Operand refinement cases passed: " ++ show (length refinements))
  -- Exact oracle. With positive coefficients every possible witness is in [0..c]^2.
  let triples = [(a,b,c) | a <- [1..6 :: Int], b <- [a..6], c <- [0..16]]
  rows <- forM triples $ \(a,b,c) -> do
    let valid = not (or [a*x+b*y == c | x <- [0..c], y <- [0..c]])
        src = "step ((a,b), (s, i)) = (s, (" ++ show a ++ " * a + " ++ show b ++
              " * b :: (\\r -> not (r == " ++ show c ++ "))))"
    ok <- check valid src
    pure (valid,ok,(a,b,c))
  let misses = [t | (True,False,t) <- rows]
  putStrLn ("Arithmetic (total, valid, missed, first misses): " ++
    show (length rows, length [() | (True,_,_) <- rows], length misses, take 6 misses))
