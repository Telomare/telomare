-- Shared single-file protocol for the self-hosted front-end tests.
module StepChecks (exampleSources, staticCallbacks, foldCallbacks, guardedFold, emptyFold, lastChildFold,
                   mapCallbacks, identityMap, mappedGuard, directGuard, stagedArithmetic, guardedLambda,
                   reversePrograms, reverseInput, reversedGuard,
                   flippedFold, shadowedProjections, projectedTails, guardedTails, guardedMatches,
                   loadStep, loadClient, request, text, record, boundary, runBoth, verify) where

import Control.Monad (unless)
import Data.Char (ord)
import qualified Data.Map as M
import Numeric.Natural (Natural)

import Core.Eval (evalWith)
import Core.Value
import Surface.Compile (Compiled, cIR, cStep, cWarnings, compileFile, compileLoaded, fromSources, ldSources, loadTyped)
import Surface.Interp (interp)
import Surface.Parser (parseTyped)
import Surface.Syntax (Pos(..))

-- Exercise operation parameters, their captures and neighboring data
-- patterns through the same source in both compilers.
staticCallbacks :: [String]
staticCallbacks =
  [ stagedArithmetic
  , "step (_, (s,i)) = let f = (case forest i of [] -> trimTree; _ -> extendTree) s in (f i,f s)"
  , "step (_, (s,i)) = (apply extendTree s i,apply trimTree i s)\napply f x y = f x y"
  , "step (_, (s,i)) = (s,twice (trimTree s) i)\ntwice f x = f (f x)"
  , "step (_, (s,i)) = (\\x f (y,z) -> (f x y,z)) s (flip trimTree) (i,s)"
  , "step (_, (s,i)) = (\\f g -> (g i,f s)) (extendTree i) (trimTree s)"
  , "step (_, (s,i)) = (\\f -> (\\x -> (f x,x)) i) (extendTree s)"
  , "step (_, (s,i)) = (s,forward s i fewerChildren)\nforward a b op = test op (a,b)\ntest f (x,y) = if f x y then y else x"
  , "step (_, (s,i)) = (s,run (foldl trimTree s) (forest i))\nrun f xs = f xs"
  , "step (_, (s,i)) = (s,reduce (flip trimTree) s (forest i))\nreduce f a xs = foldl f a xs"
  , "step (_, (s,i)) = let xs = forest i in if null xs then (s,i) else use (trimTree s) xs\nuse f (x:ys) = (f x,PackFix ys)"
  , "step (_, (s,i)) = let xs = forest i in if null xs then (s,i) else (\\(x:_) f -> (s,f x)) xs (extendTree s)"
  , "step (_, (s,i)) = let xs = forest i in if null xs then (s,i) else (s,apply ((\\(x:_) -> trimTree x) xs) s)\napply f a = f a"
  , "step (_, (s,i)) = let f = choose trimTree i in (s,f s)\nchoose op a = op a"
  , "step (_, (s,i)) = (s,ignore extendTree i)\nignore _ x = x"
  , "step (_, (s,i)) = (s,run (if fewerChildren s i then extendTree else trimTree) s i)\nrun f a b = f a b"
  , "step (_, (s,i)) = (s,reduce (if fewerChildren s i then flip trimTree else extendTree) s (forest i))\nreduce f a xs = foldl f a xs"
  , saved "pick xs" "pick [] = extendTree"
  , saved "pick extendTree xs" "pick op [] = op" ]
  where
    -- The guard covers the helper's partial match at the binding of f.
    saved call def = unlines
      [ "step (_, (s,i)) ="
      , "  let xs = forest i"
      , "  in if null xs then (let f = " ++ call ++ " in (s,f s s)) else (s,i)"
      , def ]

-- The callback captures the original list, even when the loop advances.
guardedFold :: String
guardedFold = "step (_, (s,i)) = let xs = forest i in if nonempty xs then (s,foldl (\\_ _ -> head xs) s xs) else (s,i)"

-- An empty captured list stays empty as the traversal advances.
-- Removing this redundant parameter should preserve the generated step.
emptyFold, lastChildFold :: String
emptyFold = "step (_, (s,i)) = let xs = forest i in if null xs then (s,foldl (pick xs) s (forest s)) else (s,i)\npick [] _ x = x"
lastChildFold = "step (_, (s,i)) = let xs = forest i in if null xs then (s,foldl lastChild s (forest s)) else (s,i)\nlastChild _ x = x"

