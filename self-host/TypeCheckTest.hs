module Main (main) where

import Control.Monad (forM_, unless)
import Data.List (isInfixOf, isPrefixOf)
import qualified Data.Map as M
import Text.ParserCombinators.ReadP (ReadP, eof, readP_to_S, string, (+++))

import Core.Term (termSize)
import Core.Value
import StepCases (valid, invalid, unsupported, unchanged)
import StepChecks
import Surface.Compile (cStep, compileLoaded, fromSources)
import Surface.Parser (parseTyped, typedBody)
import Surface.Syntax (Pos(..), defName, defPos, modDefs)

-- Checking a library permits a missing step. Require an executable entry
-- and compare the entire inferred signature with the seed's public API.
seed :: String -> Either String (Pos,[String])
seed src = do
  m <- parseTyped "Input.surface" src
  (loaded,api) <- fromSources (M.singleton "Input" m) "Input"
  _ <- compileLoaded loaded
  case filter ((== "step") . defName) (modDefs (typedBody m)) of
    [def] -> pure (defPos def,filter ("step :" `isPrefixOf`) api)
    _ -> Left "expected a step definition"

signature :: ReadP [Val]
signature = string "step : ((Nat, Nat), (Fix List, Fix List)) -> " *> ty <* eof
  where
    ty = (string "Nat" >> pure [N 0])
     +++ (string "Fix List" >> pure [N 1])
     +++ (string "Unit" >> pure [N 2])
     +++ (string "Bool" >> pure [N 4])
     +++ ((N 5 :) <$> (string "List " *> ty))
     +++ (string "(Fix List)" >> pure [N 1])
     +++ do
       a <- string "(" *> ty
       b <- string ", " *> ty <* string ")"
       pure (N 3 : a ++ b)

-- Exercise the checker directly with exactly three pattern and three
-- expression nodes plus one job to combine the two expression leaves.
checkBudget :: IO ()
checkBudget = do
  client <- loadClient "self-host/TypeCheck.surface"
      [ "import TypeCheck", "import Resolve", "import Syntax", "import Tokens"
      , "probe fuel path ="
      , "  let p = Pos 1 1"
      , "      x = PackFix (PVar p \"x\")"
      , "      pat = PackFix (PPair p x (PackFix PWild))"
      , "      ref = PackFix (Local p (Binding p path))"
      , "      body = PackFix (RPair ref ref)"
      , "  in case checkModule fuel [Definition p \"step\" 1 pat body] of"
      , "    Left NoFuel -> 4"
      , "    Left (InvalidPath _) -> 20"
      , "    Left _ -> 2"
      , "    Right (_,checked) -> case checkedBody checked of"
      , "      PackFix (VPair _ _) -> 0"
      , "      _ -> 1"
      , "step (_,(_,i)) = (0,(probe (forest i) [First],probe (forest i) [First,First,First]))" ]
  -- A forged path reaches a Nat and then attempts one more projection.
  forM_ [0..8] $ \n -> verify client ("budget " ++ show n) (N n)
    (if n < 7 then 4 else 0) (N (if n < 5 then 4 else 20))

main :: IO ()
main = do
  compiled <- loadStep "self-host/TypeMain.surface"
  examples <- exampleSources
  let check = verify compiled
      programs = map snd examples ++ valid ++ shadowedProjections ++ projectedTails ++ guardedTails
      comparisons = [(src,src) | src <- programs] ++ checkedTails
  forM_ comparisons $ \(src,reference) -> case seed reference of
    Right (p,[sig]) | [(tags,"")] <- readP_to_S signature sig ->
      check src (request src) 0 (listV [record p 0 (listV tags)])
    other -> fail (src ++ " unexpected seed result " ++ show other)
  -- The seed's public API is available even when specialization fails.
  staged <- either fail pure (parseTyped "Input.surface" stagedArithmetic)
  (_,api) <- either fail pure (fromSources (M.singleton "Input" staged) "Input")
  unless ("step : ((Nat, Nat), (Fix List, Fix List)) -> (Fix List, Fix List)" `elem` api)
    (fail ("unexpected arithmetic signature " ++ show api))
  check stagedArithmetic (request stagedArithmetic) 0
    (listV [record (Pos "" 1 1) 0 (listV [N 3,N 1,N 1])])
  forM_ invalid $ \(src,reason,p,k,payload) -> case seed src of
    Left e | reason `isInfixOf` e -> check src (request src) 2 (listV [record p k payload])
    other -> fail (src ++ " unexpected seed result " ++ show other)
  check "invalid request" (request "'\xd800") 1 zeroV
  check "unsupported" (request "step x = 1") 3 (listV [record (Pos "" 1 10) 0 (listV [N 2,N 1])])
  forM_ unsupported $ \(src,p,k,payload) -> check src (request src) 3 (listV [record p k payload])
  case seed unchanged of
    Left e | "cannot bound the recursion" `isInfixOf` e -> pure ()
    result -> fail ("unexpected result for unchanged recursive argument " ++ show result)
  check "resolution first" (request "step ((),_) = y") 2 (listV [record (Pos "" 1 15) 14 (text "y")])
  -- The result is small. Checking the two shared products still has to
  -- charge for each field before it can discard the unused pair.
  let expanded = concat (replicate 12 "dup (") ++ "x" ++ replicate 12 ')'
      large = "dup x = (x,x); same y = if True then y else y; step x = fst (x,same (" ++ expanded ++ "))"
  check "branch comparison bound" (request large) 4 zeroV
  checkBudget
  putStrLn ("Matched " ++ show (length comparisons + 1) ++ " result types and " ++ show (length invalid)
            ++ " entry or type errors. Core tree size " ++ show (termSize (cStep compiled)))
