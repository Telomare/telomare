-- Compare the exact open expressions, including the binding decisions.
module Main (main) where

import qualified Baseline
import Control.Exception (ErrorCall, displayException, evaluate, try)
import Control.Monad (forM_, unless)
import Core.Build
import Core.Eval (eval)
import Core.Term (Term(..), termSize)
import Core.Value (Val(..), pairV, zeroV)
import Data.Bits (finiteBitSize)
import Data.List (isInfixOf)

-- Each level has fresh names. Vary use counts, projections which may
-- cease to be trivial, aliases, dead bindings and loop boundaries.
variants :: String -> E -> E -> [E]
variants name x y =
  [ Z, x, y, Fs x, Sn x, Fs (Sn x), Ap Snd x, x :& x, x :& y
  , IfZ y x x, IfZ x y Z, Loop oneE y (name,Z :& x)
  , Let name x (Fs (V name)), Let name (x :& y) (V name)
  , Let name (x :& y) Z
  ]

examples :: [E]
examples = do
  let i = V "i"
  a <- variants "p" i Z
  b <- variants "q" (V "a") i
  c <- variants "r" (V "b") (V "a")
  d <- variants "s" (V "c") (V "b")
  pure (Let "a" a (Let "b" b (Let "c" c d)))

-- Each loop runs once and stops with the payload from the inner loop.
-- Weighting a use by 2 per loop overflows a machine Int at this depth.
deep :: Int -> E
deep n = Let "x" oneE (foldr wrap (V "x") [1..n])
  where wrap k body = Loop oneE Z ("s" ++ show k,Z :& body)

main :: IO ()
main = do
  let env = [("i",Id)]
  forM_ examples $ \e -> do
    let old = Baseline.optE e
        new = optE e
    unless (show old == show new) (fail (show (e,old,new)))
    let original = eval (compileE env e)
        optimized = eval (compileE env new)
    forM_ [zeroV,pairV (N 2) (N 1)] $ \v ->
      unless (original v == optimized v) (fail (show (e,v)))
  putStrLn (show (length examples) ++ " expressions matched")
  let width = finiteBitSize (0 :: Int)
      run e = eval (compileE [] e) zeroV
  forM_ [width-1,width,width+1] $ \n -> do
    let e = deep n
    unless (run e == N 1 && run (optE e) == N 1) (fail "bad loop result")
    result <- try (evaluate (termSize (compileE [] (Baseline.optE e)))) :: IO (Either ErrorCall Integer)
    case result of
      Left err | n >= width && "unbound variable x" `isInfixOf` displayException err ->
        putStrLn (show n ++ " loops: baseline dropped x, integrated optimizer returned 1")
      Right _ | run (Baseline.optE e) == N 1 -> putStrLn (show n ++ " loops: both returned 1")
      _ -> fail (show result)
