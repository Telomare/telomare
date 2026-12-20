-- Compare lexical scope and diagnostics with the seed. The seed keeps
-- names in the tree, so derive projection paths independently below.
module Main (main) where

import Control.Monad (forM, forM_, unless, when)
import Data.List (intercalate)
import qualified Data.Map as M
import qualified Data.Set as S
import Numeric.Natural (Natural)
import System.Environment (getArgs)

import qualified Backend.Arena as Arena
import Core.Term (Term, termSize)
import Core.Value
import StepChecks
import Surface.Compile (cStep)
import Surface.Parser (parseTyped, typedBody)
import Surface.Resolve (Resolved(..), resolveProgram)
import Surface.Syntax

numeric :: [String]
numeric = ["+","-","*","/","%","<","<=",">",">=","==","/="]

seed :: String -> IO ([Def], Resolved)
seed src = do
  m <- typedBody <$> either fail pure (parseTyped "Input.surface" src)
  -- Supply the builtins that typed elaboration would normally introduce.
  let pre = Module [] [DataDecl noPos "Builtin" [(x,[]) | x <- ["Unit","True","False","PackFix","Cons","Nil"]]]
                      [Def x noPos [] Nothing Nothing | x <- numeric ++
                        ["@literal","length","extendTree","trimTree","fewerChildren","forest","emptyTree","flip","foldl","foldr","map","reverse","append","concat","concatMap",
                         "firstOrLeaf","tailOrEmpty","null","nonempty","head","tail",
                         "filter","any","all","takeWhile","dropWhile","span","break","not","elem","elemBy","equalBy"]]
  pure (modDefs m,resolveProgram pre (M.singleton "Input" m) "Input")

-- Construct paths from the leaves up, independently of the resolver's stack.
paths :: Pat -> M.Map String (Pos,[Natural])
paths (PVar p n) = M.singleton n (p,[])
paths (PPair x y) = M.union (under 0 x) (under 1 y)
  where under k = M.map (\(p,path) -> (p,k:path)) . paths
paths PWild = M.empty
paths (PNat _) = M.empty
paths (PCon _ "Unit" []) = M.empty
paths (PCon _ "Nil" []) = M.empty
paths (PCon _ "Cons" [x,xs]) = paths (PPair x xs)
paths p = error ("unexpected pattern " ++ show p)

position :: Pos -> Val -> Val
position (Pos _ l c) = pairV (N (fromIntegral l)) . pairV (N (fromIntegral c))

