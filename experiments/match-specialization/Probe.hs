module Probe (main) where

import Control.Monad (forM_, unless, when)
import Data.List (isInfixOf)
import Numeric.Natural (Natural)
import System.Environment (getArgs)
import System.FilePath ((</>))
import System.IO (BufferMode(LineBuffering), hSetBuffering, stdout)
import Check (corpus, input)
import Core.Cost
import Core.Eval (evalWith)
import Core.Term (termSize)
import Core.Value
import qualified Main as Study
import Surface.Compile
import Surface.IR (ppProgram)
import Surface.Interp (interp)

-- The producer varies its payload but always selects the same clause.
-- Keep the continuation large enough to expose duplication.
growth :: Int -> String
growth n = unlines
  [ "data Pick = Skip | Pick Nat"
  , "produce x = " ++ concat ["if x == " ++ show i ++ " then Pick (x + " ++ show i ++ ") else "
                            | i <- [1..n-1]] ++ "Pick x"
  , "use Skip = 0"
  , "use (Pick x) = " ++ foldr (\i a -> "(" ++ a ++ " + " ++ show i ++ ")") "x" [1..20::Int]
  , "step (_, (s,i)) = (s, use (produce (spine i)))"
  ]

run :: Compiled -> Val -> Val -> IO ()
run c raw want = do
  let x = input raw
      v = evalWith True (cStep c) x
  unless (v == pairV (pairV (N 2) (N 1)) want && interp (cIR c) x == Right v)
    (fail (show (raw,want,v)))

main :: IO ()
main = do
  hSetBuffering stdout LineBuffering
  (mode:work:files) <- getArgs
  let stock = mode == "stock"
      file name = work </> name ++ ".surface"
      build name = compileFile (file name) >>= either fail pure
      compareStock name actual =
        let path = work </> name ++ ".stock"
        in if stock then writeFile path actual else do
          expected <- readFile path
          unless (expected == actual) (fail ("changed " ++ name))
  putStrLn mode
  forM_ ["Parent","Mixed","Unchecked","Fused"] (Study.declines . file)
  forM_ ["Named","Agree"] $ \name ->
    if mode == "targeted" then do
      c <- build name
      forM_ [0..8] $ \n -> run c (N n) (N n)
      print (name,termSize (cStep c))
    else Study.declines (file name)
  forM_ ["BadProducer","BadConsumer","BadRetry"] $ \name -> do
    r <- compileFile (file name)
    case r of
      Left msg | "must satisfy its annotation" `isInfixOf` msg -> compareStock name msg
      _ -> fail ("expected annotation failure in " ++ name)
  forM_ ["Between","Shared","Checked"] $ \name -> do
    c <- build name
    when (name /= "Checked" || mode /= "eager")
      (compareStock name (ppProgram (cIR c) ++ show (cStep c)))
    forM_ [0..8] $ \n ->
      run c (N n) (if name == "Shared" then pairV (N n) (N n) else N n)
    print (name,termSize (cStep c))
  forM_ ["Ambiguous","Tagged","Duplicate"] $ \name ->
    if stock then Study.declines (file name) else do
      c <- build name
      let duplicate = name == "Duplicate"
      unless (any ("exponential" `isInfixOf`) (cWarnings c) == duplicate) (fail name)
      forM_ [0..5 :: Natural] $ \n -> do
        run c (N n) (N (if duplicate then 2^n else n))
        run c (pairV (N (n+1)) (N 0)) (N (if duplicate then 2 else n+2))
      print (name,termSize (cStep c))
  forM_ [2,4,8,16,17] $ \n -> do
    writeFile (file "Growth") (growth n)
    c <- build "Growth"
    when (mode /= "eager" || n > 16) (compareStock ("Growth" ++ show n) (show (cStep c)))
    forM_ [0..fromIntegral n] $ \x -> run c (N x) (N (210 + x + if x < fromIntegral n then x else 0))
    let (_,Cost t peak) = measure Digits (cStep c) (input (N 1))
    print ("Growth",n,termSize (cStep c),t,peak)
  -- Make the retry necessary in the same program as a costly match
  -- that has nothing to do with the recursion.
  recursive <- readFile (file "Ambiguous")
  let helpers = init . lines
  writeFile (file "Combined") $ unlines (helpers (growth 16) ++ helpers recursive ++
    ["step (_, (s,i)) = (s, (size i, use (produce (spine i))))"])
  if stock then Study.declines (file "Combined") else do
    c <- build "Combined"
    forM_ [0..16] $ \n -> run c (N n)
      (pairV (N n) (N (210 + n + if n < 16 then n else 0)))
    print ("Combined",termSize (cStep c))
  manual <- build "Consumer"
  compareStock "Consumer" (show (cStep manual))
  if stock then Study.declines (file "Delayed") else do
    auto <- build "Delayed"
    print ("manual, automatic, equal",termSize (cStep manual),termSize (cStep auto),cStep manual == cStep auto)
    let saved = work </> "Delayed.core"
    if mode == "eager" then writeFile saved (show (cStep auto)) else do
      expected <- readFile saved
      unless (show (cStep auto) == expected) (fail "different automatic visitors")
    writeFile (work </> "Delayed.ir") (ppProgram (cErased auto))
    writeFile (work </> "Consumer.ir") (ppProgram (cErased manual))
    corpus "Delayed" auto files
