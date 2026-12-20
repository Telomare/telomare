-- Probe safety in a traversal and the boundary facts available at entry.
-- These artificial proof hosts cannot authorize code generation or prove
-- termination. Run the interpreter only on the original programs.
module Main (main) where

import Control.Monad (forM, forM_, replicateM, unless, when)
import Data.Either (isLeft)
import qualified Data.IntMap as IM
import Data.List (transpose)
import qualified Data.Map as M
import Text.Printf (printf)
import Core.Value
import Surface.Compile (Loaded(..), fromSources)
import Surface.Elab (elaborate)
import Surface.Interp (interp)
import Surface.IR
import Surface.Parser (parseTyped)
import Surface.Prove (prove)

cases :: [(String,Bool,String)]
cases =
  [ ("compare", True, mapped "a < b" "assert (\\x -> x < b) a")
  , ("arithmetic", True, mapped "a < b" "assert (\\x -> x <= b) (a+1)")
  , ("projection", True, mapped "isPair (firstOrLeaf (forest i))"
      "assert isPair (firstOrLeaf (forest i))")
  , ("alias", True, "let xs = forest i in if nonempty xs then (s,foldl (\\_ _ -> head xs) s xs) else (s,i)")
  , ("singleton", True, "let xs = [s] in (s,map (\\_ -> case xs of [x] -> x) (forest i))")
  , ("no visits", True, mapped "null (forest s)" "assert (\\x -> x < b) a")
  , ("positive", True, "(s,foldl (\\x _ -> 1 + assert (\\y -> y > 0) x) 1 (forest s))")
  , ("weak guard", False, mapped "a <= b" "assert (\\x -> x < b) a")
  , ("increment", False, "if a < b then (s,foldl (\\x _ -> 1 + assert (\\y -> y < b) x) a (forest s)) else (s,a)")
  , ("reset", False, "if isPair (firstOrLeaf (forest i)) then (s,foldl (\\x _ -> assert isPair (firstOrLeaf (forest x))) i (forest s)) else (s,i)")
  ]
  where
    mapped guard expr = "if " ++ guard ++ " then (s,map (\\_ -> " ++ expr ++ ") (forest s)) else (s,[])"

program :: String -> Either String Program
program body = do
  m <- parseTyped "Probe.surface" ("step ((a,b),(s,i)) = " ++ body ++ "\n")
  (l,_) <- fromSources (M.singleton "Probe" m) "Probe"
  fst <$> elaborate (ldPrelude l) (ldModules l) (ldMain l)

calls :: Block -> [(Int,[Atom])]
calls (Block ss _) = concatMap visit ss
  where
    visit (SLet _ (RCall i as _ _)) = [(i,as)]
    visit (SLet _ (RIf _ a b)) = calls a ++ calls b
    visit (SOblig _ b) = calls b
    visit (SAssume b) = calls b
    visit _ = []

rewrite :: (Name -> [Atom] -> [Stmt]) -> Block -> Block
rewrite f (Block ss r) = Block (concatMap visit ss) r
  where
    visit (SLet x (RCall _ as _ _)) = f x as
    visit (SLet x (RIf c a b)) = [SLet x (RIf c (go a) (go b))]
    visit (SOblig o b) = [SOblig o (go b)]
    visit (SAssume b) = [SAssume (go b)]
    visit SDecr{} = error "unexpected measured call"
    visit s = [s]
    go = rewrite f

-- Check one body with unknown recursive results. The optional first
-- iteration introduces the arbitrary-state check only at a recursive
-- edge. A nested obligation scopes the copy and its fresh variables.
trial :: Program -> Inst -> [Bool] -> Bool -> Bool
trial p f fixed first = accepted p
  { progInsts = IM.empty, progMain = rewrite enter (progMain p) }
  where
    ps = instParams f
    body = instBody f
    bind keep x v = if keep then SLet x (RAtom v) else SUniversal x
    abstract x _ = [SUniversal x]
    Block step _ = rewrite abstract body
    general args = zipWith3 bind fixed ps args ++ step
    edge x args =
      [SOblig (Oblig (instPos f) "loop safety") (Block (general args) (ANat 1)), SUniversal x]
    enter x args
      | first = let Block ss _ = rewrite edge body
                in zipWith (bind True) ps args ++ ss ++ [SUniversal x]
      | otherwise = general args ++ [SUniversal x]

accepted :: Program -> Bool
accepted = null . fst . prove

violations :: Program -> Int
violations p = length [() | s <- samples, i <- samples, isLeft (interp p (boundary s i))]
  where
    samples = [N 0,N 1,N 2,N 3,P (N 1) (N 0),P (N 2) (N 1),P (N 1) (N 3)]

boundary :: Val -> Val -> Val
boundary s i = pairV (pairV (N (nodeCount s)) (N (nodeCount i))) (pairV s i)

trees :: Int -> [Val]
trees 0 = [zeroV]
trees n = [pairV l r | k <- [0..n-1], l <- trees k, r <- trees (n-1-k)]

-- For these families every rejection has a concrete witness.
-- Only a successful proof establishes safety on larger inputs.
checkFamily :: String -> [Val] -> [String] -> IO ()
checkFamily label vals = checkInputs label [boundary s i | s <- vals, i <- vals]

