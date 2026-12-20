-- Shared single-file protocol for the self-hosted front-end tests.
module StepChecks (exampleSources, naturalPrograms, numericPrimitives, divisionPrimitives, largeLiteral, staticCallbacks, foldCallbacks, guardedFold, emptyFold, lastChildFold,
                   mapCallbacks, identityMap, mappedGuard, directGuard, stagedArithmetic, guardedLambda, scanPrograms,
                   reversePrograms, reverseInput, reversedGuard, rightFolds, rightPair, consPrograms, secondProjections,
                   savedSingleton, capturedSingletons, emptyCase, emptyTraversals, flattenChildren, appendForests,
                   flippedFold, shadowedProjections, projectedTails, guardedTails, guardedMatches, proofPrograms,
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

numericPrimitives, divisionPrimitives, largeLiteral :: String
numericPrimitives = "step ((n,m),_) = (n * m, n == m)"
divisionPrimitives = "step ((n,_),_) = (n / 5,n % 5)"
largeLiteral = "step _ = (32,65535)"

naturalPrograms :: [String]
naturalPrograms = lengthTraversals ++
  [ "step ((n,m),_) = (n + m * 2 - 1, n - m - 1)"
  , numericPrimitives
  , divisionPrimitives
  , "step ((n,m),_) = (n / 5 * m % 3,n % 4 / 2 + m)"
  , "step ((n,m),_) = (n / (m + 1),n % (1 + m))"
  , "step ((n,m),_) = (case m of 0 -> n; _ -> n / m, m)"
  , "step ((n,m),_) = if m == 0 then ([],[]) else (map (flip (/) m) [n,m],map (flip (%) m) [m,n])"
  , "step ((n,m),_) = if 0 < m then (map (divide m) [n,m],m) else ([],m)\ndivide d x = x / d"
  , "step ((n,m),(_,i)) = let xs = forest i in if nonempty xs then (n / length xs,m % length xs) else (n,m)"
  , "step ((n,m),_) = (case n of 0 -> 9; 1 -> 8; x -> x,m)"
  , "f 0 = 7; step ((n,m),_) = (map f [n,m,0,1],map f []); f 0 = 3; f n = n"
  , "step (_, (s,i)) = (s,f (forest i)); f [] = emptyTree; f (x:_) = x"
  , "step ((n,m),_) = (f n m,f m n); f 1 x = x; f x y = x + y"
  , "step (_, (s,i)) = (s,f (forest i) s); f [] x = x; f (x:xs) a = if fewerChildren a x then f xs x else f xs a"
  , "step (_, (s,i)) = (s,f s (forest i)); f a [] = a; f a (x:xs) = if fewerChildren x a then x else f a xs"
  , "step ((n,m),_) = (f n [], f n [m]); f a [] = a; f n (x:xs) = if x == 0 then f n xs else x"
  , "step (_, (s,i)) = (s,f extendTree (forest i) s i); f op [] = op; f x (_:_) = x"
  , "step (_, (s,i)) = (s,f extendTree (forest i)); f op [] = op emptyTree emptyTree; f x (y:_) = x y y"
  , "step (_, (s,i)) = (s,f (forest i) trimTree); f [] _ = emptyTree; f (x:_) op = op x x"
  , "step (_, (s,i)) = let xs = forest i in (s,case length xs of 0 -> i; _ -> head xs)"
  , "step (_, (s,i)) = let xs = forest i in (s,case length xs of 1 -> (case xs of [x] -> x); _ -> i)"
  , "step ((n,m),_) = (n <= m && n /= 0, n > m || n >= 3 && m < 2)"
  , "step ((n,m),_) = (foldl (+) 0 [n,m,1], map (flip (-) 2) [n,m])"
  , "step ((n,m),_) = (foldr (-) 1 [n,m], map ((+) n) [1,m])"
  , "step (_, (s,i)) = (length (forest i),length [s,i])"
  , largeLiteral
  , "step _ = (\"\", \"λ\\n\\\"\\\\\")"
  , "step _ = (length \"abcdefghijklmnopqrstuvwxyz\", [\"let\",\"in\",\"\"])"
  , "step ((n,m),_) = (elem n [0,m,3],elemBy (<) m [n])"
  , "step _ = (equalBy (==) \"\" \"\",equalBy (==) \"x\" \"\")"
  , "step ((n,_),_) = (map (equalBy (==) [n]) [[],[1],[n]],equalBy (\\x y -> n + x == y) [1] [3])"
  , "step (_, (s,i)) = (equalBy fewerChildren (forest s) (forest i),elemBy fewerChildren s (forest i))"
  , "step _ = (keyword \"if\",keyword \"i\")\nkeyword w = elemBy sameText w names\nsameText = equalBy (==)\nnames = [\"in\",\"if\"]"
  , "step = snd"
  , "step = swap; swap (_, (s,i)) = (i,s)"
  , "step _ = (1:empty,True:empty); empty = []"
  , "step x = (elem x,equalBy x); elem x = x; equalBy _ = ()"
  , "step ((n,m),_) = (n + 1:m:[],length [])"
  , "step (_, (s,i)) = let xs = forest i in (s,if length xs >= 2 then head (tail xs) else s)"
  , "step (_, (s,i)) = let xs = forest i in (s,if length (tailOrEmpty xs) >= 1 then head (tail xs) else s)"
  , "step (_, (s,i)) = let xs = forest i in (s,if length xs <= 1 then s else head (tail xs))"
  , "step (_, (s,i)) = let xs = forest i in (s,if length xs /= 0 then head xs else s)"
  , "step (_, (s,i)) = let xs = forest s in (s,if length xs > 0 && length xs < 2 then map (pick xs) (forest i) else forest i)\npick [x] _ = x"
  , "step (_, (s,i)) = let xs = forest s in (s,if 1 == length (reverse xs) then map (pick xs) (forest i) else forest i)\npick [x] _ = x"
  , "step (_, (s,i)) = let xs = forest s in (s,if length xs /= 1 then forest i else map (pick xs) (forest i))\npick [x] _ = x"
  , "step (_, (s,i)) = let xs = forest s in (s,if length (filter (\\x -> fewerChildren x i) xs) > 1 then map (pick xs) (forest i) else forest i)\npick (_:x:_) _ = x"
  , "step (_, (s,i)) = let xs = forest s in (s,if 1 < length xs then map (pick xs) (forest i) else forest i)\npick (_:x:_) _ = x"
  ]

-- Use independent suffix calculations where the seed cannot establish
-- descent, and where we want to check the exact number of ticks.
proofPrograms :: [(String,Natural -> [Val] -> [Val])]
proofPrograms =
  [ worker "if length xs >= n + 1 then keep n (tail xs) else xs" keep
  , worker "if 1 + n <= length xs then keep n (tailOrEmpty xs) else xs" keep
  , worker "if length xs < n + 1 then xs else keep n (tail xs)" keep
  , worker "if not (length xs <= n) then keep n (tail xs) else xs" keep
  , worker "if length xs >= n + 1 then (case xs of _:ys -> keep n ys) else xs" keep
  , worker "if length xs >= n + 2 then keep n (tail (tail xs)) else xs" (shrink 2 0)
  , worker "if length xs >= n + 1 then keep (n+1) (tail xs) else xs" (shrink 1 1)
  , worker "if n > 0 then (if length xs >= n then keep n (tail xs) else xs) else xs" positive
  , worker "if length xs >= n then (if n > 0 then keep n (tail xs) else xs) else xs" positive
  , worker "let bound = n + 1 in if length xs >= bound then keep n (dropOne xs) else xs\ndropOne zs = tail zs" keep
  , worker "if length (tailOrEmpty xs) >= 1 then keep n (tail (tail xs)) else xs" (const (shrink 2 0 0))
  , worker "if nonempty xs then keep n (tail xs) else xs" (const (const []))
  , worker "if nonempty (reverse xs) then tail xs else xs\nreverse x = x" (const (drop 1))
  , ("step ((n,_),(_,i)) = ((),keep (forest i) n)\nkeep xs n = if length xs >= n+1 then keep (tail xs) n else xs",keep)
  , ("step ((n,_),(_,i)) = ((),keep n (keep n (forest i)))\nkeep n xs = if length xs >= n+1 then keep n (tail xs) else xs",keep)
  ]
  where
    worker body oracle = ("step ((n,_),(_,i)) = ((),keep n (forest i))\nkeep n xs = " ++ body,oracle)
    keep = shrink 1 0
    positive 0 xs = xs
    positive n xs = keep (n-1) xs
    shrink :: Int -> Natural -> Natural -> [Val] -> [Val]
    shrink stride delta n xs
      | length xs >= fromIntegral n + stride = shrink stride delta (n+delta) (drop stride xs)
      | otherwise = xs

-- A stronger stopping condition can leave a nonempty suffix.
lengthTraversals :: [String]
lengthTraversals =
  [ "step ((n,_),(_,i)) = ((),keep n (forest i))\nkeep n xs = if n < length xs then keep n (tail xs) else xs"
  , "step ((n,_),(_,i)) = ((),keep n (forest i))\nkeep n xs = if length xs <= n then xs else keep n (tail xs)"
  , "step ((n,_),(_,i)) = ((),keep n (forest i))\nkeep n xs = if length xs > n then keep n (tailOrEmpty xs) else xs"
  , "step ((n,_),(_,i)) = ((),keep (forest i) n)\nkeep xs n = if length xs > n then keep (tail xs) (n+1) else xs"
  , "step ((_,_),(s,i)) = ((),keep (forest i) (forest s))\nkeep xs ys = if length xs > length ys then keep (tail xs) ys else xs"
  , "step ((n,_),(_,i)) = ((),keep n (forest i))\nkeep n xs = if n >= length xs then xs else case xs of _:ys -> keep n ys"
  , "step ((n,_),(_,i)) = ((),keep n (forest i))\nkeep n xs = if limit n < length xs then keep n (tail xs) else xs\nlimit n = n + 1"
  , "step ((n,m),_) = if n < m then (n / m,n % m) else (m,n)"
  , "step ((n,m),_) = if n >= m then ([],[]) else (map (flip (/) m) [n,m],map (flip (%) m) [m,n])"
  , "step ((n,_),(s,i)) = let xs = forest i in if n < length xs then (s,map (extendTree (head xs)) (forest s)) else (s,[])"
  , "step (_,(_,i)) = ((),f (forest i))\nf xs = if length xs >= 1 then f (tail xs) else xs"
  , "step (_,(_,i)) = ((),f (forest i))\nf xs = if length xs > 1 then f (tail xs) else xs"
  , "step (_,(_,i)) = ((),f (forest i))\nf xs = if length xs > 1 then f (tail (tail xs)) else xs"
  , "step (_,(_,i)) = ((),f (forest i))\nf xs = if length xs > 2 then f (tail (tail (tail xs))) else xs"
  , "step (_,(_,i)) = ((),f (forest i))\nf xs = case xs of [] -> []; _:ys -> f (tailOrEmpty ys)"
  , "step (_,(_,i)) = ((),f (forest i))\nf xs = if length xs < 2 then xs else f (tail xs)"
  , "step (_,(_,i)) = ((),f (forest i))\nf xs = if length xs == 2 then f (tail xs) else xs"
  , "step (_,(_,i)) = ((),f (forest i))\nf xs = if length xs /= 1 then xs else f (tail xs)"
  , "step (_,(_,i)) = ((),f (forest i))\nf xs = if 0 == length xs then xs else f (tail xs)"
  , "step (_,(_,i)) = ((),f (forest i))\nf xs = case xs of [] -> xs; _:ys -> f ys"
  , "step (_,(_,i)) = ((),f (forest i))\nf xs = case xs of [] -> xs; rest -> f (tail rest)"
  , "step (_,(_,i)) = ((),f (forest i))\nf xs = if nonempty xs then f (tail xs) else xs"
  , "step (_, (s,i)) = (s,f (forest i) s)\nf xs a = if length xs > 1 then f (tail xs) (head (tail xs)) else a"
  , "step (_, (s,i)) = (s,f (forest i) s)\nf xs a = if length xs >= 2 then f (tail xs) (extendTree a (head xs)) else a"
  , "step (_, (s,i)) = (s,f (forest i) s)\nf xs a = if length xs == 2 then f (tail xs) (case xs of [_,x] -> x) else a"
  , "step (_, (s,i)) = (s,f (forest i) s)\nf xs a = if length xs < 2 then a else case xs of _:ys -> f ys (head ys)"
  , "step (_, (s,i)) = (s,f s (forest i))\nf a xs = if 2 > length xs then a else f (head (tail xs)) (tail xs)"
  ]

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

-- Right folds take the item first. Track both fields of a pair so
-- traversing in the wrong direction changes the result.
rightPair :: String
rightPair = "step (_, (s,i)) = foldr (\\x (a,_) -> (x,a)) (s,s) (forest i)"

rightFolds :: [String]
rightFolds =
  [ rightPair
  , "step (_, (s,i)) = (s,foldr trimTree s (forest i))"
  , "step (_, (s,i)) = (s,foldr (flip trimTree) s (forest i))"
  , "step (_, (s,i)) = (s,foldr (if fewerChildren s i then flip trimTree else extendTree) s (forest i))"
  , "step (_, (s,i)) = (s,foldr first s (forest i))\nfirst x _ = x"
  , "step (_, (s,i)) = (s,foldr (pick s) i (forest i))\npick limit x a = if fewerChildren limit x then x else a"
  , "step (_, (s,i)) = (s,foldr (\\x a -> trimTree x (extendTree s a)) i (forest i))"
  , "step (_, (s,i)) = let f = foldr trimTree s in (f (forest i),f (forest s))"
  , "step (_, (s,i)) = (s,map (foldr trimTree s) (map forest (forest i)))"
  , "step (_, (s,i)) = (s,foldr (\\x a -> if x then a else s) i (map (fewerChildren s) (forest i)))"
  , "step (_, (s,i)) = let xs = forest i in if nonempty xs then (s,foldr (\\_ _ -> head xs) s xs) else (s,i)"
  , "step (_, (s,i)) = let xs = forest i in if null xs then (s,foldr (pick xs) s (forest s)) else (s,i)\npick [] x _ = x"
  , "step (_, (s,i)) = (s,foldr trimTree s (forest emptyTree))"
  , "step (foldr,i) = (i,foldr)"
  , "step (_, (s,i)) = (s,foldr s i)\nfoldr x y = trimTree y x" ]

-- Compare the emitted steps for both placements in the bootstrap.
secondProjections :: [(String,String)]
secondProjections =
  [ (prefix ++ "let x = head (tail xs) in map (\\_ -> x) (forest s))",
     prefix ++ "map (\\_ -> head (tail xs)) (forest s))")
  | source <- ["s:i:forest i","reverse (s:i:forest i)"]
  , let prefix = "step (_, (s,i)) = let xs = " ++ source ++ " in (s," ]

-- Match before the loop as a reference for the captured versions.
savedSingleton :: String
savedSingleton = "step (_, (s,i)) = let xs = [s] in (s,case xs of [x] -> map (\\_ -> x) (forest i))"

capturedSingletons :: [String]
capturedSingletons =
  [ "step (_, (s,i)) = let xs = [s] in (s,map (\\_ -> case xs of [x] -> x) (forest i))"
  , "step (_, (s,i)) = let xs = [s] in (s,map (pick xs) (forest i))\npick [x] _ = x" ]

-- Free variables in the result must distinguish independent uses
-- of a polymorphic literal from repeated references to a parameter.
literalPrograms :: [String]
literalPrograms =
  [ savedSingleton
  , "step (_, (s,i)) = (s,Nil)"
  , "step (_, (s,i)) = (s,dup [])\ndup x = (x,x)"
  , "step (_, (s,i)) = let xs = [] in (xs,xs)"
  , "step (_, (s,i)) = let xs = [] in (s:xs,True:xs)"
  , "step (_, (s,i)) = ([s,i],[(s,i),(i,s)])"
  , "step (_, (s,i)) = (s,[[],[s],i:[]])"
  , "step (_, (s,i)) = ([[],[]],[[s],[]])"
  , "step (_, (s,i)) = (s,if fewerChildren s i then [] else [i])"
  , "step (_, (s,i)) = (s,head (tail (reverse [s,i])))"
  , "step (_, (s,i)) = (s,case reverse [s,i] of [x,y] -> y)"
  , "step (_, (s,i)) = select [s,i]\nselect [x,y] = (y,x)"
  , "step (_, (s,i)) = (s,case map forest [] of [] -> i)"
  , "step (_, (s,i)) = (s,map forest [])"
  , "step (_, (s,i)) = (s,map (\\(a,b) -> a) [])"
  , "step (_, (s,i)) = (s,PackFix [])"
  , "step (_, (s,i)) = (s,foldr Cons [] (forest i))"
  , "step (_, (s,i)) = (s,foldl (\\ys x -> x:ys) [] (forest i))"
  , "step (_, (s,i)) = (s,foldr extendTree i [])" ]

-- Compare the empty traversals with a direct match on [].
emptyCase, flattenChildren, appendForests :: String
emptyCase = "step (_, (s,i)) = (s,case [] of [] -> s)"
flattenChildren = "step (_, (s,i)) = (s,concatMap forest (forest i))"
appendForests = "step (_, (s,i)) = (s,append (forest s) (forest i))"

emptyTraversals :: [String]
emptyTraversals =
  [ "step (_, (s,i)) = (s,case " ++ expr ++ " of [] -> s)"
  | expr <- ["filter (\\_ -> False) (forest i)", "takeWhile (\\_ -> False) (forest i)",
             "dropWhile (\\_ -> True) (forest i)",
             "concatMap (\\_ -> []) (forest i)", "foldr (\\_ _ -> []) [] (forest i)",
             "foldl (\\_ _ -> []) [] (forest i)", "foldr (\\_ xs -> xs) [] (forest i)"] ]

joinPrograms :: [String]
joinPrograms =
  [ appendForests, flattenChildren, emptyCase
  , "step (_, (s,i)) = (s,append [] [])"
  , "step (_, (s,i)) = (s,append [s,i] (forest s))"
  , "step (_, (s,i)) = (s,append (map (\\x -> (s,x)) (forest s)) [(s,i)])"
  , "step (_, (s,i)) = (s,flip append (forest s) (forest i))"
  , "step (_, (s,i)) = (s,map (flip append [s]) (map forest (forest i)))"
  , "step (_, (s,i)) = (s,head (append (forest i) (append (forest s) [s])))"
  , "step (_, (s,i)) = (s,head (tail (append (s:forest i) (i:forest s))))"
  , "step (_, (s,i)) = (s,case append [s] [i] of [x,y] -> y)"
  , "step (_, (s,i)) = (s,foldl append [] (map forest (forest i)))"
  , "step (_, (s,i)) = (s,foldr append [] (map forest (forest i)))"
  , "step (_, (s,i)) = (s,concat [])"
  , "step (_, (s,i)) = (s,concat [[s],[i],forest s])"
  , "step (_, (s,i)) = (s,concat (map forest (forest i)))"
  , "step (_, (s,i)) = (s,concatMap (\\x -> [s,x]) (forest i))"
  , "step (_, (s,i)) = (s,concatMap (double s) (forest i))\ndouble a x = [a,x]"
  , "step (_, (s,i)) = (s,concatMap (\\x -> [(x,s),(i,x)]) (forest i))"
  , "step (_, (s,i)) = (s,concatMap (append [s]) [[i],[],[s,i]])"
  , "step (_, (s,i)) = (s,concatMap (\\x -> concatMap (\\y -> [s,x,y]) (forest x)) (forest i))"
  , "step (_, (s,i)) = (s,head (tail (concatMap (\\x -> [s,x]) (s:forest i))))"
  , "step (_, (s,i)) = (s,case concatMap forest [] of [] -> i)"
  , "step (_, (s,i)) = (s,append s i)\nappend x y = trimTree x y"
  , "step (concat,concatMap) = (concatMap,concat)" ]

-- These use the same list joins as Resolve and Lower.
consPrograms :: [String]
consPrograms = capturedSingletons ++ emptyTraversals ++ literalPrograms ++ joinPrograms ++
  concatMap (\(saved,captured) -> [saved,captured]) secondProjections ++
  [ "step (_, (s,i)) = (s,Cons i (forest s))"
  , "step (_, (s,i)) = (s,s:i:forest s)"
  , "step (_, (s,i)) = (s,trimTree i s:forest i)"
  , "step (_, (s,i)) = (s,foldr (\\x xs -> x:s:xs) (forest s) (forest i))"
  , "step (_, (s,i)) = (s,s:if fewerChildren s i then forest i else i:forest s)"
  , "step (_, (s,i)) = let xs = s:i:forest s in (head xs,head (tail xs))"
  , "step (_, (s,i)) = (s,head (tailOrEmpty (s:i:forest i)))"
  , "step (_, (s,i)) = (s,case s:i:forest i of _:xs -> head xs)"
  , "step (_, (s,i)) = (s,reverse (i:s:forest s))"
  , "step (_, (s,i)) = (s,foldr Cons (forest s) (forest i))"
  , "step (_, (s,i)) = (s,foldr Cons (foldr Cons (forest s) (forest i)) (forest s))"
  , "step (_, (s,i)) = (s,foldl (flip Cons) (forest s) (forest i))"
  , "step (_, (s,i)) = (s,foldr (\\x a -> Cons (trimTree s x) a) (forest s) (forest i))"
  , "step (_, (s,i)) = (s,map (Cons s) (map forest (forest i)))"
  , "step (_, (s,i)) = (s,map (foldr Cons (forest s)) (map forest (forest i)))"
  , "step (_, (s,i)) = (s,foldr Cons (map forest (forest s)) (map forest (forest i)))"
  , "step (_, (s,i)) = (s,head (reverse (Cons s (forest i))))"
  , "step (_, (s,i)) = (s,head (tail (reverse (s:s:forest i))))"
  , "step (_, (s,i)) = (s,head (tailOrEmpty (reverse (s:s:forest i))))"
  , "step (_, (s,i)) = (s,head (tail (tail (reverse (i:s:s:forest i)))))"
  , "step (_, (s,i)) = (s,head (tail (map (extendTree i) (tail (reverse (s:i:s:forest i))))))"
  , "step (_, (s,i)) = case tail (reverse (i:s:forest i)) of x:xs -> (x,PackFix xs)"
  , "step (_, (s,i)) = case Cons s (forest i) of x:xs -> (x,PackFix xs)"
  , "step (_, (s,i)) = pick (Cons i (forest s))\npick (x:xs) = (x,PackFix xs)" ]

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

-- The last two children distinguish filtering from stopping at a split.
scanPrograms :: [(String,[Natural] -> Val)]
scanPrograms =
  [ ("step (_, (s,i)) = (s," ++ name ++ " (fewerChildren s) (forest i))", result)
  | (name,result) <-
    [ ("filter", children . filter (> 2))
    , ("takeWhile", children . takeWhile (> 2))
    , ("dropWhile", children . dropWhile (> 2))
    , ("span", split . span (> 2))
    , ("break", split . break (> 2))
    , ("any", boolean . any (> 2))
    , ("all", boolean . all (> 2)) ] ]
  where children = listV . map N
        split (xs,ys) = pairV (children xs) (children ys)
        boolean b = N (if b then 1 else 0)

predicatePrograms :: [String]
predicatePrograms = map fst scanPrograms ++
  [ "step (_, (s,i)) = (s,filter keep (forest i))\nkeep x = nonempty (forest x)"
  , "step (_, (s,i)) = (s,filter not (map (fewerChildren s) (forest i)))"
  , "step (_, (s,i)) = (s,filter not [])"
  , "step (_, (s,i)) = (s,head (filter (\\_ -> True) (s:forest i)))"
  , "step (_, (s,i)) = (s,case takeWhile (fewerChildren s) [] of [] -> s)"
  , "step (_, (s,i)) = (s,any (\\x -> all (fewerChildren s) (forest x)) (forest i))"
  , "step (_, (s,i)) = (s,all (\\x -> x) [])"
  , "step (_, (s,i)) = (s,map (filter (fewerChildren s)) (map forest (forest i)))"
  , "step (_, (s,i)) = (s,fst (span (\\x -> fewerChildren x s) (reverse (forest i))))"
  , "step (_, (s,i)) = (s,snd (break (fewerChildren s) (forest i)))"
  , "step (_, (s,i)) = (s,span (\\_ -> True) (forest i))"
  , "step (_, (s,i)) = let xs = forest i in if not (null xs) then (s,head xs) else (s,i)"
  , "step (filter,any) = (any,filter)"
  , "step (_, (s,i)) = (s,span i)\nspan x = forest x" ]

mapCallbacks :: [String]
mapCallbacks = predicatePrograms ++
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
  , guard <- [ "if nonempty xs then " ++ next ++ " else a"
             , "if null xs then a else " ++ next
             , "if length xs >= 1 then " ++ next ++ " else a"
             , "if length xs == 0 then a else " ++ next ] ]