reference :: String -> IO Val
reference src = do
  (defs,result) <- seed src
  unless (null (resErrors result)) (fail (show (resErrors result)))
  let tops = M.fromList [(defName d, defPos d) | d <- defs]
  records <- forM defs $ \def -> case def of
    Def name p clauses Nothing Nothing -> do
      let scope loc = M.map (use loc) . paths
          use loc (binder,path) q =
            let payload = position binder (listV (map N path))
            in maybe (record q 5 payload) (\r -> record q 17 (position r payload)) loc
          nodes env (EPair a b) = record noPos 6 zeroV : nodes env a ++ nodes env b
          nodes _ (EApp (EVar q "@literal") (ENat n)) = [record q 46 (listV [N n])]
          nodes env (EApp f@(EVar q "Cons") (ENat n)) =
            record noPos 11 zeroV : nodes env f ++ [record q 46 (listV [N n])]
          nodes env (EApp f x) = record noPos 11 zeroV : nodes env f ++ nodes env x
          nodes env (ELam q (a:as) body') =
            record q 23 (listV [N (fromIntegral (1 + length as))]) :
            nodes (M.union (scope (Just q) (foldl PPair a as)) env) body'
          nodes env (EIf q c a b) = record q 16 zeroV : nodes env c ++ nodes env a ++ nodes env b
          nodes env (ECase q x arms) =
            record q 20 (listV [N (fromIntegral (length arms))]) : nodes env x ++
            concat [nodes (scope (Just q) a `M.union` env) b | (a,b) <- arms]
          nodes env (ELet q ds x) =
            let local d site = record site 22 (position (defPos d) zeroV)
                inner = M.union (M.fromList [(defName d,local d) | d <- ds]) env
                rhs (Def _ _ [Clause _ [] e] Nothing Nothing) = nodes inner e
                rhs d = error ("unexpected local definition " ++ show d)
            in record q 21 (listV [N (fromIntegral (length ds))]) : concatMap rhs ds ++ nodes inner x
          nodes _ (EVar q "Unit") = [record q 7 zeroV]
          nodes env (EVar q x)
            | Just local <- M.lookup x env = [local q]
            | x == name && S.member p (resRecursive result) = [record q 8 zeroV]
            | Just decl <- M.lookup x tops = [record q 12 (position decl (text x))]
            | x == "fst" = [record q 9 (listV [N 0])]
            | x == "snd" = [record q 9 (listV [N 1])]
            | x == "extendTree" = [record q 10 zeroV]
            | x == "trimTree" = [record q 24 zeroV]
            | x == "fewerChildren" = [record q 13 zeroV]
            | x == "flip" = [record q 25 zeroV]
            | x == "foldl" = [record q 26 zeroV]
            | x == "foldr" = [record q 32 zeroV]
            | x == "map" = [record q 30 zeroV]
            | x == "reverse" = [record q 31 zeroV]
            | x == "firstOrLeaf" = [record q 27 (listV [N 0])]
            | x == "tailOrEmpty" = [record q 27 (listV [N 1])]
            | x == "null" = [record q 28 (listV [N 0])]
            | x == "nonempty" = [record q 28 (listV [N 1])]
            | x == "head" = [record q 29 (listV [N 0])]
            | x == "tail" = [record q 29 (listV [N 1])]
            | x == "forest" = [record q 18 zeroV]
            | x == "PackFix" = [record q 19 zeroV]
            | x == "Cons" = [record q 33 zeroV]
            | x == "Nil" = [record q 34 zeroV]
            | x == "append" = [record q 35 zeroV]
            | x == "concat" = [record q 36 zeroV]
            | x == "concatMap" = [record q 37 zeroV]
            | x == "filter" = [record q 38 zeroV]
            | x == "any" = [record q 39 zeroV]
            | x == "all" = [record q 40 zeroV]
            | x == "takeWhile" = [record q 41 zeroV]
            | x == "dropWhile" = [record q 42 zeroV]
            | x == "span" = [record q 43 zeroV]
            | x == "break" = [record q 44 zeroV]
            | x `elem` numeric = [record q 47 (text x)]
            | x == "length" = [record q 48 zeroV]
            | x == "elem" = [record q 49 zeroV]
            | x == "elemBy" = [record q 50 zeroV]
            | x == "equalBy" = [record q 51 zeroV]
            | x == "not" = [record q 45 zeroV]
            | x == "True" = [record q 14 (listV [N 1])]
            | x == "False" = [record q 14 (listV [N 0])]
            | x == "emptyTree" = [record q 15 zeroV]
          nodes _ e = error ("unexpected expression " ++ show e)
          params [] = M.empty
          params (pat:rest) = scope Nothing (foldl PPair pat rest)
          plain PWild = True
          plain (PVar _ _) = True
          plain _ = False
          rows = case clauses of
            [Clause _ ps e] -> nodes (params ps) e
            Clause _ ps _ : _ ->
              let col = length (takeWhile plain ps)
                  path = [N (fromIntegral col) | length ps == 2]
                  subject = record p 5 (position p (listV path))
                  row (Clause _ args e) =
                    nodes (M.union (scope (Just p) (args !! col)) (params args)) e
              in record p 20 (listV [N (fromIntegral (length clauses))]) : subject : concatMap row clauses
            [] -> error "missing clauses"
      pure (record p 0 (pairV (N (fromIntegral (defArity def))) (text name)) : rows)
    _ -> fail ("unexpected definition " ++ show def)
  pure (listV (concat records))

valid :: [String]
valid =
  [ "step (_, (s, i)) = (i, s)"
  , "step [x,(a,b),y:ys] = ([x,a,y],Cons b ys)"
  , "step x = case x of [[a],b] -> (a,b); _ -> ([],Nil)"
  , "step (firstOrLeaf,tailOrEmpty) = (tailOrEmpty,firstOrLeaf)"
  , "step (null,nonempty) = (nonempty,null)"
  , flippedFold 12
  , "step (flip,foldl) = (foldl,flip)"
  , "step (trimTree,x) = (trimTree,x)"
  , "step x = x"
  , "step x = case x of [] -> x; x:xs -> (x,xs)"
  , "step x = case x of x:_ -> x; [] -> x"
  , "step x = (case x of a:b:xs -> b; _ -> x,x)"
  , "step x = let y = x in (x,y)"
  , "step x = let y = x; x = () in (y,x)"
  , "step x = (let fst = x in fst,fst x)"
  , "step x = let y = x in (let y = x in y,y)"
  , "step x = let x = y; y = x in x"
  , "step x = let y = x in case x of y:ys -> let z = y in z; [] -> y"
  , "step x = (\\x -> x) x"
  , "step x = (\\(a,b) c d -> (d,b,c,x,a)) x x x"
  , "step x = let y = x in (\\x -> (\\z -> (x,y,z)) y) x"
  , "step x = case x of y:ys -> (\\y -> (y,ys)) x; [] -> x"
  , "step x = (\\fst -> fst) (fst x)"
  , "step x = case x of\n  [] -> x\n  y:ys -> case ys of\n    [] -> y\n    x:_ -> (x,y)"
  , "step x = pick x (wrap x); pick (x,_) y = (y,x); wrap y = (y,())"
  , "step x = f x; f (f,y) = (y,f)"
  , "step x = fst x; fst x = x"
  , "a x = b x; b x = a x; step x = a x"
  , "step ((),_,x,_) = ((),x)"
  , "step _ = ()"
  , "step (step,x) = (step,x)"
  , "swap x = (swap,x)"
  , "step x = (fst,snd)"
  , "fst (snd,x) = (fst,snd)"
  , "step x = extendTree (fst (snd x)) (snd (snd x))"
  , "step (extendTree,x) = extendTree x"
  , "step (fewerChildren,x) = if fewerChildren then True else False"
  , "step x = if fewerChildren x then x else emptyTree; fewerChildren x = True"
  , "extendTree x = extendTree x x"
  , "step x = " ++ unwords (replicate 128 "x")
  , "step ((a,aa),(a',_a)) = ((aa,a'),(_a,a))"
  , "-- names\nstep (_,\n (σ,ι)) = (ι,σ)"
  , "step x = " ++ concat (replicate 128 "(x,") ++ "x" ++ replicate 128 ')'
  , "step (" ++ intercalate "," (replicate 127 "_" ++ ["x"]) ++ ") = x"
  ] ++ [ "step ((ns,ni),(s,i)) = (" ++ x ++ "," ++ y ++ ")"
       | x <- names, y <- names ]
  where names = ["ns","ni","s","i"]

-- For a duplicate, retain both the offending position and the first binder.
invalid :: [(String,Pos,String,Maybe Pos)]
invalid =
  [ ("step (x,(y,x)) = z",p 1 12,"x",Just (p 1 7))
  , ("step (x,x,z,z) = y",p 1 9,"x",Just (p 1 7))
  , ("step x = f x\nf a a = a",p 2 5,"a",Just (p 2 3))
  , ("step (x,(z,\n  x)) = y",p 2 3,"x",Just (p 1 7))
  , ("step (_x,_x) = _x",p 1 10,"_x",Just (p 1 7))
  , ("step (_,_) = _",p 1 14,"_",Nothing)
  , ("step (_,x) = (x,a)",p 1 17,"a",Nothing)
  , ("step x = (y,z)",p 1 11,"y",Nothing)
  , ("step x = f x\nf y = x",p 2 7,"x",Nothing)
  , ("f x (x:_) = x; f _ [] = ()",p 1 6,"x",Just (p 1 3))
  , ("f x [] = x; f _ (_:_) = x",p 1 25,"x",Nothing)
  , ("step x = x\nf y = z",p 2 7,"z",Nothing)
  , ("step x = extendTree y x",p 1 21,"y",Nothing)
  , ("step x = if True then x else y",p 1 30,"y",Nothing)
  , ("step x = if a then b else c",p 1 13,"a",Nothing)
  , ("step x = case x of y:y -> y",p 1 22,"y",Just (p 1 20))
  , ("step x = case x of y:_ -> y; [] -> y",p 1 36,"y",Nothing)
  , ("step x = let y = z in x",p 1 18,"z",Nothing)
  , ("step x = (let y = x in y,y)",p 1 26,"y",Nothing)
  , ("step x = (\\a a -> a) x x",p 1 14,"a",Just (p 1 12))
  , ("step x = (\\a -> a) a",p 1 20,"a",Nothing)
  , ("step x = M.x",p 1 10,"M.x",Nothing)
  , ("step x = (x,\n   ι)",p 2 4,"ι",Nothing)
  ]
  where p = Pos "Input.surface"

-- Three pattern nodes and three expression nodes share a single budget.
checkBudget :: IO ()
checkBudget = do
  client <- loadClient "self-host/Resolve.surface"
      [ "import Resolve", "import Syntax", "import Tokens"
      , "step (_,(_,i)) ="
      , "  let p = Pos 1 1"
      , "      x = PackFix (PVar p \"x\")"
      , "      pat = PackFix (PPair p x (PackFix PWild))"
      , "      ref = PackFix (EVar p \"x\")"
      , "      body = PackFix (EPair ref ref)"
      , "      result = case resolve (forest i) [Definition p \"step\" 1 pat body] of"
      , "        Left Exhausted -> 4"
      , "        Left _ -> 2"
      , "        Right _ -> 0"
      , "  in (0,(result,0))" ]
  forM_ [0..7] $ \n -> verify client ("budget " ++ show n) (N n) (if n < 6 then 4 else 0) zeroV

-- Compare a wide pattern used once with one that returns every binding.
probeArena :: Term -> IO ()
probeArena term = do
  (program,forecast) <- either (fail . show) pure (Arena.prepareForecast term)
  session <- Arena.open Arena.defaultLimits program >>= either (fail . show) pure
  let measure label src = do
        let input = request src
            count = Arena.dispatchInstructions (forecast zeroV input)
        expected <- reference src
        result <- Arena.advanceVal session input
        case result of
          Left refusal -> putStrLn (label ++ " hit " ++ show refusal)
          Right (output,step) -> do
            unless (Arena.statePairs step == 0 && output == pairV zeroV expected) $
              fail (label ++ " disagrees with reference paths")
            putStrLn (label ++ " matched at " ++ show count ++ " forecast instructions")
  measure "swap" "step (_, (s, i)) = (i, s)"
  forM_ [8,16,32,64,128 :: Int] $ \n -> do
    let tuple = "(" ++ intercalate "," ["x" ++ show i | i <- [1..n]] ++ ")"
        prefix = "step " ++ tuple ++ " = "
    measure (show n ++ " binders, one use") (prefix ++ "x1")
    measure (show n ++ " binders, all used") (prefix ++ tuple)

main :: IO ()
main = do
  compiled <- loadStep "self-host/ResolveMain.surface"
  examples <- exampleSources
  let check = verify compiled
      programs = map snd examples ++ naturalPrograms ++ guardedMatches ++ staticCallbacks ++ foldCallbacks ++ mapCallbacks ++
                 consPrograms ++ rightFolds ++ reversePrograms ++ valid ++ shadowedProjections ++ projectedTails ++ guardedTails
  forM_ programs $ \src -> reference src >>= check src (request src) 0
  forM_ invalid $ \(src,p,name,previous) -> do
    (_,result) <- seed src
    let (reason,k,payload) = case previous of
          Just q -> (name ++ " is bound twice in one pattern",13,position q (text name))
          Nothing -> ("unbound name " ++ name,14,text name)
    case resErrors result of
      e:_ | e == show p ++ ": " ++ reason -> pure ()
      es -> fail ("unexpected seed diagnostics " ++ show es)
    check src (request src) 2 (listV [record p k payload])
  -- An earlier pass takes precedence even when the pattern repeats a name.
  check "invalid request" (request "'\xd800") 1 zeroV
  check "missing body" (request "step (x,x) =") 2 (listV [record (Pos "" 1 13) 8 (listV [N 8])])
  check "unsupported" (request "step \"a\" = x") 3 (listV [record (Pos "" 1 6) 0 (listV [N 3,N 97])])
  checkBudget
  putStrLn ("Matched " ++ show (length programs) ++ " resolved trees and " ++ show (length invalid)
            ++ " name errors. Core tree size " ++ show (termSize (cStep compiled)))
  args <- getArgs
  when ("--arena" `elem` args) (probeArena (cStep compiled))
