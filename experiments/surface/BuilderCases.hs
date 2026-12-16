-- Compile a provider's chosen public cases to one ordinary eliminator.
-- The storage format and the operations consuming it are unknown here.
module BuilderCases (privatePattern, publicCases, dataCases, caseType) where

import Control.Monad (forM, forM_, unless, when)
import Data.List (elemIndex, nub)
import PublicLaw (Verified, facts)
import Representation (admits, build, image)
import Surface.Syntax
import Symbolic
import SyntaxStudy (Decl(..), call, var)
import Unify

-- Obtain the private pattern from the provider's actual constructor
-- definition. Reuse its chosen order of tags and product nesting.
privatePattern :: Values -> Clause -> Either String Clause
privatePattern impl (Clause p pats body) | PCon _ name ps : args <- reverse pats = do
  let vars = zip (map show [1::Int ..]) ps
      patternOf (Tag t x) = do
        payload <- patternOf x
        pure (PCon p t [payload])
      patternOf (Pair x y) = PPair <$> patternOf x <*> patternOf y
      patternOf (Field x) | Just pat <- lookup x vars = Right pat
      -- A nullary constructor has one possible payload (unit).
      patternOf Literal = Right PWild
      patternOf _ = Left "unsupported private pattern"
  value <- build impl "" (name,length ps)
  pat <- patternOf value
  pure (Clause p (reverse (pat:args)) body)
privatePattern _ _ = Left "invalid private pattern"

type Cases = [(String,Int)]

-- A caller chooses the result domain independently of the field domain.
caseType :: Ty -> Cases -> Infer Ty
caseType domain bs = do
  a <- fresh
  r <- fresh
  let handler (_,n) = foldr (~>) r (replicate n a)
  pure (foldr (~>) (Bin "app" domain a ~> r) (map handler bs))

-- The first occurrence of a repeated field suffices. Match each private
-- field only once and permute the arguments at the call to the handler.
eliminator :: String -> [(String,[String],Int)] -> Def
eliminator name rows = Def name pos (zipWith branch handlers rows) Nothing Nothing
  where
    pos = Pos ("<" ++ name ++ ">") 1 1
    handlers = ["@h" ++ show i | i <- [1..length rows]]
    branch h (con,slots,n) =
      let args = map show [1..n]
          field i x | elemIndex x slots == Just i = PVar pos ("@x" ++ x)
                    | otherwise = PWild
          pat = PCon pos con (zipWith field [0..] slots)
      in Clause pos (map (PVar pos) handlers ++ [pat]) (call h (map (var . ("@x" ++)) args))

dataCases :: String -> Decl -> Def
dataCases name (Decl _ _ cs) = eliminator name [(c,map show [1..n],n) | (c,n) <- cs]

-- A case operation promises a distinct arbitrary handler for each selected
-- builder. Its public order is explicit and independent of private tags.
publicCases :: String -> [String] -> (Verified,Decl,Values,Module) -> Either String (Cases,Def)
publicCases name selection (verified,Decl _ _ private,impl,_) = do
  let (_,_,allCases) = facts verified
      shape b = build impl "" b >>= image
  when (null selection || nub selection /= selection) (Left "expected distinct public cases")
  selected <- forM selection $ \x -> case lookup x allCases of
    Nothing -> Left ("unknown public builder " ++ x)
    Just n -> pure (x,n)
  images <- mapM shape selected
  -- If two builders use the same tag, setting all their fields to one
  -- value gives a collision even if their duplication patterns differ.
  forM_ (zip selection images) $ \(x,(tag,_)) ->
    case [y | (y,(t,_)) <- zip selection images, t == tag, y /= x] of
      y:_ -> Left ("overlapping public cases " ++ x ++ " and " ++ y)
      [] -> pure ()
  forM_ allCases $ \b@(x,_) -> do
    actual <- shape b
    unless (any (admits actual) images) (Left ("uncovered public builder " ++ x))
  tags <- forM private $ \b@(x,_) -> do
    (tag,_) <- shape b
    pure (tag,x)
  rows <- forM (zip selected images) $ \((_,n),(tag,slots)) -> do
    con <- maybe (Left "unknown representation tag") Right (lookup tag tags)
    pure (con,slots,n)
  let def = eliminator name rows
  clauses <- mapM (privatePattern impl) (defClauses def)
  pure (selected,def {defClauses = clauses})