-- Exercise both the short-circuit operand and the enclosing branches.
booleanGuards :: [String]
booleanGuards = map ("step (_, (s,i)) = let xs = forest s; ys = forest i in " ++)
  [ "(nonempty xs && fewerChildren (head xs) i,null ys || fewerChildren s (head ys))"
  , "(null xs || nonempty ys && fewerChildren s i,(null xs || nonempty ys) && fewerChildren s i)"
  , "if nonempty xs && nonempty ys then (head xs,head ys) else (s,i)"
  , "if null xs || null ys then (s,i) else (head xs,head ys)"
  , "if not (null xs || null ys) then (head xs,head ys) else (s,i)"
  , "if not (nonempty xs && nonempty ys) then (s,i) else (head xs,head ys)"
  , "if nonempty xs && nonempty (tail xs) then (s,map (\\_ -> head (tail xs)) ys) else (s,ys)"
  , "if nonempty (tailOrEmpty (reverse xs)) then (s,map (\\_ -> head (tail xs)) ys) else (s,ys)"
  , "if nonempty xs && null (tail xs) then (s,map (\\_ -> case xs of [x] -> x) ys) else (s,ys)"
  , "if null xs || nonempty (tail xs) then (s,i) else (s,case xs of [x] -> x)"
  , "if nonempty xs && nonempty (tail xs) then pick xs else (s,i)\npick (x:y:_) = (x,y)"
  , "if nonempty (tailOrEmpty xs) then let zs = tail xs in (s,head zs) else (s,i)"
  , "if nonempty (tailOrEmpty xs) && null (tail (tail xs)) then (s,case xs of [a,b] -> b) else (s,i)"
  , "if nonempty (tailOrEmpty xs) && null (tail (tail xs)) then (s,map (\\_ -> case xs of [a,b] -> b) ys) else (s,ys)"
  , "if nonempty (tailOrEmpty xs) && null (tail (tail xs)) then (s,map (pick xs) ys) else (s,ys)\npick [a,b] _ = b"
  , "if nonempty xs && nonempty ys && fewerChildren (head xs) (head ys) then (head xs,head ys) else (s,i)"
  , "if any (fewerChildren i) xs then (s,head xs) else (s,i)"
  , "if all (fewerChildren i) xs then (s,i) else (s,head xs)"
  , "if any (fewerChildren i) xs then (s,map (\\_ -> head xs) ys) else (s,ys)"
  , "if all (fewerChildren i) xs then (s,ys) else (s,map (\\_ -> head xs) ys)"
  , "if nonempty (dropWhile (fewerChildren i) xs) then (s,map (\\_ -> head xs) ys) else (s,ys)"
  , "if nonempty (tailOrEmpty (takeWhile (fewerChildren i) xs)) then (s,map (\\_ -> head (tail xs)) ys) else (s,ys)"
  , "if nonempty (tailOrEmpty (filter (fewerChildren i) xs)) then (s,map (\\_ -> head (tail xs)) ys) else (s,ys)"
  , "case takeWhile (fewerChildren i) xs of [] -> (s,i); _:_ -> (s,head xs)"
  , "(s,filter (\\x -> nonempty (forest x) && fewerChildren x i || null xs) ys)" ]

-- A preceding test discharges the single-arm match. Exercise both
-- shapes, whole-list aliases, a partial application and both loop orders.
guardedMatches :: [String]
guardedMatches = booleanGuards ++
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
