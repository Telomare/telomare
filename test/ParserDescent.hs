-- End-to-end checks for returned fields, induction and sequential calls.
module ParserDescent (parserChecks) where

import Control.Monad (forM_, replicateM)
import Data.List (isInfixOf)
import qualified Data.Map as M
import Numeric.Natural (Natural)

import Runtime.Value
import Surface.Image (prepare)
import Surface.Compile
import Surface.Interp (interp)
import Surface.Parser (parseTyped)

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
  example <- loadProgram "examples/surface/PrefixTree.tel" >>= either fail pure
  parser <- either fail pure (compileLoaded example)
  let compile defs = do
        m <- parseTyped "Trial.tel" (unlines ("import Parsing":defs))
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
        check "parser agrees with reference"
          (interp (cIR c) x == Right want && prepare c x == want) (show (tokens,interp (cIR c) x,prepare c x,want))
      step name = "step (_,(_,i)) = (0," ++ name ++ " (map spine (forest i)))"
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
  run measured [0,1,2,3] (reference [0,1,2,3])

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
  run mutual [0,0,1,2,3,4] (pairV zeroV (pairV (N 6) (listV [N 4])))

  -- A separate recursive helper can advance the remainder between
  -- children. It cannot turn a replay of the original input into a
  -- sequential call.
  let delimiter arg = accept
        [ "tree [] = Rejected 0"
        , "tree (0:xs) = bindParse tree (\\a rest -> tree (drop 1 " ++ arg ++ ")) xs"
        , "tree (x:xs) = Parsed x xs", step "tree" ]
  sequential <- delimiter "rest"
  run sequential [0,1,9,2,3] (pairV zeroV (pairV (N 2) (listV [N 3])))
  replay <- delimiter "xs"
  run replay [0,1,2,3] (pairV zeroV (pairV (N 2) (listV [N 3])))

  -- Termination still holds when an earlier suffix is reused. A linear
  -- charge fails either at the next call or at the enclosing return.
  forM_ [ "bindParse tree (\\a rest -> tree xs) xs"
        , "bindParse tree (\\a rest -> bindParse tree (\\b ys -> Parsed a rest) rest) xs"
        ] $ \body -> do
    overlap <- accept
      [ "tree [] = Rejected 0", "tree (0:xs) = " ++ body
      , "tree (x:xs) = Parsed x xs", step "tree" ]
    run overlap [0,1,2] (pairV zeroV (pairV (N 1) (listV [N 2])))
