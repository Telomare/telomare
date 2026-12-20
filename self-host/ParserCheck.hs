-- Compare the actual source-to-tree step with the typed bootstrap parser.
module Main (main) where

import Control.Monad (forM_)
import Data.List (intercalate, isPrefixOf, sortOn)
import Numeric.Natural (Natural)

import Core.Term (termSize)
import Core.Value
import Surface.Compile (cStep)
import Surface.Parser (parseTyped, typedBody)
import Surface.Syntax
import StepChecks

-- The seed has no positions on pairs, wildcards or natural patterns.
patternNodes :: Pat -> [Val]
patternNodes (PVar p name) = [record p 1 (text name)]
patternNodes PWild = [record noPos 2 zeroV]
patternNodes (PNat n) = [record noPos 17 (listV [N n])]
patternNodes (PPair x y) = record noPos 3 zeroV : patternNodes x ++ patternNodes y
patternNodes (PCon p "Unit" []) = [record p 4 zeroV]
patternNodes (PCon p "Nil" []) = [record p 10 zeroV]
patternNodes (PCon p "Cons" [x,xs]) = record p 11 zeroV : patternNodes x ++ patternNodes xs
patternNodes other = error ("unexpected seed pattern " ++ show other)

exprNodes :: Expr -> [Val]
exprNodes (EVar p "Unit") = [record p 7 zeroV]
exprNodes (EVar p name) = [record p 5 (text name)]
exprNodes (EApp (EVar p "@literal") (ENat n)) = [record p 16 (listV [N n])]
-- The seed attaches the quote position to Cons, leaving the character unlocated.
exprNodes (EApp f@(EVar p "Cons") (ENat n)) = record noPos 8 zeroV : exprNodes f ++ [record p 16 (listV [N n])]
exprNodes (EApp f x) = record noPos 8 zeroV : exprNodes f ++ exprNodes x
exprNodes (ELam p (pat:pats) body) = record p 15 (listV [N (fromIntegral (1 + length pats))]) :
  patternNodes (foldl PPair pat pats) ++ exprNodes body
exprNodes (EPair x y) = record noPos 6 zeroV : exprNodes x ++ exprNodes y
exprNodes (EIf p c a b) = record p 9 zeroV : exprNodes c ++ exprNodes a ++ exprNodes b
exprNodes (ECase p x arms) = record p 12 (listV [N (fromIntegral (length arms))]) :
  exprNodes x ++ concat [patternNodes pat ++ exprNodes body | (pat,body) <- arms]
exprNodes (ELet p defs body) = record p 13 (listV [N (fromIntegral (length defs))]) :
  concatMap local defs ++ exprNodes body
  where
    local (Def name q [Clause _ [] x] Nothing Nothing) = record q 14 (text name) : exprNodes x
    local d = error ("unexpected local definition " ++ show d)
exprNodes other = error ("unexpected seed expression " ++ show other)

reference :: String -> IO Val
reference src = do
  m <- either fail pure (parseTyped "Input.surface" src)
  -- The seed groups equations by name. The bootstrap groups them in
  -- resolution, so compare the parser's rows in source order.
  let rows = [(defName d,c) | d <- modDefs (typedBody m), c <- defClauses d]
      clause name (Clause p (pat:pats) body) =
        record p 0 (pairV (N (fromIntegral (1 + length pats))) (text name)) :
        patternNodes (foldl PPair pat pats) ++ exprNodes body
      clause name (Clause p [] body) = record p 0 (pairV zeroV (text name)) : exprNodes body
  pure (listV (concatMap (uncurry clause) (sortOn (clPos . snd) rows)))