foldCallbacks :: [String]
foldCallbacks =
  [ "step (_, (s,i)) = (s,foldl (\\a b -> a) s (forest i))"
  , "step (_, (s,i)) = (s,foldl (\\a x -> trimTree a x) s (forest i))"
  , "step (_, (s,i)) = foldl (\\(a,b) x -> (x,a)) (s,i) (forest i)"
  , "step (_, (s,i)) = (i,foldl (\\a x -> if fewerChildren a x then s else x) i (forest s))"
  , "step (_, (s,i)) = let delta = trimTree i s in (s,foldl (\\a x -> extendTree a delta) s (forest i))"
  , "step (_, (s,i)) = let f = trimTree (extendTree s i) in (s,foldl (\\a x -> f x) s (forest i))"
  , "step (_, (s,i)) = (s,foldl ((\\y a x -> trimTree y x) s) i (forest i))"
  , "step (_, (s,i)) = (s,foldl (\\a x -> fewerChildren s x) True (forest i))"
  , "step (_, (s,i)) = (s,foldl (\\a x -> foldl (\\b y -> extendTree b x) a (forest x)) s (forest i))"
  , guardedFold
  , "step (_, (s,i)) = let xs = forest i in if nonempty xs then (s,foldl (\\_ _ -> head xs) s (forest s)) else (s,i)"
  , "step (_, (s,i)) = let xs = forest i in if nonempty xs then (let h = head xs in (s,foldl (\\_ _ -> h) s xs)) else (s,i)"
  , "step (_, (s,i)) = (s,foldl (\\a x -> extendTree a (f x)) s (forest i))\nf x = trimTree x x"
  , "step (_, (s,i)) = (s,foldl add s (forest i))\nadd a x = extendTree a x"
  , "advance (a,_) x = (x,a)\nstep (_, (s,i)) = foldl advance (s,s) (forest i)"
  , "step (_, (s,i)) = (s,foldl (use (trimTree i s)) s (forest i))\nuse limit a x = if fewerChildren limit x then a else x"
  , "step (_, (s,i)) = (s,foldl (use (flip trimTree)) s (forest i))\nuse f a x = f a x"
  , "step (_, (s,i)) = (s,foldl (use (if fewerChildren s i then trimTree else extendTree)) s (forest i))\nuse f a x = f a x"
  , "step (_, (s,i)) = (s,foldl count True (forest i))\ncount b x = if b then null (forest x) else False"
  , "step (_, (s,i)) = (s,foldl visit s (forest i))\nvisit a x = foldl add a (forest x)\nadd a x = extendTree a x"
  , "step (_, (s,i)) = let xs = forest i in if nonempty xs then (s,foldl (pick xs) s (forest s)) else (s,i)\npick (x:_) a y = extendTree a x"
  , emptyFold, lastChildFold ]

reverseInput :: String
reverseInput = "step (_, (s,i)) = (s,reverse (forest i))"

-- Reversing the list cannot change which branch calls pick.
reversedGuard :: String
reversedGuard = "step (_, (s,i)) = let xs = forest i in if null (reverse xs) then (s,map (pick xs) (forest s)) else (s,xs)\npick [] x = x"

reversePrograms :: [String]
reversePrograms =
  [ reverseInput, reversedGuard
  , "step (_, (s,i)) = let xs = forest i in if null (reverse xs) then (s,pick xs) else (s,i)\npick [] = emptyTree"
  , "step (_, (s,i)) = let xs = forest i in if nonempty xs then (s,case reverse xs of y:_ -> y) else (s,i)"
  , "step (_, (s,i)) = (s,PackFix (reverse (forest i)))"
  , "step (_, (s,i)) = (s,reverse (reverse (forest i)))"
  , "step (_, (s,i)) = (s,reverse (map (extendTree s) (forest i)))"
  , "step (_, (s,i)) = (s,map reverse (map forest (forest i)))"
  , "step (_, (s,i)) = (s,reverse (map (\\x -> (x,s)) (forest i)))"
  , "step (_, (s,i)) = (s,firstOrLeaf (reverse (forest i)))"
  , "step (_, (s,i)) = (s,tailOrEmpty (reverse (forest i)))"
  , "step (_, (s,i)) = (s,foldl trimTree s (reverse (forest i)))"
  , "step (_, (s,i)) = (s,map (\\x -> reverse (forest x)) (forest i))"
  , "step (_, (s,i)) = (s,reverse (map (fewerChildren s) (forest i)))"
  , "step (_, (s,i)) = (s,reverse (forest emptyTree))"
  , "step (reverse,i) = (i,reverse)"
  , "step (_, (s,i)) = (s,reverse i)\nreverse x = extendTree x x"
  , "step (_, (s,i)) = case reverse (forest i) of [] -> (s,i); x:xs -> (x,PackFix xs)"
  , "step (_, (s,i)) = let xs = forest i in (nonempty (reverse xs),null (reverse xs))"
  , "step (_, (s,i)) = let xs = forest i in if null xs then (s,xs) else (s,reverse xs)"
  , "step (_, (s,i)) = let xs = forest i in if nonempty xs then (s,head (reverse xs)) else (s,i)"
  , "step (_, (s,i)) = let xs = forest i in if nonempty (reverse xs) then (s,head xs) else (s,i)" ]

