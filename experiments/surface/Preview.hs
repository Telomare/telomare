-- Thin experimental front end for the declaration/library/client fragment.
-- All run-time execution and prediction goes through the existing compiler.
module Preview (Preview, loadPreview, signatures, prepare, evaluate) where

import Control.Monad (forM, unless)
import Core.Cost (Cost(..), Model(Reference), measure)
import Core.Eval (evalWith)
import Core.Report (Schema(Standard), reportTerm)
import Core.Value
import Data.List (nub)
import qualified Data.Map as Map
import Families (Source(..), bool, load, source)
import IndexedFamily (inferIndexed)
import Numeric.Natural (Natural)
import Surface.Compile
import Surface.Syntax
import SyntaxStudy
import System.FilePath ((</>), takeDirectory, (<.>))
import Unify (Ty(..), nat, run)

data Preview = Preview [(String,Ty)] Module [(String,Module)]
data Program = Program [Ty] Ty (Val -> (Val,Cost)) (Val -> Val)

signatures :: Preview -> [String]
signatures (Preview types _ _) = [name ++ " : " ++ display t | (name,t) <- types]

-- The client imports one declaration and any number of derive libraries.
-- Module names select sibling files, just as in the .surface loader.
loadPreview :: FilePath -> IO Preview
loadPreview path = do
  src@(Source client _) <- load path
  let imports = map snd (modImports client)
      names = map defName (modDefs client)
  unless (null (modData client) && names == nub names && notElem "step" names &&
          imports == nub imports) (fail "expected distinct imports and client definitions")
  sources <- forM imports $ \owner -> do
    let file = takeDirectory path </> owner <.> "surface"
    text <- readFile file
    case declaration file text of
      Right d -> pure (Left (owner,d))
      Left _ -> do
        lib@(Source m _) <- source file text
        unless (null (modImports m) && null (modData m)) (fail "expected a closed library")
        signature <- checked (checkLibraryWith inferIndexed lib)
        pure (Right (owner,signature,m))
  decl <- case [d | Left d <- sources] of
    [d] -> pure d
    _ -> fail "import exactly one data declaration"
  let libs = [(name,t) | Right (name,t,_) <- sources]
      modules = (fst decl,lowerDecl (snd decl)) : [(name,m) | Right (name,_,m) <- sources]
  (body,env) <- checked (checkClient decl libs src)
  types <- forM (reverse env) $ \(name,inferred) -> (,) name <$> checked (run inferred)
  pure (Preview types body modules)

prepare :: Preview -> String -> Either String Program
prepare (Preview types client modules) entry = do
  t <- maybe (Left ("unknown client binding " ++ entry)) Right (lookup entry types)
  let split (Bin "→" a b) = let (args,out) = split b in (a:args,out)
      split result = ([],result)
      (inputs,result) = split t
      printable (Bin "×" a b) = printable a && printable b
      printable output = elem output [nat,positive,bool]
  unless (all (flip elem [nat,positive]) inputs && printable result)
    (Left ("choose a binding from naturals to naturals, Booleans or pairs, found " ++ display t))
  prelude <- studyPrelude
  let site = Pos "<preview>" 1 1
      names = ["@arg" ++ show i | i <- [1..length inputs]]
      patternIn = case map (PVar site) names of
        [] -> PWild
        ps -> foldr1 PPair ps
      input = PPair PWild (PPair PWild patternIn)
      check (x,ty) rest =
        let valid = if ty == positive then EIf site (call ">" [var x,ENat 0]) rest (ENat 0) else rest
        in EIf site (call "Nat" [var x]) valid (ENat 0)
      answer = foldr check (call entry (map var names)) (zip names inputs)
      step = Def "step" site [Clause site [input] (EPair (ENat 0) answer),
                               Clause site [PWild] (EPair (ENat 0) (ENat 0))] Nothing Nothing
      mainName = "@Preview"
      host = client {modDefs = modDefs client ++ [step]}
  compiled <- compileLoaded (Loaded prelude (Map.fromList ((mainName,host):modules)) mainName)
  -- Use the standard report before simplification, as in Rewrite.assess.
  -- Prepare it once so a client can exercise many input boundaries.
  let runStep = measure Reference (cStep compiled)
      predict = evalWith True (reportTerm Reference Standard (cStep compiled))
  pure (Program inputs result runStep predict)

evaluate :: Program -> [Natural] -> Either String (String,Cost,Cost)
evaluate (Program inputs result runStep predict) values = do
  unless (length inputs == length values) (Left ("expected " ++ show (length inputs) ++ " arguments"))
  unless (and [v > 0 | (t,v) <- zip inputs values, t == positive]) (Left "expected a positive argument")
  let payload = case map N values of
        [] -> zeroV
        xs -> foldr1 pairV xs
      input = pairV (pairV (N (nodeCount zeroV)) (N (nodeCount payload))) (pairV zeroV payload)
      (out,actual) = runStep input
      prediction = predict input
      render (Bin "×" a b) value = do
        x <- render a (fstV value)
        y <- render b (sndV value)
        pure ("(" ++ x ++ ", " ++ y ++ ")")
      render t v | t == bool = case v of
                      N 0 -> Right "False"
                      N 1 -> Right "True"
                      _ -> Left "invalid Boolean output"
      render _ (N n) = Right (show n)
      render _ _ = Left "invalid natural output"
  bounds <- case (fstV prediction,sndV prediction) of
    (N t,N s) | costTime actual <= t && costSpace actual <= s -> Right (Cost t s)
    _ -> Left "invalid reference cost bound"
  output <- render result (sndV out)
  pure (output,actual,bounds)
