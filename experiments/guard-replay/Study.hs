module Main (main) where

import Control.Exception (evaluate)
import Control.Monad (forM, forM_, unless)
import Data.Either (isLeft)
import Data.List (intercalate)
import qualified Data.Map.Strict as M
import System.CPUTime (getCPUTime)
import System.Mem (performGC)
import Text.Printf (printf)

import Core.Value
import qualified Initial
import StepCases (valid, unsupported)
import StepChecks
import Surface.Compile (Loaded(..), fromSources)
import Surface.Elab (elaborate)
import Surface.Interp (interp)
import Surface.IR (Program)
import Surface.Parser (parseTyped)
import qualified Seed
import qualified Surface.Prove as Retry

provers :: [(String,Program -> Bool)]
provers = [("seed",null . fst . Seed.prove), ("initial",null . fst . Initial.prove),
           ("retry",null . fst . Retry.prove)]

compile :: String -> Either String Program
compile src = do
  m <- parseTyped "Input.surface" src
  (l,_) <- fromSources (M.singleton "Input" m) "Input"
  fst <$> elaborate (ldPrelude l) (ldModules l) (ldMain l)

-- Include lists where every child is larger than a nonempty state.
-- Otherwise a callback on the state can be unreachable in a negative test.
inputs :: [Val]
inputs = [boundary s i | s <- vals, i <- vals]
  where
    trees :: Int -> [Val]
    trees 0 = [zeroV]
    trees n = [pairV a b | k <- [0..n-1], a <- trees k, b <- trees (n-1-k)]
    vals = concatMap trees [0..3] ++ map natV [4,5,8] ++ [listV (replicate n (N 2)) | n <- [2,3]]

cases :: [(String,Bool,String)]
cases =
  [ (label,safe,src)
  | (test,helper) <- [("equalBy fewerChildren",""),
      ("sameLen","\nsameLen [] [] = True\nsameLen (_:xs) (_:ys) = sameLen xs ys\nsameLen _ _ = False")]
  , n <- [0..3]
  , let ys = "[" ++ intercalate "," (replicate n "s") ++ "]"
  , args <- ["xs " ++ ys,ys ++ " xs"]
  , success <- [True,False]
  , (body,defs,onMatch) <- [("head xs","",n>=1),("head (tail xs)","",n>=2),
      ("pick xs","\npick [x] = x",n==1),("pick xs","\npick [] = emptyTree",n==0)]
  , (mode,use,other) <- [("direct",body,"s"),("map","map (\\_ -> " ++ body ++ ") (forest s)","[]"),
                         ("foldl","foldl (\\_ _ -> " ++ body ++ ") s (forest s)","s")]
  , let safe = if success then onMatch else n == 0 && body == "head xs"
        (yes,no) = if success then (use,other) else (other,use)
        label = if safe then mode else "unsafe"
        src = "step (_, (s,i)) = let xs = forest i in (s,if " ++ test ++ " " ++ args ++
              " then " ++ yes ++ " else " ++ no ++ ")" ++ defs ++ helper
  ]

-- The first two catch repeated unfolding on an unchanged capture.
-- In the third the accumulator loses its first cell on the second visit.
controls :: [(String,Bool,String)]
controls =
  [ ("fixed",True,"step (_, (s,i)) = let xs = forest i in if nonempty xs then " ++
                  "(map (\\_ -> head xs) (forest s), if nonempty (tail xs) then head (tail xs) else s) else ([],s)")
  , ("fixed",True,"step (_, (s,i)) = let xs = forest i in if nonempty xs && " ++
                  "any (\\x -> fewerChildren x (head xs)) (forest s) then (s,head xs) else (s,i)")
  , ("changing",False,"step (_, (s,i)) = let xs = forest i in (s,if equalBy fewerChildren xs [s] " ++
                      "then foldl (\\ys _ -> tail ys) xs (forest s) else xs)")
  , ("two guards",True,"step (_, (s,i)) = case forest i of a:b:_ -> let xs = forest a; ys = forest b " ++
                       "in if equalBy fewerChildren xs [] || equalBy fewerChildren ys [] " ++
                       "then (s,[]) else (s,map (\\_ -> (head xs,head ys)) (forest s)); _ -> (s,[])")
  ]

check :: (String,Bool,String) -> IO (M.Map String [Int])
check (label,safe,src) = do
  p <- either (fail . (++ src)) pure (compile src)
  let failures = length (filter (isLeft . interp p) inputs)
      accepted = [f p | (_,f) <- provers]
  unless ((failures == 0) == safe && all (== safe) (tail accepted) && (safe || not (or accepted)))
    (fail (show (label,failures,accepted,src)))
  pure (M.singleton label (1:map fromEnum accepted))

stress :: Int -> String
stress n = "step (_, (s,i)) = case forest i of " ++ intercalate ":" (xs ++ ["_"]) ++ " -> ([" ++
  intercalate "," ["equalBy fewerChildren (forest " ++ x ++ ") [s]" | x <- xs] ++
  "],if nonempty (forest s) then head (forest s) else i); _ -> ([],s)"
  where xs = ["x"++show k | k <- [1..n]]

-- Each failed comparison shares s with map. Only the final guard
-- establishes a fact about the actual capture.
shared :: Int -> Bool -> String
shared n safe = "step (_, (s,i)) = case forest i of " ++ concatMap (++ ":") xs ++ "z:_ -> if " ++
  concat ["not (equalBy (\\x _ -> fewerChildren x s) (forest " ++ x ++ ") [()]) && " | x <- xs] ++
  (if safe then "not (equalBy fewerChildren (forest z) [])" else "True") ++
  " then (s,map (\\_ -> head (forest z)) (forest s)) else (s,[]); _ -> (s,[])"
  where xs = ["x"++show k | k <- [1..n]]

timeProof :: [(String,Program -> Bool)] -> Bool -> String -> IO ()
timeProof variants safe src = do
  p <- either fail pure (compile src)
  forM_ variants $ \(name,accept) -> do
    performGC
    t <- getCPUTime
    ok <- evaluate (accept p)
    u <- getCPUTime
    unless (ok == safe) (fail (name ++ " unexpected verdict on " ++ src))
    printf " %s %.3f ms" name (fromIntegral (u-t)/1e9 :: Double)
  putStrLn ""

main :: IO ()
main = do
  rows <- mapM check (cases ++ controls)
  print ("input pairs",length inputs)
  print ("cases":map fst provers)
  mapM_ print (M.toList (M.unionsWith (zipWith (+)) rows))
  examples <- exampleSources
  let sources = map snd examples ++ guardedMatches ++ valid ++ shadowedProjections ++ projectedTails ++
                guardedTails ++ [src | (src,_,_,_) <- unsupported]
  checked <- forM sources $ \src -> case compile src of
    Left _ -> pure False
    Right p -> do
      let (old,lin) = Seed.prove p
          (new,lin') = Retry.prove p
      unless (map show old == map show new && lin == lin') (fail ("changed proof for " ++ src))
      pure True
  print ("bootstrap programs with matching proof results",length (filter id checked),length sources)
  forM_ [2,4,6,8] $ \n -> do
    printf "%d comparisons" n
    timeProof provers True (stress n)
  putStr "48 cells"
  timeProof provers True ("step (_, (s,i)) = (equalBy fewerChildren (forest i) [" ++ intercalate "," (replicate 48 "s")
             ++ "],if nonempty (forest s) then head (forest s) else i)")
  forM_ [False,True] $ \safe -> do
    printf "10 shared guards, safe = %s" (show safe)
    timeProof [last provers] safe (shared 10 safe)