identityMap :: String
identityMap = "step (_, (s,i)) = (s,map (\\x -> x) (forest i))"

-- Both guards establish the same empty-list fact inside the callback.
mappedGuard, directGuard :: String
mappedGuard = "step (_, (s,i)) = let xs = forest i in if null (map forest xs) then (s,map (pick xs) (forest s)) else (s,xs)\npick [] x = x"
directGuard = "step (_, (s,i)) = let xs = forest i in if null xs then (s,map (pick xs) (forest s)) else (s,xs)\npick [] x = x"

mapCallbacks :: [String]
mapCallbacks =
  [ identityMap
  , "step (_, (s,i)) = (s,PackFix (map (extendTree s) (forest i)))"
  , "step (_, (s,i)) = (s,map (\\x -> (s,x)) (forest i))"
  , "step (_, (s,i)) = (s,map (fewerChildren s) (forest i))"
  , "step (_, (s,i)) = (s,map forest (forest i))"
  , "step (_, (s,i)) = (s,map fst (map (\\x -> (x,s)) (forest i)))"
  , "step (_, (s,i)) = (s,map (bump s) (forest i))\nbump y x = extendTree y x"
  , "step (_, (s,i)) = (s,map (\\x -> if fewerChildren x s then x else s) (forest i))"
  , "step (_, (s,i)) = (s,map (map (extendTree s)) (map forest (forest i)))"
  , "step (_, (s,i)) = (s,foldl extendTree s (map (trimTree s) (forest i)))"
  , "step (_, (s,i)) = let xs = forest i in if nonempty xs then (s,map (\\x -> extendTree (head xs) x) xs) else (s,xs)"
  , "step (_, (s,i)) = let xs = map (extendTree s) (forest i) in (s,map (\\x -> firstOrLeaf xs) (forest s))"
  , "step (_, (s,i)) = (s,map (foldl trimTree s) (map forest (forest i)))"
  , "step (_, (s,i)) = (s,map inc (forest i))\ninc x = extendTree x x"
  , "step (map,i) = (i,map)"
  , "step (_, (s,i)) = (s,map s i)\nmap x y = trimTree x y"
  , directGuard, mappedGuard
  , "step (_, (s,i)) = (s,map (choose (forest i)) (forest s))\nchoose xs = case xs of [] -> trimTree emptyTree; x:_ -> extendTree x"
  , "step (_, (s,i)) = let xs = forest i in case map (trimTree s) xs of [] -> (s,i); _:_ -> (s,head xs)"
  , "step (_, (s,i)) = let xs = forest i in if nonempty xs then (s,head (map (trimTree s) (map (extendTree s) xs))) else (s,i)"
  , "step (_, (s,i)) = let xs = forest i in if nonempty xs then (s,map (pick (map (trimTree s) xs)) (forest s)) else (s,xs)\npick (x:_) _ = x"
  , "step (_, (s,i)) = let xs = forest i in if nonempty (map forest xs) then (s,head xs) else (s,i)"
  , "step (_, (s,i)) = let xs = forest i in if null (map forest xs) then (s,pick xs s) else (s,s)\npick [] x = x"
  , "step (_, (s,i)) = (s,map (\\x -> (x,forest x)) (forest i))"
  , "step (_, (s,i)) = (s,map (if fewerChildren s i then extendTree s else trimTree i) (forest s))"
  , "step (_, (s,i)) = (s,map (\\x -> map (\\y -> trimTree x y) (forest x)) (forest i))"
  , "step (_, (s,i)) = (s,map (\\(x,y) -> trimTree x y) (map (\\x -> (x,s)) (forest i)))"
  , "step (_, (s,i)) = let xs = forest i in if nonempty xs then (s,map (pick xs) (forest s)) else (s,xs)\npick (x:_) _ = x" ]

