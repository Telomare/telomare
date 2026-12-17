module Main where

import Control.Monad (forM_, unless, when)
import Data.List (isInfixOf)
import Data.Maybe (fromMaybe)
import System.Directory (withCurrentDirectory)
import System.Environment (getArgs)
import System.FilePath ((</>))
import System.IO (BufferMode(LineBuffering), hSetBuffering, stdout)
import Core.Content (termId)
import Core.Value
import Generate (generateAssociated)
import Surface.Compile
import qualified Study as Check

compile :: String -> IO Compiled
compile name = compileFile (name ++ ".surface") >>= either fail pure

generate :: String -> IO ()
generate owner = do
  let file = owner ++ ".input"
      path = owner ++ ".surface"
  src <- readFile file
  output <- either fail pure (generateAssociated "Tree" file src)
  if owner == "Trees" then do
    expected <- readFile path
    unless (output == expected) (fail "stale Trees.surface")
  else writeFile path output

reject :: String -> String -> [String] -> IO ()
reject name reason src = do
  writeFile "Reject.surface" (unlines (src ++ ["step (_, (s,i)) = (s,i)"]))
  result <- compileFile "Reject.surface"
  case result of
    Left err | reason `isInfixOf` err -> putStrLn (name ++ " rejected as expected")
    Left err -> fail (name ++ ": " ++ err)
    Right _ -> fail (name ++ " unexpectedly accepted")

study :: String -> IO ()
study mode = do
  let access = mode /= "layers"
      bundle = mode == "bundle"
  mapM_ generate ["Trees","Hidden","ReadOnly"]
  when bundle (generate "Reader")
  let number = fromMaybe 0 . asNat
      total = sum . map number . fromListV
  named <- compile "Named"
  baseline <- readFile "named.id"
  unless (show (termId (cStep named)) == baseline) (fail "changed the original fold")
  Check.exercise total named
  let clients = ["Explicit"] ++ (if access then ["Views","ExplicitView"] else []) ++
                (if bundle then ["Bundled","BundledFix"] else [])
  forM_ clients $ \name -> do
    c <- compile name
    Check.same ("Named vs " ++ name) named c
    Check.exercise total c
  forM_ ["Reduction","Nested"] $ \name -> compile name >>= Check.exercise number
  reject "ambiguous partial application" "cannot determine carrier"
    ["import Trees","import Folds","mystery = fold Tree.Layer.functor"]
  reject "unrelated abstract carriers" "cannot determine carrier"
    ["bad :: (t -> Layer t a) -> (u -> Layer u a) -> t -> u -> Layer t a",
     "bad _ unwrap _ x = unwrap x"]
  reject "direct cast" "cannot unify Tree Nat with Fix"
    ["import Trees","cast :: Tree Nat -> Fix (Layer (Tree Nat))","cast x = x"]
  reject "wrong layer" "cannot unify Other"
    ["import Trees","import Folds","data Other r = Lit Nat | Pair r r",
     "bad :: Tree Nat -> Other (Tree Nat)","bad (Leaf n) = Lit n","bad (Node l r) = Pair l r",
     "total = fold Tree.Layer.functor bad"]
  reject "nonrecursive domain" "no visible layer for Nat"
    ["bad :: Layer Nat a -> Nat","bad _ = 0"]
  reject "hidden association" "no visible layer for Tree Nat"
    ["import Hidden","leak :: Layer (Tree Nat) Nat -> Nat","leak _ = 0"]
  reject "foreign association" "layer must belong to a local carrier"
    ["import Hidden","data Tree.Layer a r = Tree.Layer.Leaf a | Tree.Layer.Node r r"]
  reject "changed recursive position" "invalid layer"
    ["data Tree a = Leaf a | Node (Tree a) (Tree a)",
     "data Tree.Layer a r = Tree.Layer.Leaf a | Tree.Layer.Node r a"]
  reject "unchanged argument" "cannot bound the recursion"
    ["import Trees","import Folds","again x = Tree.Layer.Node x x",
     "add (Tree.Layer.Leaf n) = n","add (Tree.Layer.Node l r) = l + r",
     "test :: Tree Nat -> Nat","test = fold Tree.Layer.functor again add"]
  if access then do
    compile "Read" >>= Check.exercise ((+1) . number)
    compile "Liar" >>= Check.exercise (const 42)
    putStrLn "Read-only client succeeded. The deliberately invalid inverse returned 42."
    reject "unpublished writer" "private name Tree.embed" ["import ReadOnly","leak = Tree.embed"]
    reject "private structure" "no visible structure for Tree" ["import ReadOnly","leak = roll (structure Tree)"]
    reject "private constructor" "private name Leaf" ["import ReadOnly","leak (Leaf n) = n"]
    reject "wrong direction" "does not supply Corecursive"
      ["import Access","import ReadOnly","bad x = build reader x"]
  else reject "unextended interface" "expected only the carrier" ["import Access"]
  when bundle $ do
    reject "wrong layer functor" "cannot unify List with Tree.Layer"
      ["import Bundle","import Trees","implementation broken :: Recursive (Tree a) where",
       "  observe = Tree.project","  layerOps = listOps"]
    reject "stored functor" "cannot store Functor"
      ["import Trees","data Box = Box (Functor (Layer (Tree Nat)))"]
    reject "hidden operation name" "private name Tree.Layer.functor"
      ["import Reader","leak = Tree.Layer.functor"]

main :: IO ()
main = do
  hSetBuffering stdout LineBuffering
  dir:mode:cases <- getArgs
  checks <- mapM Check.checkCase cases
  writeFile (dir </> (mode ++ ".txt")) (unlines checks)
  putStrLn (mode ++ " checked " ++ show (length cases) ++ " existing cases")
  when (mode == "baseline") $ do
    c <- compile "experiments/base-functors/Named"
    writeFile (dir </> "named.id") (show (termId (cStep c)))
  when (mode /= "baseline") (withCurrentDirectory dir (study mode))
