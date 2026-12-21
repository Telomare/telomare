-- Compare the actual source-to-tree step with the typed bootstrap parser.
module Main (main) where

import Control.Monad (forM_, unless)
import System.Directory (listDirectory)
import System.FilePath ((</>), takeExtension)
import System.Environment (getArgs)
import Data.Maybe (maybeToList)
import qualified Surface.Lexer as L
import Data.List (intercalate, isPrefixOf, sortOn)
import Numeric.Natural (Natural)

import Core.Term (termSize)
import Core.Value
import Surface.Compile (cStep)
import Surface.Parser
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
patternNodes (PCon p n args) = record p 18 (pairV (count args) (text n)) : concatMap patternNodes args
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
exprNodes (EAnn p x t) = record p 19 zeroV : exprNodes x ++ domainNodes t
exprNodes (ELet p defs body) = record p 13 (listV [count rows]) : concat rows ++ exprNodes body
  where
    rows = concatMap local defs
    local d = [signature (defName d) ts | ts <- maybeToList (defSig d)] ++
      map (header (defName d)) (maybeToList (defHeader d)) ++
      [case pats of
         [] -> record q 14 (text (defName d)) : exprNodes x
         _ -> clause (defName d,c)
      | c@(Clause q pats x) <- defClauses d]
exprNodes other = error ("unexpected seed expression " ++ show other)

count :: [a] -> Val
count = N . fromIntegral . length

domainNodes :: Expr -> [Val]
domainNodes (EVar p n) = [record p 21 (text n)]
domainNodes (EPair a b) = record noPos 22 zeroV : domainNodes a ++ domainNodes b
domainNodes (EApp (EApp (EVar _ "@arrow") a) b) = record noPos 24 zeroV : domainNodes a ++ domainNodes b
domainNodes (EApp a b) = record noPos 23 zeroV : domainNodes a ++ domainNodes b
domainNodes other = error ("unexpected domain " ++ show other)

packed :: [Pat] -> [Val]
packed [] = []
packed (x:xs) = patternNodes (foldl PPair x xs)

clause :: (String,Clause) -> [Val]
clause (n,Clause p ps x) = record p 0 (pairV (count ps) (text n)) : packed ps ++ exprNodes x

signature :: String -> [Expr] -> [Val]
signature n ts = record noPos 25 (pairV (count ts) (text n)) : concatMap domainNodes ts

header :: String -> Header -> [Val]
header n (Header p ps pre post dec) =
  record p 26 (pairV (count ps) (pairV (count cs) (text n))) :
  packed ps ++ concat [record noPos 27 (listV [N tag]) : exprNodes e | (tag,e) <- cs]
  where cs = [(k,x) | (k,Just x) <- zip [0..] [pre,post,dec]]

word :: String -> Val
word = record noPos 29 . text

relation :: Relation Expr -> [Val]
relation (Equal a b) = record noPos 38 zeroV : exprNodes a ++ exprNodes b
relation (Distinct a b) = record noPos 39 zeroV : exprNodes a ++ exprNodes b

equation :: Equation -> (Pos,[Val])
equation (Equation p name xs cs result) =
  (p,record p 37 (pairV (count xs) (pairV (count cs) (text name))) :
     map word xs ++ concatMap relation cs ++ relation result)

reference :: String -> IO Val
reference src = do
  m <- either fail pure (parseTyped "Input.surface" src)
  ts <- either fail pure (L.lexSource "Input.surface" src)
  -- The seed groups clauses by name and drops the signature locations.
  -- Restore the item order using tokens, independently of the new parser.
  let positions t = [p | L.Token p u <- ts,t == u]
      sigPos n = head [p | (L.Token p t,L.Token _ (L.TOp "::")) <- zip ts (drop 1 ts),
                         t == L.TVar n || t == L.TCon n]
      ordered = concatMap snd . sortOn fst
      decl d | "@law." `isPrefixOf` defName d =
                 [(p,record p 36 (pairV (count xs) (text (drop 5 (defName d)))) :
                      map word xs ++ exprNodes x)
                 | Clause p ps x <- defClauses d,let xs = [v | PVar _ v <- ps]]
             | otherwise =
                 [(clPos c,clause (n,c)) | c <- defClauses d] ++
                 [(hdPos h,header n h) | h <- maybeToList (defHeader d)] ++
                 [(sigPos n,signature n types) | types <- maybeToList (defSig d)]
             where n = defName d
      branch (name,types) = record noPos 32 (pairV (count types) (text name)) : concatMap domainNodes types
      alg ((_,vs),DataDecl p n cs) =
        (p,record p 31 (pairV (count vs) (pairV (count cs) (text n))) : map word vs ++ concatMap branch cs)
      iface (InterfaceDecl p n v parents methods laws) =
        let members = [(q,record q 41 (pairV (count args) (text name)) : concatMap domainNodes args)
                      | (q,name,args) <- methods] ++ map equation laws
        in (p,record p 40 (pairV (count parents) (pairV (count members) (text n))) :
              word v : map word parents ++ ordered members)
      impl (Implementation p n [] key t fields) =
        [(p,record p 42 (pairV (count fields) (text n)) : word key : domainNodes t ++ concatMap clause fields)]
      impl (Implementation p n args key t fields) =
        let start = sigPos n
            q = last [site | site <- positions (L.TCon key),start < site,site < p]
        in [(start,signature n (map snd args ++ [EApp (EVar q key) t])),
            (p,record p 43 (pairV (count args) (pairV (count fields) (text n))) :
                map (word . fst) args ++ concatMap clause fields)]
      body = typedBody m
      rows = [(p,[record p 28 (text n)]) | (p,n) <- modImports body] ++
             [(head (positions (L.TVar "export")),record noPos 30 (listV [count names]) :
               [record p 29 (text n) | (p,n) <- names]) | names <- maybeToList (exports m)] ++
             map alg (zip (parameters m) (modData body)) ++
             [(p,record p 33 (text n) : domainNodes t) | (p,n,t) <- wireAliases m] ++
             [(p,[record p 34 (text n)]) | (p,n) <- layerRequests m] ++
             concatMap decl (modDefs body) ++ map equation (equations m) ++
             map iface (interfaces m) ++ concatMap impl (implementations m)
  pure (listV (ordered rows))