-- Save the result after one argument. Both compilers should emit the
-- same Core as applying both arguments in the selected branch.
stagedArithmetic :: String
stagedArithmetic = "step (_, (s,i)) = let adjust = (if fewerChildren s i then extendTree else trimTree) s in (s,adjust i)"

-- Check that the seed and bootstrap capture the same field when the
-- result of a guarded lambda is saved for a later application.
guardedLambda :: String
guardedLambda = unlines
  [ "step (_, (s,i)) ="
  , "  let xs = forest i"
  , "  in if nonempty xs then"
  , "       let f = (\\(x:_) -> extendTree x) xs"
  , "       in (s,f s)"
  , "     else (s,i)" ]

-- The callback is fixed before the traversal starts. Every two flips
-- cancel, even at depths the seed once mistook for recursive growth.
flippedFold :: Int -> String
flippedFold n = "step (_, (s,i)) = (s,foldl " ++ concat (replicate n "(flip ") ++
                "trimTree" ++ replicate n ')' ++ " s (forest i))"

-- The local operation must not capture the list projection.
shadowedProjections :: [String]
shadowedProjections =
  [ "step (_, (s,i)) = let fst = trimTree s in (fst i,firstOrLeaf (forest i))"
  , "step (_, (s,i)) = let snd = trimTree s in (snd i,PackFix (tailOrEmpty (forest i)))" ]

-- Exercise descent through the original list in both parameter positions.
projectedTails :: [String]
projectedTails =
  [ "step (_, (s,i)) = (s,f (forest i) s)\nf xs a = case xs of [] -> a; rest -> f (tailOrEmpty xs) (extendTree a (firstOrLeaf rest))"
  , "step (_, (s,i)) = (s,f (forest i) s)\nf xs a = case xs of [] -> a; _ -> f (tailOrEmpty xs) (extendTree a (firstOrLeaf xs))"
  , "step (_, (s,i)) = (s,f (forest i) s)\nf xs a = case xs of [] -> a; _ -> f (tail xs) (extendTree a (head xs))"
  , "step (_, (s,i)) = (s,f s (forest i))\nf a xs = case xs of x:_ -> f (trimTree a x) (tailOrEmpty xs); [] -> a" ]

-- Both compilers must recognize the same child through a total
-- projection or a helper that pattern matches the tested list again.
guardedTails :: [String]
guardedTails =
  [ prefix ++ guard
  | (h,t) <- [("firstOrLeaf","tailOrEmpty"),("head","tail")]
  , (prefix,next) <-
      [ ("step (_, (s,i)) = (s,f (forest i) s)\nf xs a = ",
         "f (" ++ t ++ " xs) (extendTree a (" ++ h ++ " xs))")
      , ("step (_, (s,i)) = (s,f s (forest i))\nf a xs = ",
         "f (trimTree a (" ++ h ++ " xs)) (" ++ t ++ " xs)") ]
  , guard <- ["if nonempty xs then " ++ next ++ " else a","if null xs then a else " ++ next] ]