valid :: [String]
valid =
  [ "step (_, (s, i)) = (i, s)"
  , "f x 1 (2,y) = [x,y]"
  , "step ((ns,ni),(s,i)) = ((i,ns),(s,ni))"
  , ";; swap (first,second) = (second,first);;"
  , "-- input\nstep (_,\n  (σ,ι)) = {- output -}\n  (ι,σ)"
  , "step ((),x,_) = (M.foo,x,())"
  , "step ((x)) = (((x)))"
  , "step x = f x"
  , "step x = case x of [] -> x; y:ys -> ys"
  , "step x = case x of a:b:rest -> b; _ -> x"
  , "step x = [x,[],x:xs,[x,x],(x,x),if x then x else y]"
  , "step [x,(a,b),y:ys] = f [a,b] [x] Nil"
  , "step x = case x of [[a],b] -> (a,b); _ -> ([],[])"
  , "step x = [" ++ intercalate "," (replicate 128 "x") ++ "]"
  , "step x = " ++ concat (replicate 128 "x:") ++ "xs"
  , "step x = (f x:y:z,g (a:b) (x:y:ys))"
  , "step x = a:b:c && d || e && f:g || h"
  , "step x = if a || b && c then f x && g y else d || e"
  , "step x = a && let y = b || c in y && d"
  , "step x = a || if b then c && d else e || f"
  , "step x = " ++ intercalate " && " (replicate 128 "x")
  , "step x = let ys = x:y:zs in x:ys"
  , "step x = x:case xs of [] -> ys; y:zs -> y:zs"
  , "step x = case x of ((a,b):_) -> a; [] -> b"
  , "step x = case x of\n  [] -> x\n  _:xs -> case xs of\n    [] -> x\n    y:_ -> y"
  , "step x = (case x of [] -> (); (y:ys) -> y, x)"
  , "step x = f x case x of [] -> if True then x else (); y:ys -> ys"
  , "sum [] = emptyTree\nsum (x:xs) = extendTree x (sum xs)"
  , "step x = if if x then True else False then x else emptyTree"
  , "step x = (if x then if y then x else y else z,if a then b else if c then d else e)"
  , "step x = f x if a then b else c d"
  , "step x = let y = x in y"
  , "step x = let a = b; b = x; in (a,b)"
  , "step x = (let y = let z = x in z in y,x)"
  , "step x = if a then let y = x in y else let y = z in if b then x else y"
  , "step x = f x let y = x in g y x"
  , "step x = (\\(a,b) -> (b,a)) x"
  , "step x = f x \\y (a,b) () -> if y then a else b"
  , "step x = (\\y -> \\z -> (y,z),x)"
  , "step x = let f = \\a b c -> (c,b,a) in f x x x"
  , "step x = (\\(y:_) -> case y of [] -> x; z:_ -> z) x"
  , "step x = " ++ concat (replicate 32 "\\y -> ") ++ "x"
  , "step x = let y = case x of [] -> x; a:_ -> a in y"
  , "step x = " ++ concat (replicate 32 "let y = x in ") ++ "y"
  , "step x = f (if x then a else b) c"
  , "step x = " ++ concat (replicate 32 "if True then x else ") ++ "x"
  , "step x = x\nother y = y"
  , "triple (x,y) z () = (x,y,z);; step x = triple x x ();"
  , "h a b c = a; step x = h x () x"
  , "step x = first (second x) x\nfirst a _ = a\nsecond (_,b) = b"
  , "step x = (f x,x)"
  , "step x = f (g x) ((),(x,y))"
  , "step x = (f x) (g x y) ()"
  , "step x = ((fst x, snd x),f(g(x)))"
  , "step x = f {- comment -}\n  (g x) y"
  , "step x = " ++ unwords (replicate 128 "x")
  -- Resolution and type checking are later passes.
  , "step (x,x) = missing"
  ] ++ [ "step " ++ pat ++ " = " ++ body
       | pat <- ["x","_","()","(a,b,c)","((a,b),c)","(a,(b,c))"]
       , body <- ["x","()","(a,b,c)","((a,b),c)","(a,(b,c))"] ]