valid :: [String]
valid =
  [ "", "step x = x div x", "step x = (x mod x,x)", "step x = a `f` b * c"
  , "step x = Just x", "step \"a\" = x", "step x = let f a = a in f x"
  , "step x = let y :: Nat; y = x in y", "step x = case x of Just (Left z) -> z; _ -> 0"
  , "step x = (f x :: List (Nat, Nat))"
  , "export (F,constructor F); data F a = F a; import M; wire Input = F Nat"
  , "f x requires x > 0 ensures (\\y -> y <= x) decreasing x; f n = n"
  , "step (_, (s, i)) = (i, s)"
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
  [ ("step x",2,1,7,7,[8])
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
  , ("step x = if x",2,1,14,29,[8])
  , ("step x = if x then x",2,1,21,30,[8])
  , ("step x = if then x else x",2,1,13,8,[5,116,104,101,110])
  , ("step x = if x then else y",2,1,20,8,[5,101,108,115,101])
  , ("step x = if x then x else",2,1,26,8,[8])
  , ("step x = f if x then x else x",2,1,12,10,[5,105,102])
  , ("step x = (f x) if x then x else x",2,1,16,10,[5,105,102])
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
  , ("step x = \\x",2,1,12,34,[8])
  , ("step x = \\x ->",2,1,15,8,[8])
  , ("step x = \\M.x -> x",2,1,11,12,[])
  , ("step x = \\x = x",2,1,13,34,[4,61])
  , ("step x = \\x (a,) -> x",2,1,16,6,[6,41])
  ]

main :: IO ()
main = do
  compiled <- loadStep "self-host/Parse.surface"
  options <- getArgs
  examples <- exampleSources
  let check = verify compiled
      deep = "step x = " ++ concat (replicate 128 "(x,") ++ "x" ++ replicate 128 ')'
      wide = "step (" ++ intercalate "," (replicate 128 "_") ++ ") = ()"
      programs = map snd examples ++ naturalPrograms ++ guardedMatches ++ staticCallbacks ++ foldCallbacks ++ mapCallbacks ++
                 consPrograms ++ rightFolds ++ reversePrograms ++ deep:wide:valid
  unless (null options) $ do
    corpus <- concat <$> mapM (\dir -> map (dir </>) . filter ((== ".surface") . takeExtension)
                                         <$> listDirectory dir) ["self-host","lib"]
    let files = if "--modules" `elem` options then corpus else options
    forM_ files $ \file -> do
      src <- readFile file
      expected <- fromListV <$> reference src
      actual <- runBoth compiled file (request src)
      let got = fromListV (sndV actual)
          mismatch = dropWhile (uncurry (==)) (zip expected got)
      unless (isZero (fstV actual) && expected == got) $
        fail (file ++ " status " ++ show (fstV actual) ++ ", lengths " ++
              show (length expected,length got) ++ ", first difference " ++ show (take 1 mismatch))
    putStrLn ("Matched " ++ show (length files) ++ " complete modules")
  forM_ programs $ \src -> reference src >>= check src (request src) 0
  forM_ errors $ \(src,status,l,c,k,payload) -> do
    case parseTyped "Input.surface" src of
      Left e | status == 2 && (show (Pos "Input.surface" l c) ++ ":") `isPrefixOf` e -> pure ()
      Left e -> fail ("unexpected seed diagnostic for " ++ show src ++ " " ++ e)
      Right _ -> fail ("unexpected seed acceptance of " ++ show src)
    check src (request src) status (listV [record (Pos "" l c) k (listV (map N payload))])
  forM_ [zeroV, pairV (N 2) (text "step x = x"), request "'\xd800",
         pairV (N 1) (listV [N 39,pairV (N 1) (N 96)])] $ \input ->
    check "invalid request" input 1 zeroV
  putStrLn ("Matched " ++ show (length programs) ++ " syntax trees and checked " ++
            show (length errors) ++ " diagnostics. Core tree size " ++ show (termSize (cStep compiled)))
