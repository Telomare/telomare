module Main (main) where

import Control.Monad (forM_, unless)
import System.Environment (getArgs)
import Core.Value
import SourceBundle
import StepChecks
import Surface.Compile (cIR)
import Surface.Interp (interp)

-- Expected type trees, independent of the self-hosted representation.
data Type = Name String | Slot Int | App Type Type deriving (Eq,Show)

decode :: [(Int,Val)] -> (Type,[(Int,Val)])
decode ((83,n):xs) = (Name (decodeText n),xs)
decode ((84,i):xs) = (Slot (fromIntegral (spineLen (fstV i))),xs)
decode ((85,_):xs) = let (a,ys) = decode xs; (b,zs) = decode ys in (App a b,zs)
decode xs = error ("invalid type " ++ show (take 1 xs))

interface :: Val -> [(String,String,Type)]
interface = walk "" . map row . fromListV . sndV
  where
    walk _ [] = []
    walk _ ((80,v):xs) = walk (decodeText (sndV v)) xs
    walk n ((81,_):xs) = walk n xs
    walk n ((82,v):xs) = let (t,ys) = decode xs in (n,decodeText (sndV v),t):walk n ys
    walk _ xs = error ("invalid interface " ++ show (take 1 xs))

main :: IO ()
main = do
  compiled <- loadStep "self-host/InferMain.surface"
  options <- getArgs
  let run label input = do
        result <- either fail pure (interp (cIR compiled) (boundary zeroV input))
        unless (not (isZero result) && isZero (fstV result)) (fail (label ++ " invalid state"))
        pure (sndV result)
      accept name input = do
        result <- run name input
        unless (isZero (fstV result)) (fail (name ++ " " ++ diagnostic result))
        pure (interface result)
      requestFor src files = bundle "Root" (("Root",src):files) [("Prelude","")]
      invalid k src files = do
        result <- run src (requestFor src files)
        let tags = map (fst . row) (fromListV (sndV result))
        unless (fstV result == N 2 && tags == [80,k]) (fail (src ++ " " ++ diagnostic result))
      pair a b = App (App (Name ",") a) b
      arrow a b = App (App (Name "->") a) b
      nat = Name "Nat"
      tree = App (Name "Fix") (Name "List")
      input = pair (pair nat nat) (pair tree tree)
      simple = "step (_, (s,i)) = (i,s)"
  case options of
    [] -> do
      actual <- runBoth compiled simple (requestFor simple [])
      unless (interface actual == [("Root","step",arrow input (pair tree tree))]) (fail (diagnostic actual))
      let src = unlines ["import Types","import Shared","use x = case Box x of Box y -> keep y",
                         "step ((n,_),_) = let f x = use x in (f n,f True)"]
          files = [("Types","data Box a = Box a"),("Shared","keep :: a -> a; keep x = x")]
      api <- accept src (bundle "Root" (("Root",src):files) [("Prelude",""),("Shared","bad = unknown")])
      unless (("Root","step",arrow input (pair nat (Name "Bool"))) `elem` api &&
              ("Root","use",arrow (Slot 0) (Slot 0)) `elem` api) (fail (show api))
      invalid 54 "import Missing" []
      invalid 51 "import A; import A" [("A","")]
      invalid 53 "import A" [("A","import Root")]
      invalid 63 "import A; import B" [("A","x = 1"),("B","x = 2")]
      invalid 14 "import A; f = x" [("A","export (); x = 1")]
      invalid 14 "unused = missing; step = snd" []
      invalid 13 "f (x,x) = x" []
      invalid 43 "f x = x x" []
      invalid 60 "bad :: a -> a; bad _ = 0" []
      invalid 61 "f x = (x,\\y -> y)" []
      invalid 66 "data T a = C (List (T a))" []
      invalid 75 "f :: Bool -> Nat; f True = 1" []
      invalid 77 "data Tree = Leaf | Branch Tree Tree; bad = descend (structure Tree) visit; visit keep call (R (child,_)) x = child" []
      invalid 76 "interface Op a where\n  step :: a -> a" []
      invalid 79 "export (Edit, description); data Edit a = Set a; description = structure Edit" []
      let partial = "export (Secret, read); data Secret = A | B; read A = 0"
      _ <- accept partial (requestFor partial [])
      invalid 79 "export (Secret, read); data Secret = A | B; read v requires (case v of A -> True; B -> False); read A = 0" []
      invalid 79 "export (Box, structure Box); data Secret = A; data Box = Box Secret" []
      invalid 79 "export (make); data Hidden = Hidden; make = Hidden" []
      invalid 69 "interface I a where\n  op :: a -> a\nimplementation i :: I Nat where\n  bad x = x" []
      putStrLn "Checked module ordering, imports, data, polymorphism and rejection cases"
    names -> do
      files <- readSources "self-host"
      forM_ names $ \name -> do
        let sources = if name == "Prelude" then libraryFiles else files
        api <- accept name (bundle name sources libraryFiles)
        putStrLn (name ++ " inferred " ++ show (length api) ++ " public bindings")
