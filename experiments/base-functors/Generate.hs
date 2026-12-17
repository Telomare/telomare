-- Opt-in source experiment. Append a layer to its owner's module, then
-- pass the whole file through the ordinary module and law checkers.
module Generate (generate, generateAssociated) where

import Control.Monad (unless, when)
import Data.Char (toLower)
import Data.List (intercalate)
import qualified Data.Map.Strict as M
import Surface.Parser
import Surface.Prelude (preludeSource)
import Surface.Syntax
import qualified Surface.Typed.Data as D
import Surface.Typed.Environment (domains, standard)
import Surface.Typed.Types (Type(..), run)

declarations :: TypedModule -> [([String],DataDecl)]
declarations m = zip (map snd (parameters m)) (modData (typedBody m))

-- Detect a return to the target through another local declaration.
indirect :: [D.Description] -> D.Description -> Bool
indirect ds root = any (go []) (D.fields root)
  where
    go seen (T k args) = k == D.identity root || any (go seen) args ||
      (k `notElem` seen && any (go (k:seen)) [t | d <- ds, D.identity d == k, t <- D.fields d])
    go _ _ = False

generate :: String -> FilePath -> String -> Either String String
generate = generateWith False

-- The associated-layer study uses a separate experimental parser.
generateAssociated :: String -> FilePath -> String -> Either String String
generateAssociated = generateWith True

generateWith :: Bool -> String -> FilePath -> String -> Either String String
generateWith qualifiedNames name file source = do
  m <- parseTyped file source
  pre <- parseTyped "<prelude>" preludeSource
  initial <- domains <$> run standard
  let owner = "Source"
      local = declarations m
      imported = M.union (D.dataDomains initial "Prelude" (declarations pre)) initial
      env = M.union (D.dataDomains imported owner local) imported
      describe (vs,d) = run (D.describe env owner vs d)
  ds <- mapM describe local
  ((vs,decl),desc) <- case [p | p@((_,d),_) <- zip local ds, ddName d == name] of
    [one] -> pure one
    _ -> Left "expected one local declaration"
  when (indirect ds desc) (Left "mutual recursion needs a choice of sorts")
  unless (D.recursive desc) (Left "expected direct recursive fields")
  let base = name ++ if qualifiedNames then ".Layer" else "F"
      label n = if qualifiedNames then base ++ "." ++ n else n ++ "F"
      recursiveSlot = head [s | i <- [0::Int ..], let s = "child" ++ show i, s `notElem` vs]
      whole = unwords (name:vs)
      partial = unwords (base:vs)
      layerHead = if qualifiedNames then "Layer (" ++ whole ++ ")" else partial
      layer = layerHead ++ " (" ++ whole ++ ")"
      names = [n | d <- modData (typedBody m), (n,_) <- ddCons d]
      newNames = [label n | (n,_) <- ddCons decl]
      ops = if qualifiedNames then base ++ ".functor" else map toLower (take 1 base) ++ drop 1 base ++ "Ops"
      project = if qualifiedNames then name ++ ".project" else "project" ++ name
      embed = if qualifiedNames then name ++ ".embed" else "embed" ++ name
      render (EVar _ n) = Right n
      render (EApp f x) = do
        a <- render f
        b <- render x
        pure ("(" ++ a ++ " " ++ b ++ ")")
      render (EPair a b) = do
        x <- render a
        y <- render b
        pure ("(" ++ x ++ ", " ++ y ++ ")")
      render _ = Left "unsupported field syntax"
      field (e,t) | t == D.nameOf desc = Right recursiveSlot
                  | otherwise = render e
      branch ((n,es),(_,ts)) = unwords . (label n:) <$> mapM field (zip es ts)
  when (M.member base env || any (`elem` names) newNames)
    (Left "generated layer name collision")
  alternatives <- mapM branch (zip (ddCons decl) (D.alternatives desc))
  let header = "data " ++ partial ++ " " ++ recursiveSlot ++ " = " ++ intercalate " | " alternatives
  -- Use the checker's field order. A concrete field such as Nat can
  -- come after the child slot, even when it appears first in the source.
  generated <- parseTyped "<layer>" header
  let added = declarations generated
      env' = M.union (D.dataDomains env owner added) env
  shape <- case added of
    [(args,d)] -> run (D.describe env' owner args d)
    _ -> Left "expected a single layer"
  -- Check at distinct parameter slots before any client instantiation.
  -- Equal payload types alone would miss a permutation of two labels.
  let child = Slot (length vs)
      change t = if t == D.nameOf desc then child else t
      expected = [(label c,map change fields) | (c,fields) <- D.alternatives desc]
  unless (D.parameters shape == D.parameters desc ++ [D.Ordinary] &&
          D.alternatives shape == expected &&
          D.layer desc id child == D.layer shape id child)
    (Left "generated description changed layer layout")
  let mapping t = if t == child then "h" else "id"
      convert fn to from = fn ++ " x = roll (structure " ++ to ++ ") (layer (structure " ++ from ++ ") x)"
  pure (source ++ unlines
    ["", "-- Generated from " ++ name,header,"",
     project ++ " :: " ++ whole ++ " -> " ++ layer, convert project base name,"",
     embed ++ " :: " ++ layer ++ " -> " ++ whole, convert embed name base,"",
     "implementation " ++ ops ++ " :: Functor (" ++ partial ++ ") where",
     "  fmap h = deriveMap (structure " ++ base ++ ") " ++ unwords (map mapping (D.fields shape))])
