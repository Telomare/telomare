-- End-to-end checks. Use only the installed executable and source files.
module Typed (typedTests) where

import Control.Monad (forM_, replicateM, unless)
import Data.List (isInfixOf)
import System.Directory (copyFile,doesFileExist)
import System.Exit (ExitCode(..))
import System.FilePath ((</>),(<.>))
import System.Process (readProcessWithExitCode)

typedTests :: FilePath -> IO ()
typedTests dir = do
  let example name = "examples/surface" </> name <.> "surface"
      scratch name = dir </> name <.> "surface"
      call args stdin = readProcessWithExitCode "newlang" args stdin
      success args stdin = do
        (code,out,err) <- call args stdin
        unless (code == ExitSuccess) (fail (show args ++ ": " ++ err))
        pure out
      program file input expected = forM_ ["arena","interpreter"] $ \backend -> do
        out <- success ["run",file,"--backend",backend] input
        unless (out == expected) (fail (show (file,backend,out,expected)))
      api file expected = do
        out <- success ["types",file] ""
        unless (all (`isInfixOf` out) expected) (fail ("expected " ++ show expected ++ " in " ++ out))
      fixture name body = writeFile (scratch name) (unlines body)
      reject name body message = do
        fixture name body
        (code,_,err) <- call ["check",scratch name] ""
        unless (code == ExitFailure 1 && message `isInfixOf` err)
          (fail (name ++ " expected rejection mentioning " ++ message ++ ", got " ++ show (code,err)))
      accept name body = do
        fixture name body
        success ["check",scratch name] "" >>= \out -> unless (out == "ok\n") (fail out)
  forM_ ["Equality","Transform","Private","Edits","Every"] $ \n ->
    copyFile (example n) (scratch n)
  api "lib/Prelude.surface" ["head : NonEmpty a -> a","headMaybe : List a -> Maybe a",
                             "quotRem : Nat -> Nat -> Maybe (Nat, Nat)",
                             "map : (a -> b) -> List a -> List b","sortOn : (a -> Nat) -> List a -> List a"]
  program (example "Change") "(1,3)\n(2,3)\n(3,3)\n" "2\n1\n(1, 1)\n"
  reject "WrongWire" ["wire Output = List Absent"] "unknown domain Absent"
  accept "ValidLaws" ["law identity n = id n == n","law closed = null []"]
  reject "FalseLaw" ["law false n = n == n + 1"] "postcondition"
  reject "FalseClosed" ["law wrong = False"] "postcondition"
  reject "NotBoolean" ["law wrong n = n + 1"] "cannot unify"
  reject "PartialLaw" ["law unsafe = 1 % 0 == 0"] "expected Positive"
  reject "NoEvidence" ["law unknown f n = f n == n"] "cannot prove"
  reject "EmptyHead" ["step _ = (0,head [])"] "expected NonEmpty"
  reject "FreshCallback" ["use rank x requires rank x < 5","use rank x = x"] "cannot prove"
  let lists = concat [replicateM n [0,1,2 :: Int] | n <- [0..3]]
  program "test/prelude/Properties.surface" (unlines (map show lists)) (unlines (map (const "1") lists))
  program "test/prelude/Examples.surface" "0\n1\n9\n10\n42\n123\n" (concat (replicate 6 "1\n"))
  api (example "Compare") ["equalEdit : (a -> b -> Bool) -> Edit a -> Edit b -> Bool",
                          "checkFields : Nat -> Nat -> (Bool, Bool)"]
  api (example "Lists") ["heads : List (NonEmpty a) -> List a",
                         "divisors : List Positive -> List Bool"]
  api (example "Tree") ["sameTree : (a -> b -> Bool) -> Tree a -> Tree b -> Bool"]
  api (example "Gcd") ["gcd decreasing argument 2"]
  exposed <- success ["types",example "Private"] ""
  unless ("type Edit a" `isInfixOf` exposed && not (any (`isInfixOf` exposed) ["Change","structure","Idle"]))
    (fail exposed)
  program (example "Main") "(1,3)\n(2,3)\n(3,3)\n0\n" "2\n1\n(1, 1)\n1\n"
  program (example "Tree") "3\n1\n" "(2, 1)\n(2, 0)\n"
  program (example "Gcd") "(9,6)\n(21,14)\n0\n" "3\n7\n0\n"
  program (example "Measured") "(9,6)\n(21,14)\n0\n" "3\n7\n0\n"
  program (example "Lists") "0\n3\n" "[0, 0, 2]\n[1, 3, 2]\n"
  program (example "Client") "1\n3\n" "2\n(1, 1)\n"
  _ <- success ["build",example "Main","-o",dir] ""
  forM_ ["Main.core","Main.cost.core"] $ \f ->
    doesFileExist (dir </> f) >>= \ok -> unless ok (fail ("missing " ++ f))
  program (dir </> "Main.core") "(1,3)\n" "2\n"
  (code,out,cost) <- call ["run",example "Main","--backend","interpreter","--measure","--cost"] "(1,3)\n"
  unless (code == ExitSuccess && out == "2\n" && all (`isInfixOf` cost) ["bound:", "measured:"])
    (fail (show (code,out,cost)))
  accept "Generic" ["import Transform","data Packet a b = Empty | One a | Two a b",
                    "change = transform (structure Packet)"]
  api (scratch "Generic") ["(a -> b) -> (c -> d) -> Packet a c -> Packet b d"]
  accept "Visibility" ["export (Box, structure Box, box)", "data Box a = Box a","box = Box"]
  accept "Visible" ["import Visibility","import Every",
                    "check = every (structure Box) (\\x -> x > 0)",
                    "test n = roll (structure Box) (layer (structure Box) (box n))",
                    "step (_, (s,i)) = (s,check (test (readNat 0 i)))"]
  program (scratch "Visible") "0\n1\n" "0\n1\n"
  reject "Invisible" ["import Visibility","inspect (Box x) = x"] "private name Box"
  accept "Unsealed" ["export (Box, constructor Box)", "data Box a = Box a"]
  accept "Pattern" ["import Unsealed","get (Box x) = x"]
  accept "Scoped" ["pick :: a -> a -> a","pick x y = let keep z = z in keep x",
                   "both = (pick 1 2, pick True False)"]
  accept "Guard" ["quotient :: Nat -> Nat -> Nat", "quotient a b requires b > 0", "quotient a b = a / b"]
  accept "Guarded" ["q :: Nat -> Nat", "q n = if n > 0 then 10 % n else 0"]
  accept "Conditional" ["first (x:_) = x","pick b xs d = if b then first xs else d",
                        "use xs d = pick (nonempty xs) xs d", "closed = pick False [] 0"]
  api (scratch "Conditional") ["pick : Bool -> List a -> a -> a",
                               "pick b xs d requires (b implies nonempty xs)"]
  accept "Head" ["first :: NonEmpty a -> a","first (x:_) = x"]
  accept "Match" ["data Opt a = None | Some a","first (Some x) = x"]
  api (scratch "Match") ["first requires a match on (Some x)"]
  let ambiguous = ["forget = derive empty both choice named","empty _ = 0","both _ _ _ = 0",
                   "choice _ _ _ = 0","named _ f = f"]
  accept "Explicit" ("forget :: a -> Nat":ambiguous)
  reject "Ambiguous" ambiguous "ambiguous structural operation"
  reject "Opacity" ["pick :: a -> a -> a", "pick x y = if x then x else y"] "abstract"
  reject "Capture" ["pick x y = let f a = y in (f 0 + 1, if f False then x else x)"] "cannot unify"
  reject "Leak" ["import Private","inspect = structure Edit"] "no visible structure"
  reject "Ctor" ["import Private","inspect (Write x) = x"] "private name Write"
  reject "Hidden" ["export (expose)","data Secret = A | B","expose = A"] "private domain"
  reject "PrivateGuard" ["export (divide)", "hidden n = n > 2",
                         "divide n m = if hidden n then 10 % m else 0"] "private name in public contract"
  reject "PrivateMatch" ["export (Secret, read)", "data Secret = A | B",
                         "read A = 0"] "private constructor"
  reject "BadPost" ["pick x y ensures \\r -> r > 0", "pick x y = x + y"] "postcondition"
  reject "HiddenShape" ["export (Edit, description)","data Edit a = Set a",
                        "description = structure Edit"] "structure escapes"
  reject "BadField" ["import Edits","import Every","divides n = 12 % n == 0",
                     "allDivide = every (structure Edit) divides","bad = allDivide (Replace 3 0)"] "expected Positive"
  reject "BadList" ["first (x:_) = x","heads = map first","bad = heads [[1],[]]"] "expected NonEmpty"
  reject "Impossible" ["bad x = x % 0"] "expected Positive"
  reject "Uncalled" ["bad :: Nat -> Nat","bad x = 12 % (x - 1)","step (_, (s,_)) = (s,bad 2)"] "cannot prove"
  reject "Callback" ["use :: (Nat -> Bool) -> Nat -> Nat",
                     "use f n = if f n then 0 else 10 % n",
                     "step (_, (s,_)) = (s,use (\\x -> True) 0)"] "cannot prove"
  reject "Loop" ["loop x = loop x"] "cannot bound"
  reject "Store" ["bad = (id,0)"] "cannot store"
  reject "Raw" ["step (_, (s,x)) = (s,x + 1)"] "cannot unify"
  reject "Child" ["data Tree = Leaf | Branch Tree Tree",
                  "bad = descend (structure Tree) visit","visit keep call layer x = call Leaf x"] "abstract"
  reject "Escape" ["data Tree = Leaf | Branch Tree Tree",
                   "bad = descend (structure Tree) visit","visit keep call (R (child,_)) x = child"] "escapes"
  reject "Cycle" ["import Cycle"] "cyclic import"
  reject "Incomplete" ["only :: Bool -> Nat","only True = 1"] "non-exhaustive"
