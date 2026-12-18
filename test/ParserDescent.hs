-- End-to-end checks for returned fields, induction and sequential fuel.
module ParserDescent (parserChecks) where

import Control.Applicative ((<|>))
import Control.Monad (forM_, replicateM)
import qualified Data.IntMap as IM
import qualified Data.IntSet as IS
import Data.List (isInfixOf)
import qualified Data.Map as M
import Numeric.Natural (Natural)

import Core.Build (E(..))
import Core.Eval (evalWith)
import Core.Term (Term(Repeat))
import Core.Value
import Surface.Compile
import Surface.Interp (interp)
import Surface.Parser (parseTyped)
import Surface.Termination (Group(..), Kind(..), runtimeGroups)
import qualified Surface.Traversal as T

-- Independent reference for the prefix grammar and its encoded result.
reference :: [Natural] -> Val
reference input = case tree input of
  Nothing -> pairV (N 1) zeroV
  Just (t,rest) -> pairV zeroV (pairV t (listV (map N rest)))
  where
    tree [] = Nothing
    tree (0:xs) = do
      (a,ys) <- tree xs
      (b,zs) <- tree ys
      pure (pairV (N 1) (pairV a b),zs)
    tree (x:xs) = Just (pairV zeroV (N x),xs)

parserChecks :: (String -> Bool -> String -> IO ()) -> IO ()
parserChecks check = do
  example <- loadProgram "examples/surface/PrefixTree.surface" >>= either fail pure
  parser <- either fail pure (compileLoaded example)
  let compile defs = do
        m <- parseTyped "Trial.surface" (unlines ("import Parsing":defs))
        (loaded,_) <- fromSources (M.insert "Trial" m (ldSources example)) "Trial"
        compileLoaded loaded
      accept = either fail pure . compile
      reject label defs = case compile defs of
        Left msg -> check label ("cannot bound the recursion" `isInfixOf` msg) msg
        Right _ -> check label False "accepted non-decreasing recursion"
      run c tokens output = do
        let input = listV (map N tokens)
            x = pairV (pairV zeroV (N (nodeCount input))) (pairV zeroV input)
            want = pairV zeroV output
        check "parser agrees with reference and has sufficient fuel"
          (interp (cIR c) x == Right want && evalWith True (cStep c) x == want) (show tokens)
      fuel c count = do
        (groups,_) <- either fail pure (runtimeGroups IS.empty (cErased c))
        let consuming = [i | (i,Group _ KConsume{}) <- IM.toList groups]
        check "sequential fuel classification" (length consuming == count) (show consuming)
        check "overlap fallback" (any (isInfixOf "exponential") (cWarnings c) == (count == 0))
          (show (cWarnings c))
      step name = "step (_,(_,i)) = (0," ++ name ++ " (map spine (forest i)))"
  fuel parser 1
  -- Inspect the fuel actually passed to the parser machine, before
  -- early stopping can hide an unnecessarily large bound.
  let T.Body env body = cBody parser
      counter (Let x rhs rest) = (Let x rhs <$> counter rest) <|> case rhs of
        Ap (Repeat _) (bound :& _) -> Just bound
        _ -> Nothing
      counter _ = Nothing
  Just bound <- pure (counter body)
  let evaluateFuel = evalWith True (T.emit (T.Body env bound))
      limit n = spineLen (evaluateFuel (pairV (pairV zeroV (N n)) (pairV zeroV (N n))))
      perCall = limit 0
  forM_ [0,1,2,7,12] $ \n ->
    check "binary parser fuel is linear" (perCall > 0 && limit n == perCall * (2*n+1)) (show n)
  forM_ (concatMap (\n -> replicateM n [0,1]) [0..7] ++
         [[0,2,0,3,4,5,6],replicate 64 0 ++ replicate 65 1,replicate 64 0 ++ replicate 64 1]) $
    \tokens -> run parser tokens (reference tokens)

  measured <- accept
    [ "data Tree = Leaf Nat | PairOf Tree Tree"
    , "shorter xs (Parsed _ rest) = length rest < length xs"
    , "shorter xs (Rejected _) = True"
    , "tree xs ensures shorter xs decreasing length xs"
    , "tree (0:xs) = bindParse tree (\\a -> mapParse (PairOf a) tree) xs"
    , "tree (x:xs) = Parsed (Leaf x) xs", "tree [] = Rejected 0", step "tree" ]
  fuel measured 1
  check "the explicit contract erases to the same linear machine" (cStep measured == cStep parser) ""

  -- The failure payload can be longer than the input. Only the success
  -- tag lets the caller use the strict suffix, even on an empty input.
  let search rest arm =
        [ "data Reply = Hit Nat (List Nat) | Miss (List Nat)"
        , "seek [] = Miss [1,2,3]"
        , "seek (x:xs) = if x == 0 then seek xs else Hit x " ++ rest
        , "walk xs = case seek xs of"
        , "  Miss more -> " ++ arm
        , "  Hit _ rest -> 1 + walk rest"
        , step "walk" ]
  found <- accept (search "xs" "0")
  run found [] zeroV
  run found [0,1,0,2,3,0] (N 3)
  reject "failure has no usable suffix" (search "xs" "walk more")
  reject "a nullable success can loop" (search "(x:xs)" "0")

  -- The second call needs the induction hypothesis for the first.
  let bare first base =
        [ "skip (0:xs) = skip (skip " ++ first ++ ")"
        , "skip (x:xs) = " ++ base, "skip [] = []", step "skip" ]
  skip <- accept (bare "xs" "xs")
  fuel skip 1
  run skip [0,0,1,2,3,4,5] (listV [N 4,N 5])
  reject "first call needs independent descent" (bare "(0:xs)" "xs")
  reject "every return must establish the hypothesis" (bare "xs" "(x:x:x:xs)")
  mutual <- accept
    [ "a [] = Rejected 0"
    , "a (0:xs) = bindParse b (\\x -> mapParse (\\y -> x+y) a) xs"
    , "a (x:xs) = Parsed x xs"
    , "b [] = Rejected 0"
    , "b (0:xs) = bindParse a (\\x -> mapParse (\\y -> x+y) b) xs"
    , "b (x:xs) = Parsed x xs", step "a" ]
  fuel mutual 2
  run mutual [0,0,1,2,3,4] (pairV zeroV (pairV (N 6) (listV [N 4])))

  -- A separate recursive helper can advance the remainder between
  -- children. It cannot turn a replay of the original input into a
  -- sequential call.
  let delimiter arg = accept
        [ "tree [] = Rejected 0"
        , "tree (0:xs) = bindParse tree (\\a rest -> tree (drop 1 " ++ arg ++ ")) xs"
        , "tree (x:xs) = Parsed x xs", step "tree" ]
  sequential <- delimiter "rest"
  fuel sequential 1
  run sequential [0,1,9,2,3] (pairV zeroV (pairV (N 2) (listV [N 3])))
  replay <- delimiter "xs"
  fuel replay 0

  -- Termination still holds when an earlier suffix is reused. A linear
  -- charge fails either at the next call or at the enclosing return.
  forM_ [ "bindParse tree (\\a rest -> tree xs) xs"
        , "bindParse tree (\\a rest -> bindParse tree (\\b ys -> Parsed a rest) rest) xs"
        ] $ \body -> do
    overlap <- accept
      [ "tree [] = Rejected 0", "tree (0:xs) = " ++ body
      , "tree (x:xs) = Parsed x xs", step "tree" ]
    fuel overlap 0
    run overlap [0,1,2] (pairV zeroV (pairV (N 1) (listV [N 2])))