checkInputs :: String -> [Val] -> [String] -> IO ()
checkInputs label inputs sources = do
  results <- forM sources $ \src -> do
    p <- either fail pure (program src)
    let ok = accepted p
        bad = any (isLeft . interp p) inputs
    when (ok && bad) (fail ("accepted a failing program in " ++ src))
    unless (ok || bad) (fail ("rejected without a witness in " ++ src))
    pure ok
  printf "%d %s, %d inputs each, %d accepted, %d refuted\n"
    (length sources) label (length inputs) (length (filter id results)) (length (filter not results))

-- Two edges can update different parameters.
updates :: IO ()
updates = do
  -- Two nonempty heads let x overtake y before a third visit.
  -- The smallest such state has five nodes, with input size six.
  let vals = concatMap trees [0..4] ++ map N [5,6,7] ++ [listV [N 1,N 1,N 0]]
      sources =
        [ "\n  let f x y [] = []\n" ++
          "      f x y (z:zs) = assert (\\_ -> " ++ goal ++ ") x : if isPair z then f " ++
          yes ++ " zs else f " ++ no ++ " zs\n" ++
          "  in if " ++ guard ++ " then (s,f a b (forest s)) else (s,[])"
        | guard <- ["a < b","a <= b","a > 0","a == b","b > 0","a < b && a + 2 > b"]
        , goal <- ["x < y","x <= y","x > 0","x == y","y > 0","x + 1 <= y"]
        , yes <- ["x y","y y","x 0","(x + 1) y","x (y + 1)","(x + 1) (y + 1)","y x"]
        , no <- ["x y","y x","0 y","x (y + 1)"] ]
  checkFamily "updates" vals sources

sizes :: IO ()
sizes = checkFamily "size comparisons" (concatMap trees [0..5] ++ map N [6,7,16])
  [ "if " ++ guard ++ " then (s,assert (\\_ -> " ++ x ++ op ++ y ++ ") s) else (s,i)"
  | guard <- [ "True","isPair s","isPair (firstTree s)","isNumeral s"
             , "isNumeral (firstTree s) && isNumeral (restTree s)"
             , "a == b","a == 0","a == 1","a > 0","a > b"
             , "spine s == 0","spine s > 0","a + b > 0 && spine s + spine i == 0" ]
  , x <- ["a","b","spine s","spine (firstTree s)","spine (restTree s)",
          "1 + spine (firstTree s) + spine (restTree s)"]
  , op <- [" == "," <= "," < "]
  , y <- ["a","b","spine s","spine i","0","1"], x /= y ]

-- Numeral probes see only the branch for an empty head. Give the
-- other branch its own rate, and vary the contribution of the base.
lengths :: IO ()
lengths = checkFamily "result lengths" (concatMap trees [0..3])
  [ "\n  let f [] = " ++ base ++ "\n" ++
    "      f (x:xs) = if isPair x then " ++ emit yes ++ " else " ++ emit no ++ "\n" ++
    "  in (s,assert (\\n -> n == " ++ offset ++ " + " ++ show rate ++
    " * spine s) (length (f (forest s))))"
  | (base,offset) <- [("[]","0"),("[i]","1"),("forest i","spine i")]
  , yes <- rates, no <- rates, rate <- rates ]
  where
    rates = [0..3 :: Int]
    emit n = concat (replicate n "i:") ++ "f xs"

-- Alternate two functions, optionally with a second cycle inside g.
-- The updates observe only whether each head is a pair.
mutualLengths :: IO ()
mutualLengths = forM_ ["f","g"] $ \target -> forM_ ["==","<=",">="] $ \op -> do
  let label = (if target == "f" then "alternating " else "inner cycle ") ++ op
      sources =
        [ "\n  let f [] = []\n" ++
          "      f (x:xs) = if isPair x then " ++ emit a "g" ++ " else " ++ emit b "g" ++ "\n" ++
          "      g [] = []\n" ++
          "      g (x:xs) = if isPair x then " ++ emit c target ++ " else " ++ emit d "f" ++ "\n" ++
          "  in (s,assert (\\n -> n " ++ op ++ " spine s) (length (f (forest s))))"
        | [a,b,c,d] <- replicateM 4 [0..2] ]
  checkInputs label inputs sources
  where
    emit n f = concat (replicate n "x:") ++ f ++ " xs"
    inputs = [boundary (listV xs) zeroV | n <- [0..5], xs <- replicateM n [N 0,N 1]]

main :: IO ()
main = do
  putStrLn "case           seed   fixed   entry+fixed   entry only   violations/49"
  forM_ cases $ \(label,safe,source) -> do
    p <- either fail pure (program source)
    [f] <- pure (IM.elems (progInsts p))
    let rec = calls (instBody f)
        ps = instParams f
        entry = calls (progMain p)
        fixed = zipWith (\x -> all (== AVar x)) ps (transpose (map snd rec))
        general = trial p f fixed False
        first = trial p f fixed True
        once = trial p f (repeat True) False
        n = violations p
    unless (not (null rec) && length entry == 1 && not (instContract f) &&
            all (\(i,as) -> i == instId f && length as == length ps) (rec ++ entry))
      (fail ("unexpected loop in " ++ label))
    printf "%-14s %-6s %-7s %-13s %-12s %d\n" label (show (accepted p))
      (show general) (show first) (show once) n
    -- The arbitrary accumulator loses the inductive lower bound in positive.
    unless (accepted p == safe && first == (safe && label /= "positive") && safe == (n == 0) &&
            (safe || not general)) (fail label)
  updates
  sizes
  lengths
  mutualLengths