-- A preceding test discharges the single-arm match. Exercise both
-- shapes, whole-list aliases, a partial application and both loop orders.
guardedMatches :: [String]
guardedMatches =
  [ guardedLambda
  , "step (_, (s,i)) = let xs = forest i in if null xs then (s,i) else (\\(x:ys) -> (x,PackFix ys)) xs"
  , "step (_, (s,i)) = let xs = forest i in if nonempty xs then pick xs else none xs s\npick (x:ys) = (x,PackFix ys)\nnone [] a = (a,a)"
  , "step (_, (s,i)) = let xs = forest i in if null xs then (\\[] -> (s,s)) xs else (\\a (x:_) -> (a,x)) s xs"
  , "step (_, (s,i)) = let xs = forest i in if null xs then (s,i) else pick xs (s,i) xs\npick (x:_) (a,b) (_:ys) = (extendTree a x,PackFix ys)"
  , "step (_, (s,i)) = case forest i of [] -> (s,i); xs -> (\\ys -> (head ys,PackFix (tail ys))) xs"
  , "step (_, (s,i)) = let xs = forest i in if nonempty xs then forward xs else (s,i)\nforward ys = pick ys\npick (x:zs) = (x,PackFix zs)"
  , "step (_, (s,i)) =\n  let xs = forest i\n  in if null xs then (s,i) else\n       let f = add xs\n       in (s,f s)\nadd (x:_) = extendTree x"
  , "step (_, (s,i)) = let xs = forest i in if nonempty xs then (s,add xs s) else (s,i)\nadd (x:_) = extendTree x"
  , "step (_, (s,i)) = let xs = forest i in if nonempty xs then (s,(\\(x:_) -> extendTree x) xs s) else (s,i)"
  , "step (_, (s,i)) = let xs = forest i in if nonempty xs then (\\(x:_) -> (x,head xs)) xs else (s,i)"
  , "step (_, (s,i)) =\n  let xs = forest i\n  in if null xs then (s,i) else\n       let f = case xs of x:_ -> extendTree x\n       in (s,f s)\n"
  , "step (_, (s,i)) = let xs = forest i in if nonempty xs then (case xs of x:ys -> (x,PackFix ys)) else (case xs of [] -> (s,i))"
  , "step (_, (s,i)) = let xs = forest i in if null xs then (s,i) else (s,(case xs of x:_ -> trimTree x) s)"
  , "step (_, (s,i)) = case forest i of [] -> (s,i); xs -> case xs of x:ys -> (x,PackFix ys)"
  , "step (_, (s,i)) = case forest i of x:_ -> (x,i); xs -> case xs of [] -> (s,s)"
  , "step (_, (s,i)) = let xs = forest i in if null xs then (i,s) else case xs of ys -> (head ys,PackFix (tail ys))"
  , "step (_, (s,i)) = (s,f (forest i) s)\nf xs a = if null xs then a else case xs of x:ys -> f ys (extendTree a x)"
  , "step (_, (s,i)) = (s,f s (forest i))\nf a xs = if nonempty xs then (case xs of x:ys -> f (trimTree a x) ys) else (case xs of [] -> a)" ]

-- Run the same files through every pass, including the cost translator.
exampleSources :: IO [(String,String)]
exampleSources = mapM (\(label,path) -> (label,) <$> readFile path)
  [ ("counter","examples/counter.surface")
  , ("helper","examples/surface/HelperCounter.surface")
  , ("reset","examples/surface/ResetCounter.surface")
  , ("local","examples/surface/LetCounter.surface")
  , ("uncons","examples/surface/Uncons.surface")
  , ("sum","examples/surface/SumList.surface")
  , ("lastPair","examples/surface/LastPair.surface")
  , ("history","examples/surface/History.surface")
  , ("nestedLet","test/cases/ok_nested_let.surface")
  ]

loadStep :: FilePath -> IO Compiled
loadStep file = do
  compiled <- compileFile file >>= either fail pure
  unless (null (cWarnings compiled)) (fail (unlines (cWarnings compiled)))
  pure compiled

-- Call a pass directly with synthetic trees and explicit work limits.
loadClient :: FilePath -> [String] -> IO Compiled
loadClient file source = do
  (modules,_) <- loadTyped file >>= either fail pure
  either fail pure $ do
    m <- parseTyped "Client.surface" (unlines source)
    (loaded,_) <- fromSources (M.insert "Client" m (ldSources modules)) "Client"
    compileLoaded loaded

text :: String -> Val
text = listV . map (N . fromIntegral . ord)

request :: String -> Val
request = pairV (N 1) . text

record :: Pos -> Natural -> Val -> Val
record (Pos _ l c) k payload =
  pairV (N (fromIntegral l)) (pairV (N (fromIntegral c)) (pairV (N k) payload))

boundary :: Val -> Val -> Val
boundary state input =
  pairV (pairV (N (nodeCount state)) (N (nodeCount input))) (pairV state input)

runBoth :: Compiled -> String -> Val -> IO Val
runBoth compiled label input = do
  let arg = boundary (N 3) input
      actual = evalWith True (cStep compiled) arg
  ir <- either fail pure (interp (cIR compiled) arg)
  unless (ir == actual) (fail (label ++ " disagrees in the interpreter"))
  unless (not (isZero actual) && isZero (fstV actual)) (fail (label ++ " expected a zero state"))
  pure (sndV actual)

verify :: Compiled -> String -> Val -> Natural -> Val -> IO ()
verify compiled label input status records = do
  actual <- runBoth compiled label input
  let expected = pairV (N status) records
  unless (actual == expected) (fail (label ++ " got " ++ showVal actual ++ " expected " ++ showVal expected))