-- Check status, the expected construct, and the actual token where parsing stopped.
errors :: [(String,Natural,Int,Int,Natural,[Natural])]
errors =
  [ ("",2,1,1,5,[8])
  , ("step x",2,1,7,7,[8])
  , ("step x =",2,1,9,8,[8])
  , ("step (x,) = x",2,1,9,6,[6,41])
  , ("step (x,y = y",2,1,11,9,[4,61])
  , ("step x = (x,y",2,1,14,9,[8])
  , ("step x = (x,\n  )",2,2,3,8,[6,41])
  , ("step M.x = x",2,1,6,12,[])
  , ("step x = x)",2,1,11,11,[6,41])
  , ("step x = {-",2,1,10,1,[])
  , ("one x = x\nstep x =",2,2,9,8,[8])
  , ("step x = f (x,)",2,1,15,8,[6,41])
  , ("step x = :x",2,1,10,8,[4,58])
  , ("step x = x:",2,1,12,8,[8])
  , ("step x = && x",2,1,10,8,[4,38,38])
  , ("step x = x ||",2,1,14,8,[8])
  , ("step x = x && || y",2,1,15,8,[4,124,124])
  , ("step x = (x:,x)",2,1,13,8,[6,44])
  , ("step x = [x,]",2,1,13,8,[6,93])
  , ("step x = [x)",2,1,12,9,[6,41])
  , ("step x = [x",2,1,12,9,[8])
  , ("step x = [,x]",2,1,11,8,[6,44])
  , ("step [x,] = x",2,1,9,6,[6,93])
  , ("step x = f (x",2,1,14,9,[8])
  , ("step x = x div x",3,1,12,0,[0,100,105,118])
  , ("step x = (x mod x,x)",3,1,13,0,[0,109,111,100])
  , ("step x = if x",2,1,14,29,[8])
  , ("step x = if x then x",2,1,21,30,[8])
  , ("step x = if then x else x",2,1,13,8,[5,116,104,101,110])
  , ("step x = if x then else y",2,1,20,8,[5,101,108,115,101])
  , ("step x = if x then x else",2,1,26,8,[8])
  , ("step x = f if x then x else x",2,1,12,10,[5,105,102])
  , ("step x = (f x) if x then x else x",2,1,16,10,[5,105,102])
  , ("step x = Just x",3,1,10,0,[1,74,117,115,116])
  , ("step \"a\" = x",3,1,6,0,[3,97])
  , ("step x = case x",2,1,16,33,[8])
  , ("step x = case x of",2,1,19,4,[8])
  , ("step x = case x of [] ->",2,1,25,8,[8])
  , ("step x = case x of x:xs x",2,1,25,34,[0,120])
  , ("step x = case x of x: -> x",2,1,23,6,[4,45,62])
  , ("step x = let",2,1,13,4,[8])
  , ("step x = let y = x",2,1,19,40,[8])
  , ("step x = let y = in y",2,1,18,8,[8])
  , ("step x = let y = x in",2,1,22,8,[8])
  , ("step x = let M.y = x in x",2,1,14,12,[])
  , ("step x = let f a = a in f x",3,1,16,0,[0,97])
  , ("step x = let y :: Nat; y = x in y",3,1,16,0,[4,58,58])
  , ("step x = \\x",2,1,12,34,[8])
  , ("step x = \\x ->",2,1,15,8,[8])
  , ("step x = \\M.x -> x",2,1,11,12,[])
  , ("step x = \\x = x",2,1,13,34,[4,61])
  , ("step x = \\x (a,) -> x",2,1,16,6,[6,41])
  ]

main :: IO ()
main = do
  compiled <- loadStep "self-host/Parse.surface"
  examples <- exampleSources
  let check = verify compiled
      deep = "step x = " ++ concat (replicate 128 "(x,") ++ "x" ++ replicate 128 ')'
      wide = "step (" ++ intercalate "," (replicate 128 "_") ++ ") = ()"
      programs = map snd examples ++ naturalPrograms ++ guardedMatches ++ staticCallbacks ++ foldCallbacks ++ mapCallbacks ++
                 consPrograms ++ rightFolds ++ reversePrograms ++ deep:wide:valid
  forM_ programs $ \src -> reference src >>= check src (request src) 0
  forM_ errors $ \(src,status,l,c,k,payload) -> do
    -- The seed also accepts the empty module. This entry needs one definition.
    case parseTyped "Input.surface" src of
      Right _ | null src || status == 3 -> pure ()
      Left e | status == 2 && (show (Pos "Input.surface" l c) ++ ":") `isPrefixOf` e -> pure ()
      Left e -> fail ("unexpected seed diagnostic for " ++ show src ++ " " ++ e)
      Right _ -> fail ("unexpected seed acceptance of " ++ show src)
    check src (request src) status (listV [record (Pos "" l c) k (listV (map N payload))])
  forM_ [zeroV, pairV (N 2) (text "step x = x"), request "'\xd800",
         pairV (N 1) (listV [N 39,pairV (N 1) (N 96)])] $ \input ->
    check "invalid request" input 1 zeroV
  putStrLn ("Matched " ++ show (length programs) ++ " syntax trees and checked " ++
            show (length errors) ++ " diagnostics. Core tree size " ++ show (termSize (cStep compiled)))
