-- Compare checked implementation builders with a direct arithmetic fold.
module Main where

import Control.Monad (forM_,replicateM,unless)
import Core.Cost (Model(Reference),measure)
import Core.Eval (evalWith)
import Core.Term (termSize)
import Core.Value
import qualified Data.IntMap.Strict as IM
import Data.List (isInfixOf)
import qualified Data.Map.Strict as M
import Surface.Compile
import Surface.IR (instName,instParams,progInsts)
import Surface.Parser

type Result = Either String

source :: String -> String
source name = "experiments/surface/construction/" ++ name ++ ".surface"

check :: TypedModule -> Result ()
check m = () <$ fromSources (M.singleton "Pair" m) "Pair"

boundary :: Val -> Val
boundary i = pairV (pairV zeroV (natV (nodeCount i))) (pairV zeroV i)

report :: (String,Compiled) -> IO ()
report (label,c) = do
  let arities = [length (instParams f) | f <- IM.elems (progInsts (cErased c)), instName f == "@Prelude.foldr"]
      input = boundary (listV (map natV [2,3,4]))
      (_,cost) = measure Reference (cStep c) input
  putStrLn (label ++ " foldr arities " ++ show arities ++ ", core nodes " ++
            show (termSize (cStep c)) ++ ", " ++ show cost)

main :: IO ()
main = do
  pair <- readFile (source "Pair")
  let prove body = parseTyped "Pair" body >>= check
      accept label r = either fail (const (putStrLn (label ++ " passed"))) r
      reject label reason r = case r of
        Left err | reason `isInfixOf` err -> putStrLn (label ++ " rejected")
                 | otherwise -> fail (label ++ ": " ++ err)
        Right _ -> fail (label ++ " unexpectedly passed")
      candidate target left right b zero rhs = prove (unlines
        ["make :: " ++ left ++ " a -> " ++ right ++ " " ++ b ++ " -> " ++ target ++ " (a," ++ b ++ ")",
         "make m n = implementation",
         "  empty = (empty m," ++ zero ++ ")",
         "  combine (x,y) (u,v) = (combine m x u," ++ rhs ++ ")"])
      standard target left right = candidate target left right "b" "empty n" "combine n y v"
      productOf = candidate "Monoid" "Monoid" "Monoid"
      comm = "CommutativeMonoid"
  accept "independent monoids and client equations" (prove pair)
  accept "opposite second factor" (productOf "b" "empty n" "combine n v y")
  accept "same carrier, separate witnesses" (productOf "a" "empty n" "combine n y v")
  accept "commutative product" (standard comm comm comm)
  reject "missing associativity" "make.associative" (standard "Monoid" "UnitalMagma" "UnitalMagma")
  reject "unearned commutativity" "make.commute" (standard comm "Monoid" "Monoid")
  reject "only first factor commutes" "make.commute" (standard comm comm "Monoid")
  reject "lost second argument" "make.left" (productOf "b" "empty n" "y")
  reject "mixed witnesses" "one abstract interface parameter" (productOf "a" "empty m" "combine n y v")
  reject "crossed arguments" "cannot prove law make." (productOf "a" "empty n" "combine n x v")
  accept "higher-kinded data parameters" (prove "data Compose f g a = Compose (f (g a))")
  reject "inconsistent parameter" "both a constructor and a type" (prove "data Bad f a = Bad (f a) f")
  reject "three policies for one field domain" "cannot unify" (parseTyped "Pair" (unlines
    ["data Stats a = Stats a a a","eq = deriveEq (structure Stats) (==) (==) (==)"]) >>= check)
  statistics <- readFile (source "Statistics")
  accept "closed statistics" (prove (statistics ++ unlines
    ["","implementation stats :: Monoid (Statistics Nat Nat Nat) where",
     "  empty = start addition multiplication largest","  combine = merge addition multiplication largest"]))

  let program n = compileFile (source n) >>= either fail pure
      run c = sndV . evalWith True (cStep c) . boundary
      list = listV . map natV
  client <- program "Client"
  split <- program "Split"
  direct <- program "Direct"
  let variants = [("Client",client),("Split",split),("Direct",direct)]
  mapM_ report variants
  unless (cStep split == cStep direct && cPredictor split == cPredictor direct)
    (fail "projecting before recursion differs from the direct fold or its predictor")
  stats <- program "Statistics"
  nested <- program "Nested"
  let lists = concat [replicateM n [0..3] | n <- [0..4]]
  forM_ lists $ \xs -> do
    let input = list xs
        total = natV (sum xs)
        prod = natV (product xs)
    forM_ variants $ \(label,c) ->
      unless (run c input == pairV (pairV total prod) (natV (fromIntegral (length xs))))
        (fail (label ++ " product " ++ show xs))
    unless (run stats input == pairV total (pairV prod (natV (maximum (0:xs)))))
      (fail ("statistics " ++ show xs))
  forM_ [0..7] $ \n -> unless (run nested (natV n) == list [n+1,4]) (fail "nested functors")
  putStrLn "Split and Direct have identical core and predictor. 341 lists and 8 nested maps passed."
