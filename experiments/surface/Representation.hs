-- Establish a public case analysis either by covering the representation
-- or by checking that the abstract domain is closed at the module boundary.
module Representation (Cover, parseCover, coverage, build, image, admits) where

import Control.Monad (forM, forM_, unless, when)
import Data.Bifunctor (first)
import Data.List (nub, sort)
import qualified Data.Set as Set
import Sealing (Public, enter, exposesStructure)
import Surface.Lexer
import Symbolic
import SyntaxStudy (Decl(..), call, var)
import Unify

data Mode = Whole | Generated
data Cover = Cover Mode String [String]

parseCover :: FilePath -> String -> Either String Cover
parseCover file input = do
  ts <- map tok <$> lexSource file input
  case ts of
    TVOpen:TVar keyword:TCon d:TOp "=":rest | elem keyword ["covers","generated"] -> do
      names <- alternatives rest
      unless (names == nub names) (Left "duplicate coverage alternative")
      pure (Cover (if keyword == "covers" then Whole else Generated) d names)
    _ -> Left "expected covers or generated and a domain name"
  where
    alternatives [TVar x,TVClose,TEOF] = Right [x]
    alternatives (TVar x:TOp "|":rest) = (x:) <$> alternatives rest
    alternatives _ = Left "expected public operations separated by |"

coverage :: Public -> Decl -> Values -> Cover -> Either String [(String,Int)]
coverage api (Decl d _ private) impl (Cover mode target names) = do
  unless (d == target) (Left ("unknown domain " ++ target))
  builders <- forM names $ \x -> do
    t <- maybe (Left ("unknown public operation " ++ x)) run (lookup x (enter (Rigid 0) api))
    let split args (Bin "→" a b) = split (a:args) b
        split args (Bin "app" (Rigid 0) a@(U _)) | all (==a) args = Right (length args)
        split _ _ = Left (x ++ " is not a polymorphic builder of " ++ d)
    n <- split [] t
    pure (x,n)
  case mode of
    Whole -> do
      images <- mapM (permutation impl) builders
      forM_ private $ \c@(name,_) -> do
        expected <- permutation impl c
        unless (elem expected images) (Left ("cannot establish coverage of " ++ name))
    Generated -> do
      when (exposesStructure api) (Left ("cannot expose the private structure of generated " ++ d))
      patterns <- mapM (patternOf impl) builders
      labels <- forM private $ \c@(name,_) -> do
        (tag,_) <- permutation impl c
        pure (tag,name)
      forM_ (enter (Rigid 0) api) $ \(name,signature) ->
        first ((name ++ " ") ++) $ do
          t <- run signature
          v <- evaluate impl (var name)
          checkExports impl builders labels patterns t v
  pure builders

type Builder = (String,Int)
type Path = [String]
type Image = (Path,[String])

-- The generator of an abstract input receives a distinct symbol for
-- each argument. Symbols are local to the proof, never runtime values.
build :: Values -> String -> Builder -> Either String Value
build impl prefix (name,n) =
  let xs = [prefix ++ show i | i <- [1..n]]
  in evaluate (zip xs (map Field xs) ++ impl) (call name (map var xs))

-- The representation is a sum of fixed-arity products of abstract fields.
image :: Value -> Either String Image
image (Tag tag x) = firstPath <$> image x
  where firstPath (path,vs) = (tag:path,vs)
image x = do
  let flatten (Field v) = Right [v]
      flatten (Pair a b) = (++) <$> flatten a <*> flatten b
      flatten Literal = Right []
      flatten _ = Left "unsupported builder payload"
  vs <- flatten x
  pure ([],vs)

patternOf :: Values -> Builder -> Either String Image
patternOf impl b@(x,n) = do
  result@(_,vs) <- build impl "" b >>= image
  -- Do not silently assume an inhabitant of a possibly empty field type.
  unless (sort (nub vs) == sort (map show [1..n])) (Left (x ++ " drops a field"))
  pure result

permutation :: Values -> Builder -> Either String (Path,Int)
permutation impl b@(x,n) = do
  (path,vs) <- build impl "" b >>= image
  unless (sort vs == sort (map show [1..n])) (Left (x ++ " repeats or drops a field"))
  pure (path,n)

-- Match in one direction. Distinct slots may agree. Occurrences of a
-- repeated slot must already refer to the same input symbol.
admits :: Image -> Image -> Bool
admits (path,vs) (expected,slots) =
  let assignments = zip slots vs
  in path == expected && length vs == length slots &&
     all (\(s,v) -> lookup s assignments == Just v) assignments

-- A client supplies valid edits. The provider has to preserve validity
-- when returning data and when supplying an argument to client code.
-- Walk the *inferred* signature, including curried and aliased exports.
checkExports :: Values -> [Builder] -> [(Path,String)] -> [Image] -> Ty -> Value -> Either String ()
checkExports impl builders labels patterns = outward "" "result" 1
  where
    outward :: String -> String -> Int -> Ty -> Value -> Either String ()
    outward scope path i (Bin "→" a b) (Function f) = do
      inputs <- inward (scope ++ "arg" ++ show i) a
      forM_ inputs $ \x -> f x >>= outward scope path (i+1) b
    outward scope path i (Bin "×" a b) (Pair x y) = do
      outward scope (path ++ ".first") i a x
      outward scope (path ++ ".second") i b y
    outward _ path _ (Bin "app" (Rigid 0) (U _)) v = do
      candidate@(tag,fields) <- image v
      let name = maybe "unknown alternative" id (lookup tag labels)
      unless (any (admits candidate) patterns) $
        Left (path ++ " cannot establish validity of " ++ unwords (name:fields))
    outward _ _ _ (U _) (Field _) = Right ()
    outward _ _ _ (U _) Opaque = Right ()
    outward _ _ _ (Atom "Bool") (Boolean _) = Right ()
    outward _ path _ _ _ = Left ("unsupported " ++ path ++ " in representation proof")

    inward key (U _) = Right [Field key]
    inward key (Bin "app" (Rigid 0) (U _)) = mapM (build impl (key ++ ".")) builders
    inward key (Bin "×" a b) = do
      xs <- inward (key ++ ".first") a
      ys <- inward (key ++ ".second") b
      pure [Pair x y | x <- xs, y <- ys]
    inward key t@(Bin "→" _ _) = (:[]) <$> callback key t
    inward _ _ = Left "unsupported input in representation proof"

    -- A callback can inspect its arguments even if its result is ignored.
    -- Opaque results carry no evidence of shared origin. A symbolic Boolean
    -- can enter conjunctions, whose operands are both checked.
    callback key (Bin "→" a b) = Right $ Function $ \x -> do
      -- A function passed to a callback can close over an earlier input.
      -- Its future arguments must be fresh relative to the capture.
      outward (key ++ ".") ("callback " ++ key ++ " argument") 1 a x
      callback (key ++ "'") b
    callback key (Atom "Bool") = Right (Boolean (All (Set.singleton [key])))
    callback _ (U _) = Right Opaque
    callback _ _ = Left "unsupported callback result in representation proof"
