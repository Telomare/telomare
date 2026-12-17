module Main where

import Control.Monad (forM, forM_, unless, void)
import Data.List (isInfixOf)
import Data.Maybe (fromMaybe)
import System.Directory (withCurrentDirectory)
import System.Environment (getArgs)
import System.FilePath ((</>))
import System.IO (BufferMode(LineBuffering), hSetBuffering, stdout)

import Core.Content (termId)
import Core.Value
import Generate (generateAssociated)
import Generated (withViews)
import Surface.Compile
import qualified Study as Check

compile :: String -> IO Compiled
compile name = compileFile (name ++ ".surface") >>= either fail pure

reject :: String -> String -> IO ()
reject name reason = do
  result <- compileFile (name ++ ".surface")
  case result of
    Left e | reason `isInfixOf` e -> putStrLn (name ++ " rejected for " ++ reason)
    Left e -> fail e
    Right _ -> fail (name ++ " unexpectedly accepted")

-- The same declarations pass ordinary interface checking and fail when
-- the provider must actually establish the stronger guarantee.
invalidClaims :: [(String,String,[String])]
invalidClaims =
  [ ("Constant","build after observe",
      ["implementation constant :: LayerIso (Tree Nat) where",
       "  observe = readTree",
       "  build _ = Leaf 42",
       "  layerOps = Tree.Layer.functor"])
  , ("MixedClaim","build after observe",
      ["out (Leaf n) = Tree.Layer.Leaf n","out (Node l r) = Tree.Layer.Node r l",
       "implementation mixed :: LayerIso (Tree a) where",
       "  observe = out","  build = direct","  layerOps = Tree.Layer.functor"])
  , ("MirrorClaim","canonical observe",
      ["out (Leaf n) = Tree.Layer.Leaf n","out (Node l r) = Tree.Layer.Node r l",
       "into (Tree.Layer.Leaf n) = Leaf n","into (Tree.Layer.Node l r) = Node r l",
       "implementation flipped :: Canonical (Tree a) where",
       "  observe = out","  build = into","  layerOps = Tree.Layer.functor"])
  ]

study :: String -> IO ()
study mode = do
  forM_ [("Trees","Tree"),("Sealed","Tree"),("Builder","Tree"),("Loops","Bit"),("Half","Stack")] $ \(m,t) -> do
    let path = m ++ ".input"
    src <- readFile path
    let generate = if t == "Tree" then withViews else generateAssociated
    generated <- either fail pure (generate t path src)
    writeFile (m ++ ".surface") generated
  let claim name reason
        | mode == "checked" = reject name ("cannot prove " ++ reason)
        | otherwise = void (compile name)
      client n src = writeFile (n ++ ".surface") (unlines (src ++ ["step (_, (s,i)) = (s,i)"]))
  claim "Half" "observe after build"
  forM_ invalidClaims $ \(n,reason,body) -> do
    client n (["import Trees","import Views",
               "direct (Tree.Layer.Leaf n) = Leaf n","direct (Tree.Layer.Node l r) = Node l r",
               "readTree (Leaf n) = Tree.Layer.Leaf n","readTree (Node l r) = Tree.Layer.Node l r"] ++ body)
    claim n reason
  let num = fromMaybe 0 . asNat
      total = sum . map num . fromListV
      fixtures = [("Matched",num),("Mixed",const 1),("LayerTrip",(+1) . num),
                  ("Handwritten",num),("Inverse",const 4),("Pruned",num),
                  ("Custom",const 42),("MirrorAlgebra",const 1),("Fixed",total),("SealedClient",total),
                  ("BuilderClient",total)]
  baseline <- readFile "baseline.id"
  results <- forM fixtures $ \(name,answer) -> do
    c <- compile name
    Check.exercise answer c
    let key = show (termId (cStep c))
    unless (name `notElem` ["Fixed","SealedClient"] || key == baseline)
      (fail (name ++ " changed the original fold"))
    putStrLn (name ++ " passed IR and Core")
    pure (name ++ " " ++ key)
  writeFile (mode ++ ".steps") (unlines results)
  forM_ ["MirrorFold","LoopsClient"] $ \name -> reject name "cannot bound the recursion"
  client "Leak" ["import Sealed","import Views","leak x = build Tree.recursive x"]
  reject "Leak" "does not supply Corecursive"
  client "Upgrade" ["import Sealed","import Views","bad x = roundTrip Tree.recursive x"]
  reject "Upgrade" "does not supply LayerIso"
  client "Private" ["import Sealed","import Views","bad = Tree.canonical"]
  reject "Private" "private name Tree.canonical"
  client "ReadBack" ["import Builder","import Views","bad x = observe Tree.corecursive x"]
  reject "ReadBack" "does not supply Recursive"
  client "HiddenWriter" ["import Sealed","import Views","bad = Tree.corecursive"]
  reject "HiddenWriter" "private name Tree.corecursive"

main :: IO ()
main = do
  hSetBuffering stdout LineBuffering
  dir:mode:cases <- getArgs
  report <- mapM Check.checkCase cases
  writeFile (dir </> (mode ++ ".txt")) (unlines report)
  putStrLn (mode ++ " ran " ++ show (length cases) ++ " existing cases")
  if mode == "baseline" then do
    c <- compile "experiments/base-functors/Named"
    writeFile (dir </> "baseline.id") (show (termId (cStep c)))
  else withCurrentDirectory dir (study mode)
