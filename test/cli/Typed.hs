-- End-to-end checks. Use only the installed executable and source files.
module Typed (typedTests, typedTestsWith, Expectation(..)) where

import Control.Monad (forM_, replicateM, unless)
import qualified Data.Graph as Graph
import Data.List (intercalate, isInfixOf, sort, subsequences)
import System.Directory (copyFile)
import System.Exit (ExitCode(..))
import System.FilePath ((</>),(<.>),takeBaseName)
import System.Process (readProcessWithExitCode)

data Expectation = Accept | Reject Int String | Stream String String

typedTests :: FilePath -> IO ()
typedTests = typedTestsWith run
  where
    run file (Stream input expected) = do
      (code,out,err) <- readProcessWithExitCode "telomare" ["stream",file] input
      unless (code == ExitSuccess && out == expected) (fail (show (file,out,err,expected)))
    run file Accept = do
      (code,out,err) <- readProcessWithExitCode "telomare" ["check",file] ""
      unless (code == ExitSuccess && out == "ok\n") (fail (show (file,code,out,err)))
    run file (Reject tag message) = do
      (code,_,err) <- readProcessWithExitCode "telomare" ["check",file] ""
      let diagnostic = "(" ++ show tag ++ ")"
          name = takeBaseName file
      unless (code == ExitFailure 1 && (name ++ ":") `isInfixOf` err && diagnostic `isInfixOf` err)
        (fail (name ++ " expected rejection " ++ diagnostic ++ " for " ++ message ++ ", got " ++ show (code,err)))

-- Observe each source while its sibling files are still in scope.
-- Some cases reuse a file name with different definitions.
typedTestsWith :: (FilePath -> Expectation -> IO ()) -> FilePath -> IO ()
typedTestsWith observe dir = do
  let example name = "examples/surface" </> name <.> "tel"
      scratch name = dir </> name <.> "tel"
      call args stdin = readProcessWithExitCode "telomare" args stdin
      success args stdin = do
        (code,out,err) <- call args stdin
        unless (code == ExitSuccess) (fail (show args ++ ": " ++ err))
        pure out
      program file input expected = observe file (Stream input expected)
      api file expected = do
        out <- success ["types",file] ""
        unless (all (`isInfixOf` out) expected) (fail ("expected " ++ show expected ++ " in " ++ out))
      fixture name body = writeFile (scratch name) (unlines body)
      -- Keep the reference compiler's explanation for the parity suite.
      -- The CLI reports a stable diagnostic number and module location.
      reject tag name body message = fixture name body >> observe (scratch name) (Reject tag message)
      accept name body = fixture name body >> observe (scratch name) Accept
  forM_ ["Equality","Transform","Private","Edits","Every"] $ \n ->
    copyFile (example n) (scratch n)
  api "lib/Prelude.tel" ["head : NonEmpty a -> a","headMaybe : List a -> Maybe a",
    "quotRem : Nat -> Nat -> Maybe (Nat, Nat)",
    "map : (a -> b) -> List a -> List b","sortOn : (a -> Nat) -> List a -> List a",
    "interface Monoid a extends Semigroup a, UnitalMagma a",
    "productMonoid : Monoid a -> Monoid b -> Monoid (a, b)",
    "interface Traversable t extends Functor t, Foldable t",
    "sequenceA : Traversable f -> Applicative g -> f (g a) -> g (f a)",
    "foldMapWith : Foldable f -> Monoid a -> (b -> a) -> f b -> a",
    "sumWith : Foldable f -> f Nat -> Nat","minimumWith : Foldable f -> TotalOrder a -> f a -> Maybe a",
    "sortOnWith : TotalOrder a -> (b -> a) -> List b -> List b",
    "least : TotalOrder a -> a -> a -> a","addition : CommutativeMonoid Nat",
    "listOps : Collection List","maybeOps : Collection Maybe","eitherOps : TraversableMonad (Either a)"]
  program (example "Change") "(1,3)\n(2,3)\n(3,3)\n" "2\n1\n(1, 1)\n"
  reject 64 "WrongWire" ["wire Output = List Absent"] "unknown domain Absent"
  accept "ValidLaws" ["law identity n = id n == n","law closed = null []"]
  reject 99 "FalseLaw" ["law false n = n == n + 1"] "postcondition"
  reject 99 "FalseClosed" ["law wrong = False"] "postcondition"
  fixture "UnusedConstant" ["unused = assert (\\n -> n == 0) 42"]
  (unusedCode,_,unusedError) <- call ["types",scratch "UnusedConstant"] ""
  unless (unusedCode == ExitFailure 1 && "cannot prove" `isInfixOf` unusedError)
    (fail "interface checking skipped an unused closed binding")
  reject 99 "NotBoolean" ["law wrong n = n + 1"] "cannot unify"
  reject 93 "PartialLaw" ["law unsafe = 1 % 0 == 0"] "expected Positive"
  reject 99 "NoEvidence" ["law unknown f n = f n == n"] "cannot prove"
  api "lib/Algebra.tel" ["interface Field a extends DivisionRing a, IntegralDomain a",
    "law reciprocalRight x requires x !== empty","interface BooleanAlgebra a",
    "interface AbelianGroup a","interface Quasigroup a","interface LieRing a",
    "dot : NonUnitalSemiring a -> List a -> List a -> Maybe a"]
  api "lib/AlgebraInstances.tel" ["bits : Field Bool","naturals : CommutativeSemiring Nat",
    "reachability : KleeneAlgebra Bool","logic : BooleanAlgebra Bool",
    "matrices : Semiring ((Nat, Nat), (Nat, Nat))"]
  program (example "Polynomial") "0\n1\n2\n3\n" "(1, 1)\n(6, 0)\n(17, 1)\n(34, 0)\n"
  program (example "Fibonacci") "0\n1\n2\n3\n5\n8\n10\n" "0\n1\n1\n2\n5\n21\n55\n"
  program "test/prelude/AlgebraChecks.tel" "0\n1\n2\n3\n4\n5\n6\n7\n" (concat (replicate 8 "1\n"))
  api "lib/Functional.tel" ["fmap : Functor f -> (a -> b) -> f a -> f b",
    "law identity xs = fmap id xs === xs",
    "law composition p q xs = fmap q (fmap p xs) === fmap (compose q p) xs",
    "bind : Monad f -> f a -> (a -> f b) -> f b",
    "traverse : Traversable f -> Applicative g -> (a -> g b) -> f a -> g (f b)",
    "duplicate : Comonad f -> f a -> f (f a)",
    "interface MonadPlus m extends Monad m, Alternative m"]
  api "lib/FunctionalInstances.tel" ["identityOps : IdentityOps Identity"]
  program (example "Traverse") "0\n1\n2\n" "(8, 0)\n(8, 3)\n(8, 6)\n"
  let functional body = "import Functional":body
  accept "Box" (functional ["data Box a = Box a",
    "implementation box :: Functor Box where","  fmap = deriveMap (structure Box)",
    "bothMaps :: Functor f -> f Nat -> (f Bool, f Nat)",
    "bothMaps d x = (fmap d odd x, fmap d succ x)",
    "unbox (Box x) = x",
    "step (_, (s,i)) = (s,both unbox unbox (bothMaps box (Box (readNat 0 i))))"])
  program (scratch "Box") "0\n1\n" "2\n(1, 2)\n"
  accept "Nested" (functional ["nested f g h = fmap f (fmap g h)",
    "law identity f g x = nested f g id x === x",
    "law fuse f g p q x = nested f g q (nested f g p x) === nested f g (compose q p) x",
    "law parent f p q x = fmap (f :: Monad t) q (fmap f p x) === fmap f (compose q p) x"])
  api (scratch "Nested") ["nested : Functor f -> Functor g -> (a -> b) -> f (g a) -> f (g b)"]
  reject 65 "KindMismatch" (functional ["bad :: Functor f -> f -> f Nat","bad d x = fmap d id x"])
    "both a constructor and a type"
  api "lib/Composition.tel" ["Compose : f (g a) -> Compose f g a",
    "composeFunctor : Functor f -> Functor g -> Functor (Compose f g)",
    "composeTraversable : Traversable f -> Traversable g -> Traversable (Compose f g)",
    "productFunctor : Functor f -> Functor g -> Functor (Product f g)"]
  program (example "Composed") "0\n2\n" "([1, 4], 5)\n([3, 4], 7)\n"
  api "lib/Recursion.tel" ["embed : f (Fix f) -> Fix f", "project : Fix f -> f (Fix f)",
    "observe : Recursive a -> a -> Layer a a", "build : Corecursive a -> Layer a a -> a",
    "layerOps : Recursive a -> Functor (Layer a)", "fixed : Functor f -> LayerIso (Fix f)",
    "interface LayerIso t extends Recursive t, Corecursive t",
    "law treeRoundTrip x = build (observe x) === x","law layerRoundTrip y = observe (build y) === y",
    "fixWriter : Corecursive (Fix f)", "cata : Recursive a -> (Layer a b -> b) -> a -> b",
    "para : Recursive a -> (Layer a (a, b) -> b) -> a -> b",
    "cataWith : Functor f -> (a -> f a) -> (f b -> b) -> a -> b",
    "paraWith : Functor f -> (a -> f a) -> (f (a, b) -> b) -> a -> b"]
  api (example "Expressions") ["total : Fix ExprNode -> Nat"]
  program (example "Expressions") "0\n[2,3,4]\n[(1,2),5]\n" "0\n9\n5\n"
  fixture "OriginalChild" ["import Recursion",
    "data Bin r = Leaf Nat | Node r r",
    "mapBin _ (Leaf n) = Leaf n", "mapBin h (Node x y) = Node (h x) (h y)",
    "implementation binOps :: Functor Bin where", "  fmap = mapBin",
    "tip (PackFix (Leaf n)) = n", "tip _ = 0",
    "score (Leaf n) = n", "score (Node (l,x) (_,y)) = tip l + x + y",
    "sample n = embed (Node (embed (Leaf n)) (embed (Leaf 2)))",
    "step (_, (s,i)) = (s, para (fixed binOps) score (sample (readNat 0 i)))"]
  program (scratch "OriginalChild") "0\n4\n" "2\n10\n"
  reject 65 "FixKind" ["bad :: Fix Nat -> Nat", "bad _ = 0"] "expected a unary data constructor"
  reject 65 "FixIndex" ["bad :: Fix Fix -> Nat", "bad _ = 0"] "expected a unary data constructor"
  reject 61 "FixFunction" ["data Tag a r = Tag a", "bad :: Fix (Tag (Nat -> Nat)) -> Nat",
    "bad _ = 0"] "cannot store Nat -> Nat"
  reject 61 "FixStatic" ["data Tag a r = Tag a", "step (_, (s,i)) = (s, PackFix (Tag listOps))"]
    "cannot store Collection List"
  accept "FixTree" ["import Recursion", "step (_, (s,i)) = (s, project i)"]
  reject 64 "RemovedDomain" ["f :: Raw -> Raw","f x = x"] "unknown domain Raw"
  reject 14 "RemovedOperation" ["step (_, (s,i)) = (s,rawAdd s i)"] "unknown or private name rawAdd"
  reject 60 "NoRefinement" ["step (_, (s,i)) = (s,if isNumeral i then i + 1 else 0)"] "cannot unify"
  reject 60 "StateChange" ["import Boundary", "step = numbers (\\s i -> (True,i))"] "cannot unify Bool with Nat"
  program (example "CheckedCounter") "2\n3\n(1,0)\n5\n" "2\n5\n5\n10\n"
  reject 60 "FixImplicit" ["data Box r = Box r", "bad :: Fix Box -> Box (Fix Box)", "bad x = x"]
    "cannot unify Fix Box with Box (Fix Box)"
  reject 60 "FixMismatch" ["data Box r = Box r", "data Other r = Other r",
    "bad :: Fix Box -> Fix Other", "bad x = x"] "cannot unify Box with Other"
  reject 75 "FixPartial" ["depth :: Fix Maybe -> Nat", "depth (PackFix Nothing) = 0"]
    "non-exhaustive patterns"
  reject 90 "FixLoop" ["data Id r = Id r", "depth :: Fix Id -> Nat",
    "depth (PackFix (Id x)) = 1 + depth x"] "no argument gets structurally smaller"
  let composition body = "import Composition":body
  accept "Layers" (composition
    ["implementation ready :: Functor (Compose List Maybe) where",
     "  fmap = fmap (composeFunctor listOps maybeOps)",
     "law unit xs = fmap ready id xs === xs",
     "law nested m n o xs = fmap (composeFunctor m (composeFunctor n o)) id xs === xs",
     "law same m n h x = fmap (composeFunctor (m :: Traversable f) n) h x === fmap (composeFunctor m n) h x",
     "law inherited m n p q xs = fmap (composeTraversable m n) q (fmap (composeTraversable m n) p xs)",
     "  === fmap (composeTraversable m n) (compose q p) xs",
     "ops = composeFunctor (composeFunctor listOps maybeOps) (eitherOps :: TraversableMonad (Either Nat))",
     "rows :: Compose (Compose List Maybe) (Either Nat) Nat",
     "rows = Compose (Compose [Just (Right 1), Nothing])",
     "answer = fmap ops succ rows"])
  api (scratch "Layers") ["answer : Compose (Compose List Maybe) (Either Nat) Nat"]
  accept "DerivedLayer" (composition
    ["built :: Functor f -> Functor g -> Functor (Compose f g)","built x y = implementation",
     "  fmap h = deriveMap (structure Compose) (fmap x (fmap y h))"])
  accept "ForwardKinds" ["data Wrapped f a = Wrapped (Later f a)","data Later f a = Later (f a)",
    "wrap :: f a -> Wrapped f a","wrap xs = Wrapped (Later xs)",
    "out :: Wrapped (Either Nat) Bool","out = wrap (Right True)"]
  accept "HiddenLayer" ["export (Hidden, wrap, project, hiddenFunctor)",
    "data Hidden f a = Hidden (f a)","wrap = Hidden","project (Hidden x) = x",
    "hiddenFunctor :: Functor f -> Functor (Hidden f)","hiddenFunctor m = implementation",
    "  fmap h (Hidden x) = Hidden (fmap m h x)"]
  accept "UseLayer" ["import HiddenLayer","xs :: Hidden List Nat","xs = wrap [1,2]",
    "law unit m x = fmap (hiddenFunctor m) id x === x",
    "step (_, (s,_)) = (s,project (fmap (hiddenFunctor listOps) succ xs))"]
  program (scratch "UseLayer") "0\n" "[2, 3]\n"
  reject 99 "LeakLayer" ["import HiddenLayer","builder :: Functor f -> Functor (Hidden f)",
    "builder m = implementation","  fmap h x = wrap (fmap m h (project x))"] "law builder.identity"
  reject 65 "MixedSlots" ["data Bad f a = Bad f (f a)"] "both a constructor and a type"
  reject 65 "BinarySlot" ["data Bad f a b = Bad (f a b)"] "exactly one argument"
  reject 65 "NotAConstructor" (composition ["bad :: Compose Nat List Bool","bad = Compose [True]"])
    "unary data constructor"
  reject 65 "WrongFinalSlot" ["data H f = H (f Nat)","bad :: Functor H -> Nat","bad _ = 0"]
    "unary data constructor"
  reject 60 "SplitConstructorSlot" ["data F a f = F (f a)","g m = fmap m id (F [1])"]
    "trailing ordinary type"
  reject 66 "StaticField" (composition ["data Bad a = Bad (Compose (Either (Functor List)) Maybe a)"])
    "cannot store"
  reject 60 "LostLayer" (composition ["make :: Functor f -> Functor g -> Functor (Compose f g)",
    "make m n = implementation","  fmap h (Compose x) = Compose (fmap n (fmap m h) x)"])
    "cannot unify"
  reject 99 "SwapLayer" (composition ["make :: Functor f -> Functor (Product f f)",
    "make m = implementation","  fmap h (Product x y) = Product (fmap m h y) (fmap m h x)"])
    "law make.identity"
  reject 99 "CrossLayer" (composition
    ["law mix m n h xs = fmap (composeFunctor m n) h xs === fmap (composeFunctor n m) h xs"])
    "cannot prove mapping equation"
  reject 99 "WeakenedMap" ["interface Weak f where","  act :: (a -> b) -> f a -> f b",
    "  law noop x = act id x === x","build :: Weak f -> Functor f","build m = implementation",
    "  fmap = act m"] "law build.composition"
  reject 60 "SpecializedLayer" ["keep :: Functor f -> Functor g -> Functor f",
    "keep m n = implementation","  fmap h xs = fmap m (\\x -> h 0) xs"] "abstract"
  let layerTree args = ["data Tree f a = Tip (f a) | Fork (Tree f a) (Tree f a)",
        "walk :: Functor f -> Functor f -> (a -> b) -> Tree f a -> Tree f b",
        "walk m n h (Tip x) = Tip (fmap m h x)",
        "walk m n h (Fork x y) = Fork (walk " ++ args ++ " h x) (walk m n h y)",
        "tree :: Functor f -> Functor f -> Functor (Tree f)","tree m n = implementation",
        "  fmap = walk m n"]
  accept "LayerTree" (layerTree "m n")
  reject 99 "ChangedLayer" (layerTree "n m") "recursive mapping changed its implementation arguments"
  reject 65 "MixedKinds" (functional ["import Monoid","interface Bad f extends Functor f, Monoid f"])
    "different parameter kind"
  reject 65 "AppliedCarrier" (functional ["implementation bad :: Functor (Maybe Nat) where",
    "  fmap = fmapMaybe"]) "unary data constructor"
  reject 60 "NumericMap" (functional ["implementation bad :: Functor Maybe where",
    "  fmap f _ = Just (f 0)"]) "abstract"
  reject 60 "Endomorphic" (functional ["implementation bad :: Functor Maybe where",
    "  fmap _ xs = xs"]) "abstract"
  reject 60 "SpecialError" (functional ["implementation bad :: Functor (Either e) where",
    "  fmap _ _ = Left 0"]) "abstract"
  reject 60 "SpecialTraversal" (functional ["implementation bad :: Traversable List where",
    "  fmap = map","  foldRight = foldr","  traverse _ = traverseMaybe"]) "abstract"
  reject 60 "WrongConstructor" (functional ["import FunctionalInstances","bad = fmap maybeOps id [1]"])
    "cannot unify"
  reject 60 "FixedArgument" (functional ["bad :: Functor (Either Nat) -> Either Bool Nat -> Either Bool Nat",
    "bad d x = fmap d succ x"]) "cannot unify"
  reject 61 "FunctionData" (functional ["import FunctionalInstances","bad = fmap maybeOps const (Just 1)"])
    "cannot store"
  reject 68 "ConstructorEquation" (functional ["interface Bad f extends Functor f where",
    "  law refl x = x === x"]) "expected identity or composition"
  reject 99 "BrokenIdentity" (functional ["implementation lose :: Functor Maybe where",
    "  fmap _ _ = Nothing"]) "law lose.identity"
  reject 99 "BrokenListMap" (functional ["implementation lose :: Functor List where",
    "  fmap _ _ = []"]) "law lose.identity"
  -- A postcondition must be checked independently of structural induction.
  let mapping contract =
        ["transform f xs " ++ contract,
         "transform _ [] = []", "transform f (x:xs) = f x : transform f xs",
         "implementation mapped :: Functor List where", "  fmap = transform"]
  accept "MapPost" (mapping "ensures \\ys -> length ys == length xs")
  reject 98 "MapBadPost" (mapping "ensures \\ys -> length ys == length xs + 1") "postcondition"
  reject 97 "MapRestricted" (mapping "requires nonempty xs") "law mapped.identity"
  reject 99 "InheritedMap" (functional ["import FunctionalInstances",
    "implementation lose :: Traversable List where","  fmap _ _ = []",
    "  foldRight = foldr","  traverse = traverseList"]) "law lose.identity"
  let tree left right = functional ["data Tree a = Tip a | Fork (Tree a) (Tree a)",
        "walk f (Tip x) = Tip (f x)",
        "walk f (Fork l r) = Fork (walk f " ++ left ++ ") (walk f " ++ right ++ ")",
        "implementation trees :: Functor Tree where","  fmap = walk"]
  accept "Trees" (tree "l" "r")
  accept "Rows" (functional ["import FunctionalInstances","data Rows a = Rows (List (Maybe a))",
    "implementation rows :: Functor Rows where",
    "  fmap f (Rows xs) = Rows (fmap lists (fmap maybeOps f) xs)",
    "implementation lists :: Functor List where","  fmap f xs = map f xs"])
  accept "Delegation" (functional ["import FunctionalInstances",
    "implementation lists :: Functor List where","  fmap = fmap listOps",
    "law unchanged xs = fmap lists id xs === xs"])
  reject 69 "CircularMapping" (functional ["implementation loop :: Functor List where",
    "  fmap f xs = fmap loop f xs"]) "law loop.identity"
  accept "InheritedComposition" (functional
    ["law good d p q xs = fmap (d :: Traversable t) q (fmap d p xs) === fmap d (\\x -> q (p x)) xs"])
  reject 99 "Mirror" (tree "r" "l") "law trees.identity"
  reject 99 "DupChild" (tree "l" "l") "law trees.identity"
  reject 99 "Interchange" (functional ["law mix m n p xs = fmap m p xs === fmap n p xs"])
    "cannot prove mapping equation"
  reject 99 "ShadowIdentity" (functional ["id _ = 0","law wrong m xs = fmap m id xs === xs"])
    "cannot prove mapping equation"
  let actions = ["interface Action t where","  act :: (x -> y) -> t x -> t y",
        "  law noop v = v === act id v"]
      through = "  law through v g f = act (compose g f) v === act g (act f v)"
      fusion = "law fuse t p q v = act t q (act t p v) === act t (compose q p) v"
  accept "Actions" (actions ++ [through,"implementation option :: Action Maybe where",
    "  act = fmapMaybe",fusion])
  let pointwise = "law pointwise m p q = compose (act m q) (act m p) === act m (compose q p)"
  accept "InheritedAction" (actions ++ [through,"interface Child t extends Action t",
    "law unchanged m = act (m :: Child t) id === id",pointwise])
  reject 99 "NoPointwiseComposition" (actions ++ [pointwise]) "cannot prove mapping equation"
  reject 99 "MissingComposition" (actions ++ [fusion]) "cannot prove mapping equation"
  reject 99 "MissingIdentity" (functional (take 2 actions ++ [through,
    "implementation lose :: Action List where","  act _ _ = []",
    "implementation lists :: Functor List where","  fmap = act lose"])) "law lists.identity"
  reject 68 "MalformedComposition" (actions ++
    ["  law wrong v g f = act (compose f g) v === act g (act f v)"]) "expected identity or composition"
  reject 99 "BadComposition" (take 2 actions ++ [through,"data Duo a = Duo a a",
    "implementation swap :: Action Duo where","  act f (Duo x y) = Duo (f y) (f x)"])
    "law swap.through"
  api "lib/Order.tel" ["le : PartialOrder a -> a -> a -> Bool",
    "interface TotalOrder a extends PartialOrder a","law antisymmetric"]
  let order body = "import Order":body
      policy body = order ["implementation candidate :: TotalOrder Nat where","  le x y = " ++ body]
  reject 99 "PartialOnly" (policy "x == y") "candidate.total"
  reject 99 "Ties" (policy "x % 2 <= y % 2") "candidate.antisymmetric"
  reject 99 "CycleOrder" (policy "x == y || (x == 0 && y == 1) || (x == 1 && y > 1) || (x > 1 && y == 0) || (x > 1 && y > 1 && x <= y)")
    "candidate.transitive"
  reject 99 "StrictOrder" (policy "x < y") "candidate.reflexive"
  reject 68 "WrongSort" ["interface Relation a where","  rel :: a -> a -> Bool",
    "  law mixed x = rel x x === x"] "Boolean observation"
  reject 99 "BoolAsCarrier" (order [
    "law wrong m x requires le (m :: TotalOrder Bool) x x === True = x !== True"]) "cannot prove equation"
  reject 99 "TooWeak" (order ["pick :: PartialOrder a -> a -> a -> a",
    "pick m x y = if le m x y then x else y",
    "law wrong m x y = pick m x y === pick m y x"]) "cannot prove equation"
  reject 72 "ForgedOrder" (order ["wrong = least (<) 0 1"]) "cannot unify"
  accept "Transitive" (order [
    "law both m x y requires le m x y === True, le m y x === True = x === y"])
  program (example "Lawful") "1\n2\n3\n4\n" "(2, 1, 2)\n(3, 2, 2)\n(4, 2, 3)\n(5, 2, 4)\n"
  accept "Distribute" ["law square x y = (x + y) * (x + y) == x*x + 2*x*y + y*y"]
  reject 99 "NotLinear" ["law wrong x y = (x + y)*(x + y) == x*x + y*y"] "cannot prove"
  let algebra body = "import Algebra":body
  accept "GuardedInverse" (algebra [
    "law undo f x y requires y !== empty f = times f (times f x y) (reciprocal f y) === x"])
  reject 99 "UnconditionalInverse" (algebra [
    "law wrong f x = times f x (reciprocal f x) === one f"]) "cannot prove equation"
  reject 99 "WrongGuard" (algebra [
    "law wrong f x y requires y !== empty f = times f x (reciprocal f x) === one f"])
    "cannot prove equation"
  reject 99 "MissingHypothesis" (algebra [
    "law wrong d x y requires x !== empty (d :: Domain a) = times d x y !== empty d"])
    "cannot prove equation"
  reject 99 "TrivialDomain" (algebra ["implementation trivial :: IntegralDomain Unit where",
    "  empty = ()","  combine _ _ = ()","  inverse = id","  one = ()","  times _ _ = ()"])
    "law trivial.nontrivial"
  reject 99 "BrokenField" (algebra ["implementation bad :: Field Bool where",
    "  empty = False","  combine = xor","  inverse = id","  one = True",
    "  times x y = x && y","  reciprocal _ = False"]) "law bad.reciprocalLeft"
  reject 99 "ZeroDivisors" (algebra ["implementation bad :: IntegralDomain (Bool,Bool) where",
    "  empty = (False,False)","  one = (True,True)","  combine (a,b) (c,d) = (xor a c,xor b d)",
    "  inverse = id","  times (a,b) (c,d) = (a && c,b && d)"]) "law bad.noZeroDivisors"
  reject 99 "MatrixOrder" (algebra ["import AlgebraInstances",
    "implementation bad :: CommutativeSemiring ((Nat,Nat),(Nat,Nat)) where",
    "  empty = empty matrices","  combine = combine matrices","  one = one matrices",
    "  times = times matrices"]) "law bad.timesCommute"
  reject 99 "CrossSort" ["interface Singleton a where","  unique :: a","  law singleton x = x === unique",
    "law wrong m x y requires unique m === unique m = x === y"] "carrier type"
  -- Check the theory, client and concrete implementations separately.
  api "lib/Monoid.tel" ["interface Monoid a extends Semigroup a, UnitalMagma a","law associative x y z",
                            "combine : Magma a -> a -> a -> a"]
  accept "BaseAction" ["interface Action t extends Functor t"]
  accept "PublicAction" ["export (Action)","import BaseAction"]
  api (scratch "PublicAction") ["interface Action t extends Functor t","law composition"]
  accept "UseAction" ["import PublicAction","import BaseAction","implementation action :: Action List where",
    "  fmap = map","law reuse d xs = fmap (d :: Action f) id xs === xs"]
  reject 99 "BadAction" ["import PublicAction","implementation action :: Action List where",
    "  fmap _ _ = []"] "law action.identity"
  reject 63 "ShadowExport" ["export (Monoid)","combine x y = x"] "conflicting inherited method"
  api (example "Chunks") ["chunk : Monoid a -> a -> a -> a","reduce : Monoid a -> List a -> a",
                          "serial : Magma a -> a -> a -> a -> a -> a"]
  api "lib/Commutative.tel" ["interface CommutativeMonoid a extends Monoid a, Commutative a",
                                "law commute x y"]
  api (example "Monoids") ["addition : CommutativeMonoid Nat","largest : Monoid Nat","disjunction : Monoid Bool"]
  program (example "Monoids") "0\n1\n6\n7\n" "[6, 3]\n(7, 3, 1)\n[12, 6]\n(13, 7, 1)\n"
  ir <- success ["ir",example "Monoids"] ""
  unless (all (\s -> not (s `isInfixOf` ir)) ["@pack.","@law.","@equation.","@Monoid.","@Semigroup.","@@view.","@dict"])
    (fail "interface survived specialization")
  let monoid body = "import Monoid":body
      candidate = monoid ["implementation candidate :: Monoid Nat where","  empty = 0"]
  reject 99 "NoIdentity" (candidate ++ ["  combine x y = x"]) "law candidate.left"
  reject 99 "NoAssociativity" (candidate ++
    ["  combine x y = if x == 0 then y else if y == 0 then x else x - y"]) "law candidate.associative"
  reject 99 "NoCommutativity" (candidate ++ ["  combine = (+)",
    "law swap m x y = combine m x y === combine m y x"]) "cannot prove equation"
  reject 99 "WeakerLaw" ["import Commutative",
    "law swap m x y = combine (m :: Monoid a) x y === combine m y x"] "cannot prove equation"
  reject 99 "NonCommutative" ["import Commutative","implementation choose :: Commutative Nat where",
    "  combine x y = x"] "law choose.commute"
  reject 72 "WeakerArgument" (monoid ["implementation first :: Semigroup Nat where",
    "  combine x y = x","bad = empty first"]) "does not supply UnitalMagma"
  reject 72 "WeakerSignature" (monoid ["f :: Semigroup a -> a","f m = empty m"]) "does not supply UnitalMagma"
  reject 72 "Unrelated" (monoid ["interface Other a where","  join :: a -> a -> a",
    "f :: Other a -> a -> a","f m x = combine m x x"]) "does not supply Magma"
  reject 67 "SelfParent" ["interface Self a extends Self a"] "cyclic interface inheritance"
  reject 67 "CycleParents" ["interface A a extends B a","interface B a extends A a"] "cyclic interface inheritance"
  reject 67 "DuplicateParent" (monoid ["interface Bad a extends Monoid a, Monoid a"]) "duplicate parent"
  reject 67 "AbsentParent" ["interface Bad a extends Unknown a"] "unknown parent interface"
  reject 5 "ChangedCarrier" (monoid ["interface Bad a extends Monoid b"]) "same carrier"
  reject 63 "Override" (monoid ["interface Bad a extends Monoid a where","  empty :: a"]) "duplicate method"
  reject 68 "OverrideLaw" (monoid ["interface Bad a extends Monoid a where",
    "  law left x = x === x"]) "duplicate interface law"
  accept "Captured" (monoid ["f m x = let op y = combine m x y in op (empty m)"])
  api (scratch "Captured") ["f : UnitalMagma a -> a -> a"]
  -- Different method positions in the two parents must both project
  -- correctly. Declare the child first to exercise dependency order.
  let diamond = ["interface Child a extends Down a, Up a",
        "interface Down a extends Base a where","  less :: a -> a",
        "interface Up a extends Base a where","  more :: a -> a",
        "interface Base a where","  initial :: a","  law refl = initial === initial",
        "down m = less m (initial m)","up m = more m (initial m)"]
  accept "Diamond" (diamond ++ ["implementation demo :: Child Nat where",
    "  more = succ","  less = pred","  initial = 9",
    "both :: Child a -> (a,a)","both m = (down m,up m)",
    "step (_, (s,_)) = (s,both demo)"])
  program (scratch "Diamond") "0\n" "(8, 10)\n"
  reject 72 "AmbiguousChild" (diamond ++ ["both m = (down m,up m)"]) "incomparable interface requirements"
  accept "Restrict" ["import Commutative","forget :: CommutativeMonoid a -> Semigroup a",
    "forget m = m","implementation add :: CommutativeMonoid Nat where",
    "  empty = 0","  combine = (+)","step (_, (s,_)) = (s,combine (forget add) 3 4)"]
  program (scratch "Restrict") "0\n" "7\n"
  accept "Names" ["interface A a where","  identity :: a","interface B a extends A a where",
    "  select :: a -> a","implementation test :: B Nat where","  identity = 4",
    "  select = succ","step (_, (s,_)) = (s,select test (identity test))"]
  program (scratch "Names") "0\n" "5\n"
  reject 60 "WrongParentCarrier" (monoid ["implementation both :: Monoid Bool where",
    "  empty = True","  combine x y = x && y","bad = combine both 0 1"]) "cannot unify"
  accept "Equations"
    ["law twoUnits m n = combine m (empty m) (empty n) === empty n",
     "law twoSteps m n x = combine m (empty m) (combine n x (empty n)) === x",
     "law callback m = combine m (empty m) === id",
     "unitLeft m = combine m (empty m)",
     "law composing m n = compose (unitLeft m) (unitLeft n) === id",
     "law assoc m x p q = compose (compose (combine m x) p) q === compose (combine m x) (compose p q)",
     "law built m n = unitLeft (productMonoid m n) === id",
     "law mapped m n = fmap m (unitLeft n) === id",
     "law nested m n = fmap m (fmap n id) === id",
     "law fuse m n p q = compose (fmap m (fmap n q)) (fmap m (fmap n p)) === fmap m (fmap n (compose q p))",
     "step (_, (s,_)) = (s,unitLeft addition 3)"]
  program (scratch "Equations") "0\n" "3\n"
  accept "ReversedUnit" ["interface Rev a where","  plus :: a -> a -> a","  zero :: a",
    "  law rev x = x === plus zero x","law revUnit m = plus m (zero m) === id"]
  reject 99 "Mixed" (monoid ["law crossed m n x = combine m x (empty n) === x"]) "cannot prove equation"
  reject 99 "WrongOwner" ["law wrong m n x y = combine m x y === combine n x y"] "cannot prove equation"
  reject 99 "WrongClosedUnit" ["law wrong = combine addition (empty multiplication) === id"]
    "cannot prove equation"
  reject 99 "ReorderedBuilder"
    ["law wrong m n = combine (productMonoid m n) (empty (productMonoid n m)) === id"]
    "cannot prove equation"
  reject 99 "CrossMaps" ["law mix m n p q = compose (fmap m q) (fmap n p) === fmap m (compose q p)"]
    "cannot prove mapping equation"
  reject 99 "UnearnedLaw"
    ["law wrong m n x y = combine (m :: CommutativeMonoid a) (combine n x y) (empty m) === combine n y x"]
    "cannot prove equation"
  let paired a b out = ["paired :: " ++ a ++ " a -> " ++ b ++ " b -> " ++ out ++ " (a,b)",
        "paired m n = implementation","  empty = (empty m,empty n)",
        "  combine (x,y) (u,v) = (combine m x u,combine n v y)"]
      regular = paired "Monoid" "Monoid" "Monoid"
      comm = "CommutativeMonoid"
  accept "Builders" (["export (paired)"] ++ regular ++
    ["unit m n = (empty m,empty n)",
     "op m n (x,y) (u,v) = (combine m x u,combine n v y)",
     "law unitLeft m n p = op m n (unit m n) p === p"])
  api (scratch "Builders") ["paired : Monoid a -> Monoid b -> Monoid (a, b)"]
  accept "UseBuilder" ["import Builders",
    "law left m n x = combine (paired m n) (empty (paired m n)) x === x",
    "law right m n x = combine (productMonoid m n) x (empty (productMonoid m n)) === x",
    "summary = productMonoid (paired addition multiplication) addition",
    "sample x = ((x,x),1)",
    "step (_, (s,_)) = (s,mapFold summary sample [2,3,4])"]
  program (scratch "UseBuilder") "0\n" "((9, 24), 3)\n"
  accept "Commutes" (paired comm comm comm)
  accept "WholeCarrier"
    ["law whole m x = combine (m :: Monoid (Nat,Nat)) (empty m) x === x",
     "make :: Monoid (a,b) -> Monoid c -> Monoid ((a,b),c)",
     "make m n = implementation","  empty = (empty m,empty n)",
     "  combine (x,y) (u,v) = (combine m x u,combine n y v)",
     "double m = (empty m,empty m)","law two m = double m === (empty m,empty m)"]
  reject 99 "OnlyOneCommutes" (paired comm "Monoid" comm) "paired.commute"
  reject 99 "MissingAssociativity" (paired "UnitalMagma" "Monoid" "Monoid") "paired.associative"
  reject 99 "UnprovedUnit" ["make :: Monoid a -> Monoid a -> Monoid (a,a)",
    "make m n = implementation","  empty = (empty m,empty m)",
    "  combine (x,y) (u,v) = (combine m x u,combine n y v)"] "make.left"
  reject 99 "CrossedFields" ["make :: Monoid a -> Monoid (a,a)",
    "make m = implementation","  empty = (empty m,empty m)",
    "  combine (x,y) (u,v) = (combine m x u,combine m x v)"] "make.right"
  reject 99 "ChangedChoice" ["import Builders",
    "law bad m n x = combine (paired m n) (empty (paired n m)) x === x"] "in law bad"
  reject 69 "UnsignedBuilder" (drop 1 regular) "needs a signature"
  reject 69 "IncompleteBuilder" (take 3 regular) "missing method combine"
  reject 60 "SpecializedBuilder" ["make :: Monoid a -> Monoid a",
    "make m = implementation","  empty = 0","  combine = combine m"] "abstract"
  reject 97 "PartialBuilder" ["interface Getter a where","  get :: a -> a",
    "partial x requires x > 0","partial x = x","make :: Monoid Nat -> Getter Nat",
    "make m = implementation","  get = partial"] "precondition"
  reject 69 "GuardedBuilder" ["interface Cancel a where","  mul :: a -> a -> a",
    "  law cancel x y z requires mul x z === mul y z = x === y",
    "make :: Cancel a -> Cancel a","make m = implementation","  mul = mul m"]
    "unconditional carrier equalities"
  accept "Payload" ["data Two a b = Two a b",
    "make :: Monoid a -> Monoid b -> Monoid (Two a b)",
    "make m n = implementation","  empty = Two (empty m) (empty n)",
    "  combine (Two x y) (Two u v) = let join = combine m in Two (join x u) (combine n y v)",
    "implementation closed :: Monoid (Two Nat Nat) where","  empty = Two 0 1",
    "  combine (Two x y) (Two u v) = Two (x+u) (y*v)"]
  accept "HiddenPayload" ["export (Opaque, wrap, merge)","data Opaque a = Opaque a",
    "wrap = Opaque","merge m (Opaque x) (Opaque y) = Opaque (combine m x y)"]
  reject 99 "OpenPayload" ["import HiddenPayload","make :: Monoid a -> Monoid (Opaque a)",
    "make m = implementation","  empty = wrap (empty m)","  combine = merge m"] "cannot prove law make."
  accept "VisiblePayload" ["export (Two, structure Two)","data Two a b = Two a b"]
  accept "UsePayload" ["import VisiblePayload","make :: Monoid a -> Monoid b -> Monoid (Two a b)",
    "make m n = implementation","  empty = roll (structure Two) (empty m,empty n)",
    "  combine x y = roll (structure Two)",
    "    (zipPairWith (combine m) (combine n) (layer (structure Two) x) (layer (structure Two) y))"]
  reject 99 "WrongPayload" ["data Two = Two Nat Nat","implementation lossy :: Monoid Two where",
    "  empty = Two 0 0","  combine (Two x y) (Two u v) = Two (x+u) y"] "law lossy.left"
  reject 99 "ShadowMethod" (monoid ["combine m x y = x","law bad m x = combine m (empty m) x === x"])
    "cannot prove equation"
  reject 69 "NoMethod" candidate "missing method combine"
  reject 60 "WrongMethod" (candidate ++ ["  combine = (==)"]) "cannot unify"
  reject 72 "Forged" (monoid ["fake :: Monoid Nat","fake = 0"]) "cannot unify"
  reject 66 "Stored" (monoid ["data Stored a = Stored (Monoid a)"]) "cannot store Monoid"
  reject 60 "Specialized" (monoid ["twice :: Monoid a -> a -> a","twice m x = combine m x 0"]) "abstract"
  reject 67 "WrongCarrier" ["interface Bad a where","  bad :: a -> Nat"] "expected only the carrier"
  reject 68 "BadRule" ["interface Bad a where","  f :: a -> a","  law bad x = f x === y"]
    "method or a law variable"
  reject 97 "PartialMethod" ["interface Binary a where","  op :: a -> a -> a",
    "r n d requires d > 0","r n d = n % d","implementation bad :: Binary Nat where","  op = r"]
    "precondition"
  reject 93 "PartialConstant" ["interface Constant a where","  point :: a",
    "implementation bad :: Constant Nat where","  point = 1 % 0"] "expected Positive"
  reject 99 "FalseClosedEquation" ["interface Single a where","  x :: a","  y :: a",
    "  law equal = x === y","implementation bad :: Single Nat where","  x = 0","  y = 1"]
    "law bad.equal"
  let band = ["interface Band a where","  join :: a -> a -> a","  law idem x = x === join x x"]
  accept "Idempotent" (band ++ ["law collapse m x = join m (join m x x) x === x"])
  reject 99 "RepeatedVariable" (band ++ ["law bad m x y = join m x y === x"]) "cannot prove equation"
  reject 99 "CapturedProbe" (take 2 band ++ ["  law idem x = join x x === x",
    "law wrong m x = join m x === id"]) "cannot prove equation"
  let involution = ["interface Involution a where","  turn :: a -> a",
                    "  law twice x = turn (turn x) === x"]
  accept "Involution" (involution ++ ["implementation pairs :: Involution (Nat,Nat) where",
    "  turn = swap","law thrice m x = turn m (turn m (turn m x)) === turn m x",
    "step (_, (s,_)) = (s, turn pairs (2,3))"])
  program (scratch "Involution") "0\n" "(3, 2)\n"
  accept "BoxInvolution" (involution ++ ["data Box a = Box a",
    "implementation noop :: Involution (Box Nat) where","  turn = id"])
  reject 99 "LossyInvolution" (involution ++ ["implementation lose :: Involution (List Nat) where",
    "  turn _ = []"]) "law lose.twice"
  reject 94 "EmptyHead" ["step _ = (0,head [])"] "expected NonEmpty"
  -- Use independent spines. Learning that the outer input is empty
  -- must not by itself reveal the shape of the inner input.
  let nestedHead base = ["step (_, (s,i)) = (s,head (foldr Cons (" ++ base ++ ") (forest i)))"]
  accept "NestedFold" (nestedHead "foldr Cons [s] (forest s)")
  program (scratch "NestedFold") "[]\n[3]\n[4,2,1]\n" "0\n3\n4\n"
  accept "NestedReverse" (nestedHead "reverse (Cons s (forest s))")
  reject 94 "NestedEmpty" (nestedHead "foldr Cons [] (forest s)") "expected NonEmpty"
  reject 94 "NestedReset" (nestedHead "foldr (\\_ _ -> []) [s] (forest s)") "expected NonEmpty"
  let secondOf xs = ["step (_, (s,i)) = (s,head (tail (" ++ xs ++ ")))"]
  accept "ReverseTwo" (secondOf "reverse (s:s:forest i)")
  program (scratch "ReverseTwo") "[]\n[3]\n[4,2,1]\n" "0\n0\n2\n"
  accept "SecondAfterTwoReversals" (secondOf "reverse (reverse (s:s:forest i))")
  accept "SecondFromAccumulator" (secondOf "g (forest i) [s,s]" ++
    ["g [] acc = acc", "g (x:xs) acc = g xs (x:acc)"])
  reject 94 "ReverseOne" (secondOf "reverse (s:forest i)") "expected NonEmpty"
  -- The result is always nonempty, but one branch discards the accumulator.
  reject 94 "SecondAfterReset" (secondOf "foldl (\\a x -> if isPair x then x:a else [x]) [s,s] (forest i)")
    "expected NonEmpty"
  reject 94 "UnknownChild" ["step (_, (s,i)) = (s,head (forest (head (reverse (s:s:forest i)))))"]
    "expected NonEmpty"
  let sameLength xs = ["step (_, (s,i)) = (s,assert (\\ys -> length ys == length (forest i)) (" ++ xs ++ "))"]
  accept "ReverseLength" (sameLength "reverse (forest i)")
  reject 96 "DoubleLength" (sameLength "foldl (\\ys x -> x:x:ys) [] (forest i)")
    "the value must satisfy its annotation"
  -- Even a proven length equation cannot discharge the callback's own obligation.
  reject 96 "UnsafePrepend" (secondOf "foldl (\\ys x -> (assert (\\_ -> False) x):ys) [s,s] (forest i)")
    "the value must satisfy its annotation"
  -- The original list stays nonempty for every callback. The traversal
  -- tail and an accumulator that drops an element need their own proof.
  let guardedFold body = ["step (_, (s,i)) =", "  let xs = forest i",
                          "  in if nonempty xs then (s," ++ body ++ ") else (s,i)"]
  fixture "CapturedHead" (guardedFold "foldl (\\_ _ -> head xs) s xs")
  program (scratch "CapturedHead") "[]\n[3]\n[4,2,1]\n" "0\n3\n4\n"
  reject 94 "CapturedTail" (guardedFold "foldl (\\_ _ -> head (tail xs)) s xs") "expected NonEmpty"
  reject 94 "ChangingAccumulator" (guardedFold "PackFix (foldl (\\ys _ -> tail ys) xs (forest s))")
    "expected NonEmpty"
  let capture xs body = ["step (_, (s,i)) = let xs = " ++ xs ++ " in (s," ++ body ++ ")"]
      second = "map (\\_ -> head (tail xs)) (forest s)"
      reversed = capture "reverse (s:i:forest i)"
  accept "CapturedSecond" (capture "s:i:forest i" second)
  -- The threshold also supplies the map input. Its tail changes on
  -- recursive calls, but the captured source keeps its length bound.
  let guardedScan test field =
        ["step (_, (s,i)) = let xs = forest s; ys = forest i in if " ++ test ++
         " then (s,map (\\_ -> " ++ field ++ ") ys) else (s,ys)"]
      witness = "any (fewerChildren i) xs"
      counterexample = "not (all (fewerChildren i) xs)"
      two op = "nonempty (tailOrEmpty (" ++ op ++ " (fewerChildren i) xs))"
  accept "AnyWitness" (guardedScan witness "head xs")
  accept "AllCounterexample" (guardedScan counterexample "head xs")
  accept "DroppedPrefix" (guardedScan "nonempty (dropWhile (fewerChildren i) xs)" "head xs")
  accept "TakenPrefix" (guardedScan (two "takeWhile") "head (tail xs)")
  accept "TakenSuffix" (guardedScan (two "dropWhile") "head (tail xs)")
  reject 94 "NoWitness" (guardedScan ("not (" ++ witness ++ ")") "head xs") "expected NonEmpty"
  reject 94 "VacuousAll" (guardedScan "all (fewerChildren i) xs" "head xs") "expected NonEmpty"
  reject 94 "SingleWitness" (guardedScan witness "head (tail xs)") "expected NonEmpty"
  reject 94 "ShortPrefix" (guardedScan (two "takeWhile") "head (tail (tail xs))") "expected NonEmpty"
  -- The comparison's other argument isn't available inside the callback.
  -- Its outcome still constrains the captured list on every iteration.
  accept "ComparedEmpty" (guardedScan "not (equalBy fewerChildren xs [])" "head xs")
  accept "ComparedSingleton" (guardedScan "equalBy fewerChildren [i] xs" "case xs of [x] -> x")
  accept "ComparedSecond" (guardedScan "sameLen xs [i,i]" "head (tail xs)" ++
    ["sameLen [] [] = True","sameLen (_:xs) (_:ys) = sameLen xs ys","sameLen _ _ = False"])
  accept "ComparedFold"
    ["step (_, (s,i)) = let xs = forest i in if equalBy fewerChildren xs []",
     "  then (i,emptyTree) else (i,foldl (\\_ _ -> head xs) emptyTree (forest s))"]
  program (scratch "ComparedFold") "[3]\n[4,2]\n[]\n[6]\n[7]\n" "0\n4\n0\n0\n7\n"
  accept "TwoComparisons"
    ["step (_, (s,i)) = case forest i of",
     "  a:b:_ -> let xs = forest a; ys = forest b in",
     "    if equalBy fewerChildren xs [] || equalBy fewerChildren ys []",
     "    then (s,[]) else (s,map (\\_ -> (head xs,head ys)) (forest s))",
     "  _ -> (s,[])"]
  reject 94 "DifferentSingleton" (guardedScan "not (equalBy fewerChildren xs [i])" "head xs")
    "expected NonEmpty"
  reject 94 "ComparedShort" (guardedScan "equalBy fewerChildren xs [i]" "head (tail xs)")
    "expected NonEmpty"
  reject 94 "ComparedAccumulator" (capture "forest i"
    "if equalBy fewerChildren xs [s] then foldl (\\ys _ -> tail ys) xs (forest s) else xs")
    "expected NonEmpty"
  -- A user traversal can produce more cells than it consumes.
  let prefix cells = guardedScan (two "prefix") "head (tail xs)" ++
        ["prefix _ [] = []","prefix p (x:xs) = if p x then " ++ cells ++ "prefix p xs else []"]
  accept "CustomPrefix" (prefix "x:")
  reject 94 "DoublePrefix" (prefix "x:x:") "expected NonEmpty"
  accept "CapturedReverse" (reversed second)
  accept "CapturedNamed" (reversed "map (pick xs) (forest s)" ++ ["pick xs _ = head (tail xs)"])
  accept "CapturedThird" (capture "reverse (s:i:s:forest i)" "map (\\_ -> head (tail (tail xs))) (forest s)")
  accept "CapturedBound" (capture "forest i" ("if length xs >= 2 then " ++ second ++ " else xs"))
  reject 94 "CapturedShort" (capture "reverse (s:forest i)" second) "expected NonEmpty"
  reject 94 "CapturedWeakBound" (capture "forest i" ("if length xs >= 1 then " ++ second ++ " else xs"))
    "expected NonEmpty"
  let singleton = "map (\\_ -> case xs of [x] -> x) (forest i)"
      noMatch = "no alternative of this case matches"
  accept "CapturedSingleton" (capture "[s]" singleton)
  program (scratch "CapturedSingleton") "0\n1\n3\n" "0\n1\n3\n"
  accept "ExactReverse" (capture "reverse [s,i]" "map (pick xs) (forest i)" ++ ["pick [x,_] _ = x"])
  accept "ExactGuard" (capture "forest s" ("if length xs == 1 then " ++ singleton ++ " else xs"))
  reject 92 "LongerCapture" (capture "[s,i]" singleton) noMatch
  reject 92 "UnknownEnd" (capture "s:forest s" singleton) noMatch
  -- The capture and accumulator start equal. Only the capture keeps
  -- both bounds when the callback grows or empties the accumulator.
  let change arg body = capture "[s]" ("foldl (\\ys _ -> case " ++ arg ++
                                         " of [x] -> " ++ body ++ ") xs (forest i)")
  accept "FixedSingleton" (change "xs" "[x,x]")
  reject 92 "GrowingSingleton" (change "ys" "[x,x]") noMatch
  reject 92 "ShrinkingSingleton" (change "ys" "[]") noMatch
  -- Shrinking can keep the upper bound even after losing the lower one.
  let atMostOne body = ["step (_, (s,i)) = (s,foldl (\\ys _ -> case ys of [] -> []; [x] -> " ++
                        body ++ ") [s] (forest i))"]
  accept "KeepsUpperBound" (atMostOne "[]")
  reject 92 "BreaksUpperBound" (atMostOne "[x,x]") noMatch
  let emptyResult expr = ["step (_, (s,i)) = (s,case " ++ expr ++ " of [] -> s)"]
  -- No empty argument supplies the induction hypothesis here.
  let drain base update = emptyResult "drain (forest i)" ++
        ["drain [] = " ++ base, "drain (_:xs) = " ++ update]
  accept "EmptyDrain" (drain "[]" "drain xs")
  accept "EmptyFilter" (emptyResult "filter (\\_ -> False) (forest i)")
  program (scratch "EmptyFilter") "0\n1\n3\n" "0\n0\n0\n"
  accept "EmptyTakeWhile" (emptyResult "takeWhile (\\_ -> False) (forest i)")
  accept "EmptyDropWhile" (emptyResult "dropWhile (\\_ -> True) (forest i)")
  reject 92 "DrainSingleton" (drain "[emptyTree]" "drain xs") noMatch
  reject 92 "ReturnTail" (drain "[]" "xs") noMatch
  reject 92 "KeepSome" (emptyResult "filter isPair (forest i)") noMatch
  reject 96 "UnsafeFilter" (emptyResult "filter (\\_ -> assert (\\_ -> False) False) (forest i)")
    "the value must satisfy its annotation"
  accept "EmptyConcatMap" (emptyResult "concatMap (\\_ -> []) (forest i)")
  program (scratch "EmptyConcatMap") "0\n1\n3\n" "0\n0\n0\n"
  accept "EmptyRightFold" (emptyResult "foldr (\\_ _ -> []) [] (forest i)")
  accept "PreserveEmpty" (emptyResult "foldl (\\ys x -> if null ys then [] else x:ys) [] (forest i)")
  accept "CaptureEmptyResult" (capture "concatMap (\\_ -> []) (forest s)"
    "map (\\_ -> case xs of [] -> i) (forest i)")
  reject 92 "NonemptyBase" (emptyResult "foldr (\\_ _ -> []) [s] (forest i)") noMatch
  reject 92 "NonemptyUpdate" (emptyResult "foldl (\\_ x -> [x]) [] (forest i)") noMatch
  reject 92 "SometimesEmpty" (emptyResult "concatMap (\\x -> if isPair x then [x] else []) (forest i)") noMatch
  reject 96 "UnsafeEmpty" (emptyResult "foldl (\\_ _ -> assert (\\_ -> False) []) [] (forest i)")
    "the value must satisfy its annotation"
  -- The first iteration replaces the accumulator with a singleton.
  -- Only the captured argument still has a second cell on later calls.
  let replace item = reversed ("foldl (\\ys _ -> if isPair (" ++ item ++
                               ") then [firstOrLeaf xs] else [firstOrLeaf ys]) xs (forest i)")
  accept "FixedSecond" (replace "head (tailOrEmpty xs)")
  program (scratch "FixedSecond") "[]\n[3]\n[2,4]\n[3,1,4]\n" "2\n(3, 0)\n(4, 0)\n(4, 0)\n"
  reject 94 "ChangingSecond" (replace "head (tailOrEmpty ys)") "expected NonEmpty"
  accept "ChangingFirst" (replace "head (forest (PackFix ys))")
  reject 94 "UnguardedCapture" ["step (_, (s,i)) = let xs = forest i in (s,foldl (\\_ _ -> head xs) s (forest s))"]
    "expected NonEmpty"
  let emptyCallback guard = ["step (_, (s,i)) =", "  let xs = forest i",
        "  in if " ++ guard ++ " then (s,foldl (pick xs) s (forest s)) else (s,i)", "pick [] _ x = x"]
  accept "CapturedEmpty" (emptyCallback "null xs")
  reject 92 "WrongEmptyGuard" (emptyCallback "nonempty xs") "no clause of @WrongEmptyGuard.pick matches"
  reject 92 "UnknownEmpty" (emptyCallback "True") "no clause of @UnknownEmpty.pick matches"
  let mappedCallback guard = ["step (_, (s,i)) =", "  let xs = forest i",
        "  in if " ++ guard ++ " then (s,map (pick xs) (forest s)) else (s,xs)", "pick [] x = x"]
  accept "MappedGuard" (mappedCallback "null (map forest xs)")
  accept "ReversedGuard" (mappedCallback "null (reverse xs)")
  -- The outer input may be empty while map still calls pick on the state.
  let nestedGuard inner = mappedCallback ("null (foldr Cons (" ++ inner ++ ") (forest (firstTree s)))")
  accept "NestedGuard" (nestedGuard "reverse xs")
  reject 92 "NestedFilter" (nestedGuard "filter (\\_ -> False) xs")
    "no clause of @NestedFilter.pick matches"
  accept "PrependGuard" (mappedCallback "null (foldl (flip Cons) [] xs)")
  accept "SingletonGuard" (mappedCallback "null (foldl (\\_ x -> [x]) [] xs)")
  -- A nonempty state can still have an empty first child.
  reject 92 "ZipGuard" (mappedCallback "null (zip xs (forest (firstTree s)))")
    "no clause of @ZipGuard.pick matches"
  reject 92 "WrongReverseGuard" (mappedCallback "nonempty (reverse xs)")
    "no clause of @WrongReverseGuard.pick matches"
  reject 92 "ReverseTail" (mappedCallback "null (reverse (tailOrEmpty xs))")
    "no clause of @ReverseTail.pick matches"
  -- Neither the spelling of reverse nor a recursive prepend alone
  -- guarantees that the base case returns the accumulated elements.
  reject 92 "ShadowReverse" (mappedCallback "null (reverse xs)" ++ ["reverse _ = forest emptyTree"])
    "no clause of @ShadowReverse.pick matches"
  reject 92 "DiscardedAcc" (mappedCallback "null (go [] xs)" ++
    ["go _ [] = []", "go a (x:xs) = go (x:a) xs"]) "no clause of @DiscardedAcc.pick matches"
  reject 92 "ResetAcc" (mappedCallback "null (foldl (\\ys x -> if isPair x then x:ys else []) [] xs)")
    "no clause of @ResetAcc.pick matches"
  reject 92 "WrongMappedGuard" (mappedCallback "nonempty (map forest xs)")
    "no clause of @WrongMappedGuard.pick matches"
  -- A filter can discard every element of a nonempty input.
  reject 92 "FilteredGuard" (mappedCallback "null (filter (\\_ -> False) xs)")
    "no clause of @FilteredGuard.pick matches"
  reject 97 "FreshCallback" ["use rank x requires rank x < 5","use rank x = x"] "cannot prove"
  -- The divisor is a capture in the specialized map. Every call,
  -- including the back edge, must establish its inferred lower bound.
  let divide = ["divide n x requires n > 1", "divide n x = x / n"]
      guarded body = divide ++ ["scaleAll :: Nat -> List Nat -> List Nat",
                                "scaleAll n xs = if n <= 1 then " ++ body ++ " else map (divide n) xs"]
  accept "GuardedDivide" (guarded "xs")
  reject 97 "SecondDivisor" (guarded "map (divide n) xs") "precondition"
  reject 97 "ChangingDivisor" (divide ++
    ["loop n [] = []", "loop n (x:xs) = divide n x : loop (n-1) xs",
     "checked :: Nat -> List Nat -> List Nat",
     "checked n xs = if n <= 1 then xs else loop n xs"]) "precondition"
  let lists = concat [replicateM n [0,1,2 :: Int] | n <- [0..3]]
      trees = lists ++ [[0..11],reverse [0..11],[4,2,6,3,5,7,1,0,4],[3,1,2],[1,3,2]]
      collections = program
  collections "test/prelude/Collections.tel" (unlines (map show trees)) (unlines (map (const "1") trees))
  -- Compare all three-vertex graphs, including loops. The client also
  -- verifies dependency order before sorting the component codes.
  let keys = [1,2,4 :: Int]
      graphs = [[],[[]],[[2,2,8],[1]]] ++ replicateM 3 (subsequences keys)
      code (Graph.AcyclicSCC v) = v
      code (Graph.CyclicSCC vs) = 8 + sum vs
      answer edges =
        let rows = zipWith (\k js -> (k,k,js)) keys edges
            groups = Graph.stronglyConnComp rows
        in "[" ++ intercalate ", " (map show (1:1:sort (map code groups))) ++ "]"
  collections "test/prelude/GraphChecks.tel" (unlines (map show graphs)) (unlines (map answer graphs))
  program "test/prelude/Properties.tel" (unlines (map show lists)) (unlines (map (const "1") lists))
  program "test/prelude/Generic.tel" (unlines (map show lists)) (unlines (map (const "1") lists))
  program "test/prelude/FunctionalChecks.tel" (unlines (map show lists)) (unlines (map (const "1") lists))
  program "test/prelude/ParsingChecks.tel" (unlines (map show lists)) (unlines (map (const "1") lists))
  program "test/prelude/Examples.tel" "0\n1\n9\n10\n42\n123\n" (concat (replicate 6 "1\n"))
  api (example "Compare") ["equalEdit : (a -> b -> Bool) -> Edit a -> Edit b -> Bool",
                          "checkFields : Nat -> Nat -> (Bool, Bool)"]
  api (example "Lists") ["heads : List (NonEmpty a) -> List a",
                         "divisors : List Positive -> List Bool"]
  api (example "Tree") ["sameTree : (a -> b -> Bool) -> Tree a -> Tree b -> Bool"]
  api (example "Gcd") ["gcd : Nat -> Nat -> Nat [checked at use]"]
  exposed <- success ["types",example "Private"] ""
  unless ("type Edit a" `isInfixOf` exposed && not (any (`isInfixOf` exposed) ["Change","structure","Idle"]))
    (fail exposed)
  program (example "Main") "(1,3)\n(2,3)\n(3,3)\n0\n" "2\n1\n(1, 1)\n1\n"
  program (example "Tree") "3\n1\n" "(2, 1)\n(2, 0)\n"
  program (example "Gcd") "(9,6)\n(21,14)\n0\n" "3\n7\n0\n"
  program (example "Measured") "(9,6)\n(21,14)\n0\n" "3\n7\n0\n"
  program (example "Lists") "0\n3\n" "[0, 0, 2]\n[1, 3, 2]\n"
  program (example "Client") "1\n3\n" "2\n(1, 1)\n"
  accept "Generic" ["import Transform","data Packet a b = Empty | One a | Two a b",
                    "change = transform (structure Packet)"]
  api (scratch "Generic") ["(a -> b) -> (c -> d) -> Packet a c -> Packet b d"]
  accept "Visibility" ["export (Box, structure Box, box)", "data Box a = Box a","box = Box"]
  accept "Visible" ["import Visibility","import Every",
                    "check = every (structure Box) (\\x -> x > 0)",
                    "test n = roll (structure Box) (layer (structure Box) (box n))",
                    "step (_, (s,i)) = (s,check (test (readNat 0 i)))"]
  program (scratch "Visible") "0\n1\n" "0\n1\n"
  reject 71 "Invisible" ["import Visibility","inspect (Box x) = x"] "private name Box"
  accept "Unsealed" ["export (Box, constructor Box)", "data Box a = Box a"]
  accept "Pattern" ["import Unsealed","get (Box x) = x"]
  accept "Scoped" ["pick :: a -> a -> a","pick x y = let keep z = z in keep x",
                   "both = (pick 1 2, pick True False)"]
  accept "Guard" ["quotient :: Nat -> Nat -> Nat", "quotient a b requires b > 0", "quotient a b = a / b"]
  api (scratch "Guard") ["quotient a b requires b > 0"]
  accept "Guarded" ["q :: Nat -> Nat", "q n = if n > 0 then 10 % n else 0"]
  accept "Conditional" ["first (x:_) = x","pick b xs d = if b then first xs else d",
                        "use xs d = pick (nonempty xs) xs d", "closed = pick False [] 0"]
  api (scratch "Conditional") ["pick : Bool -> List a -> a -> a [checked at use]"]
  accept "Head" ["first :: NonEmpty a -> a","first (x:_) = x"]
  accept "Match" ["data Opt a = None | Some a","first (Some x) = x"]
  api (scratch "Match") ["first : Opt a -> a [checked at use]"]
  let ambiguous = ["forget = derive empty both choice named","empty _ = 0","both _ _ _ = 0",
                   "choice _ _ _ = 0","named _ f = f"]
  accept "Explicit" ("forget :: a -> Nat":ambiguous)
  reject 74 "Ambiguous" ambiguous "ambiguous structural operation"
  reject 60 "Opacity" ["pick :: a -> a -> a", "pick x y = if x then x else y"] "abstract"
  reject 60 "Capture" ["pick x y = let f a = y in (f 0 + 1, if f False then x else x)"] "cannot unify"
  reject 14 "Leak" ["import Private","inspect = structure Edit"] "no visible structure"
  reject 71 "Ctor" ["import Private","inspect (Write x) = x"] "private name Write"
  reject 79 "Hidden" ["export (expose)","data Secret = A | B","expose = A"] "private domain"
  -- Only explicit promises are part of the public interface. Moving
  -- the expression under a let cannot change the independent checks.
  let privateGuard = ["export (divide, wrapped)", "hidden n = n > 2",
                      "divide n m = if hidden n then 10 % m else 0",
                      "wrapped n m = let q = 1 in if hidden n then 10 % m else 0"]
      template name = do
        listing <- success ["types",scratch name] ""
        unless ("[checked at use]" `isInfixOf` listing &&
                not (any (`isInfixOf` listing) ["requires","hidden","SecretA","SecretB"]))
          (fail ("unexpected public template " ++ listing))
  accept "PrivateGuard" privateGuard
  template "PrivateGuard"
  accept "SafeGuardClient" ["import PrivateGuard","step _ = (divide 2 0,wrapped 3 1)"]
  reject 93 "UnsafeGuardClient" ["import PrivateGuard","step _ = (divide 3 0,0)"] "expected Positive"
  reject 93 "UnsafeWrappedClient" ["import PrivateGuard","step _ = (wrapped 3 0,0)"] "expected Positive"
  reject 79 "PrivatePre" ["export (f)","hidden n = n > 2","f n requires hidden n","f n = n"]
    "private name in public contract"
  reject 79 "PrivatePost" ["export (f)","hidden n = n >= 0","f n ensures hidden","f n = n + 1"]
    "private name in public contract"
  accept "ShadowedGuard" ["export (f)","hidden n = n > 2","f hidden requires hidden > 0",
                          "f n = 12 % n"]
  accept "PrivateMatch" ["export (Secret, makeA, makeB, readSecret)", "data Secret = SecretA | SecretB",
                         "makeA = SecretA", "makeB = SecretB", "readSecret SecretA = 0"]
  template "PrivateMatch"
  accept "SafeMatchClient" ["import PrivateMatch", "step _ = (readSecret makeA,0)"]
  reject 92 "UnsafeMatchClient" ["import PrivateMatch", "step _ = (readSecret makeB,0)"] "no clause"
  reject 79 "PrivatePattern" ["export (Secret, f)", "data Secret = SecretA | SecretB",
    "f v requires (case v of SecretA -> True; SecretB -> False)", "f SecretA = 0", "f SecretB = 1"]
    "private name in public contract"
  reject 98 "BadPost" ["pick x y ensures \\r -> r > 0", "pick x y = x + y"] "postcondition"
  reject 79 "HiddenShape" ["export (Edit, description)","data Edit a = Set a",
                        "description = structure Edit"] "structure escapes"
  reject 93 "BadField" ["import Edits","import Every","divides n = 12 % n == 0",
                     "allDivide = every (structure Edit) divides","bad = allDivide (Replace 3 0)"] "expected Positive"
  reject 94 "BadList" ["first (x:_) = x","heads = map first","bad = heads [[1],[]]"] "expected NonEmpty"
  -- Recursive calls obscure the encoding of a typed argument. Products,
  -- unit and single-constructor data are still exhaustive in lambdas.
  program (example "LastPair") "[]\n[5]\n[3,1,4]\n[]\n" "0\n0\n1\n4\n"
  fixture "TupleLambda" ["step (_,(_,i)) = let xs = forest i in",
    "  (0,map (\\(x,(_,y)) -> extendTree x y) (zip xs (zip xs xs)))"]
  program (scratch "TupleLambda") "[]\n[3,1,4]\n" "0\n[6, 2, 8]\n"
  fixture "RowLambda" ["data Row = Row (Fix List) (Fix List)","step (_,(_,i)) = let xs = forest i in",
    "  (0,zipWith (\\(Row x _) (a,b) -> extendTree x b) (zipWith Row xs xs) (zip xs xs))"]
  program (scratch "RowLambda") "[]\n[3,1,4]\n" "0\n[6, 2, 8]\n"
  fixture "UnitLambda" ["step (_,(_,i)) = (0,map (\\() -> True) (map (\\_ -> ()) (forest i)))"]
  program (scratch "UnitLambda") "[]\n[3,1,4]\n" "0\n[1, 1, 1]\n"
  fixture "CurriedLambda" ["step (_,(_,i)) = let xs = forest i in",
    "  (0,zipWith (\\(a,_) -> \\x -> extendTree a x) (zip xs xs) xs)"]
  program (scratch "CurriedLambda") "[]\n[3,1,4]\n" "0\n[6, 2, 8]\n"
  reject 92 "PartialLambda" ["step (_,(_,i)) = (0,(\\(x,_:_) -> x) (i,forest i))"]
    "the argument does not match the lambda's pattern"
  reject 92 "MixedLambda" ["step (_,(_,i)) = (0,(\\(a,b) (x:_) -> x) (i,i) (forest i))"]
    "the argument does not match the lambda's pattern"
  reject 96 "LambdaBody" ["step (_,(_,i)) = (0,(\\(x,_) -> assert (\\_ -> False) x) (i,i))"]
    "the value must satisfy its annotation"
  -- Applying a match result must pass remaining arguments only to real
  -- arms, even when specialization cannot see the shape of the product.
  program (example "History") "[]\n[5]\n[3,1,4]\n[]\n" "1\n1\n(5, 1)\n(4, 4)\n"
  let zipped = "step (_,(_,i)) = (0,map use (zip (forest i) (forest i)))"
  forM_ [ ("CaseCall", ["use p = (case p of (x,_) -> extendTree x) (snd p)"])
        , ("ClauseCall", ["use p = pick p (snd p)", "pick (x,_) = extendTree x"])
        , ("CaseBoth", ["use p = (case p of (_,_) -> extendTree) (fst p) (snd p)"])
        , ("CaseLet", ["use p = let f = case p of (x,_) -> extendTree x in f (snd p)"])
        , ("CasePartial", ["use p = let f = (case p of (_,_) -> extendTree) (fst p) in f (snd p)"])
        , ("ClauseLet", ["use p = let f = pick p in f (snd p)", "pick (x,_) = extendTree x"])
        , ("LambdaLet", ["use p = let f = (\\(x,_) -> extendTree x) p in f (snd p)"])
        ] $ \(name,body) -> do
    fixture name (zipped:body)
    program (scratch name) "[]\n[3,1,4]\n" "0\n[6, 2, 8]\n"
  reject 92 "PartialCall" ["step (_, (s,i)) = (0,(case forest i of x:_ -> extendTree x) s)"]
    "no alternative of this case matches"
  -- A later use cannot supply evidence for an eager match, even if
  -- specialization suspends the choice of function until application.
  let eager body = ["step (_, (s,i)) =", "  let xs = forest i",
                    "      f = case xs of x:_ -> extendTree x", "  in " ++ body]
  reject 92 "LateGuard" (eager "if null xs then (s,i) else (s,f s)")
    ":3:11: cannot prove: no alternative of this case matches"
  reject 92 "UnusedMatch" (eager "(s,i)") "no alternative of this case matches"
  let lambda = "(\\(x:_) -> extendTree x) xs"
      eagerLambda body = ["step (_, (s,i)) =", "  let xs = forest i",
                          "      f = " ++ lambda, "  in " ++ body]
  reject 92 "LateLambdaGuard" (eagerLambda "if null xs then (s,i) else (s,f s)")
    ":3:12: cannot prove: the argument does not match the lambda's pattern"
  reject 92 "UnusedLambdaMatch" (eagerLambda "(s,i)") "the argument does not match the lambda's pattern"
  fixture "GuardedLambda" ["step (_, (s,i)) =", "  let xs = forest i",
    "  in if nonempty xs then", "       let f = " ++ lambda, "       in (s,f s)", "     else (s,i)"]
  program (scratch "GuardedLambda") "[]\n[3,4]\n[0]\n" "0\n3\n0\n"
  fixture "EmptyLambda" ["step (_, (s,i)) = let xs = forest i in",
    "  if null xs then let f = (\\[] -> extendTree s) xs in (s,f s) else (i,i)"]
  program (scratch "EmptyLambda") "[3,4]\n[]\n" "[3, 4]\n[0, 0, 3, 4]\n"
  -- A partial helper can return a closure. The match is required at
  -- the original call, including when the closure is never applied.
  fixture "EmptyHelper" ["step (_, (s,i)) = let xs = forest i in",
    "  if null xs then let f = pick xs s in (s,f s) else (i,i)",
    "pick [] a = extendTree a"]
  program (scratch "EmptyHelper") "[3,4]\n[]\n" "[3, 4]\n[0, 0, 3, 4]\n"
  let eagerHelper body = ["step (_, (s,i)) =", "  let xs = forest i",
                          "      f = pick xs", "  in " ++ body, "pick [] = extendTree"]
  reject 92 "LateHelperGuard" (eagerHelper "if null xs then (s,f s s) else (s,i)")
    ":3:11: cannot prove: no clause of @LateHelperGuard.pick matches"
  reject 92 "UnusedHelperMatch" (eagerHelper "(s,i)") "no clause of @UnusedHelperMatch.pick matches"
  reject 92 "KnownMismatch" ["step (_, (s,i)) = let f = pick [s] in (s,f i i)", "pick [] = extendTree"]
    "no clause of @KnownMismatch.pick matches"
  reject 96 "GuardedHelperCheck" ["step (_, (s,i)) = let xs = forest i in",
    "  if null xs then let f = pick xs i in (s,i) else (s,i)",
    "pick [] a = extendTree (assert (\\_ -> False) a)"] "the value must satisfy its annotation"
  reject 96 "GuardedLambdaCheck" ["step (_, (s,i)) = let xs = forest i in",
    "  if nonempty xs then let f = (\\(x:_) -> extendTree (assert (\\_ -> False) x)) xs in (s,i) else (s,i)"]
    "the value must satisfy its annotation"
  reject 92 "NestedMatch" ["step (_, (s,i)) = let f = case forest i of [] -> extendTree s; x:y:_ -> trimTree x in (s,i)"]
    "no alternative of this case matches"
  reject 96 "UnusedChoice" ["step (_, (s,i)) =",
    "  let f = if nonempty (forest i) then extendTree (assert (\\_ -> False) s) else trimTree i",
    "  in (s,i)"] "the value must satisfy its annotation"
  fixture "GuardedChoice" ["step (_, (s,i)) =", "  let xs = forest i",
    "      f = if null xs then extendTree s else (case xs of x:_ -> trimTree x)",
    "  in (s,f i)"]
  program (scratch "GuardedChoice") "[]\n[3,4]\n[1]\n" "0\n1\n0\n"
  fixture "NestedChoice" ["choose [] = extendTree", "choose (_:_) = trimTree",
    "step (_, (s,i)) = let f = if fewerChildren s i then choose (forest i) else extendTree in (i,f s i)"]
  program (scratch "NestedChoice") "2\n1\n3\n0\n" "0\n3\n0\n3\n"
  fixture "ClauseCallback" ["step (_, (s,i)) = (s,map (choose (forest i)) [s,i])",
    "choose [] = trimTree emptyTree", "choose (x:_) = extendTree x"]
  program (scratch "ClauseCallback") "[]\n[2,1]\n[4]\n" "2\n[2, 4]\n[4, 5]\n"
  fixture "StagedClauses" ["choose [] = extendTree", "choose (_:_) = trimTree",
    "step (_, (s,i)) = let f = choose (forest i) s in (i,f i)"]
  program (scratch "StagedClauses") "3\n1\n0\n2\n" "0\n2\n1\n0\n"
  let unusedClauses lastClause = ["step (_, (s,i)) = let f = choose (forest i) in (s,i)",
                                  "choose [] = extendTree emptyTree",lastClause]
  reject 92 "MissingClause" (unusedClauses "choose (x:y:_) = trimTree x")
    "no clause of @MissingClause.choose matches"
  reject 96 "UnusedClauseCheck" (unusedClauses "choose (x:_) = trimTree (assert (\\_ -> False) x)")
    "the value must satisfy its annotation"
  -- Each application may still leave a choice of functions. Keep the
  -- earlier arguments in order, including across recursive callbacks.
  fixture "StagedChoice" ["step (_, (s,i)) =",
    "  let op = if fewerChildren s i then forward else backward",
    "      firstArg = op s", "      secondArg = firstArg i", "  in (i,secondArg i)",
    "forward x y z = extendTree (trimTree y x) z",
    "backward x y z = trimTree (trimTree x y) z"]
  program (scratch "StagedChoice") "3\n1\n2\n0\n" "6\n1\n3\n2\n"
  fixture "StagedMap" ["step (_, (s,i)) =",
    "  let f = (if fewerChildren s i then addN else subN) (spine s)",
    "  in (i,map f (map spine (forest i)))", "addN a b = a + b", "subN a b = a - b"]
  program (scratch "StagedMap") "[3,1]\n[1]\n[4,2,1]\n[]\n" "[3, 1]\n(1, 0)\n[5, 3, 2]\n0\n"
  fixture "StagedCase" ["step (_, (s,i)) =",
    "  let f = (case forest i of [] -> trimTree; x:_ -> (\\a b -> extendTree x (trimTree a b))) s",
    "  in (i,f i)"]
  program (scratch "StagedCase") "[3,1]\n[1]\n[4,2,1]\n[]\n" "3\n2\n4\n[4, 2, 1]\n"
  -- An unused partial application must still check the selected arm.
  reject 96 "UnusedStagedChoice" ["step (_, (s,i)) =",
    "  let f = (if fewerChildren s i then (\\a -> extendTree (assert (\\_ -> False) a)) else trimTree) s",
    "  in (s,i)"] "the value must satisfy its annotation"
  reject 92 "UnusedStagedCase" ["step (_, (s,i)) =",
    "  let f = (case forest i of [] -> trimTree; x:y:_ -> extendTree) s",
    "  in (s,i)"] "no alternative of this case matches"
  reject 60 "LiteralCall" ["step (_, (s,i)) = (0,(case (s,i) of (a,b) -> 0) s)"]
    "cannot unify Nat with"
  reject 96 "CaseBody" ["step (_, (s,i)) = (0,(case (s,i) of (a,b) -> extendTree (assert (\\_ -> False) a)) i)"]
    "the value must satisfy its annotation"
  reject 96 "CapturedCheck" [zipped,"use p = let f = pick p in f (snd p)",
    "pick (x,_) = extendTree (assert (\\_ -> False) x)"] "the value must satisfy its annotation"
  accept "Impossible" ["bad x = x % 0","wrapped x = let q = 1 in x % 0"]
  reject 93 "ImpossibleCall" ["import Impossible","step _ = (0,bad 1)"] "expected Positive"
  reject 93 "ImpossibleLet" ["import Impossible","step _ = (0,wrapped 1)"] "expected Positive"
  reject 93 "ImpossiblePromise" ["bad :: Nat -> Nat","bad x = x % 0"] "expected Positive"
  reject 93 "ImpossibleConstant" ["bad x = x % 0","unused = bad 1"] "expected Positive"
  accept "LazyLambda" ["bad = \\n -> 10 % 0"]
  reject 93 "StrictAlias" ["bad = let x = 10 % 0 in id"] "expected Positive"
  reject 93 "StrictArgument" ["bad = const id (10 % 0)"] "expected Positive"
  reject 90 "StrictClosure" ["loop x = loop x","bad = const id (loop 0)"] "cannot bound"
  reject 93 "ImpossibleProof" ["bad x = x % 0","law check n = bad n == 0"] "expected Positive"
  accept "PositiveSquare" ["step ((n,_),_) = ((),1 / ((n+1)*(n+1)))"]
  fixture "SquareRemainder" ["step ((_,n),_) = ((),17 % ((n+1)*(n+1)))"]
  program (scratch "SquareRemainder") "0\n1\n2\n3\n4\n" "0\n1\n8\n1\n17\n"
  -- The same product is available before either guard and in both
  -- branches. Only the positive branch may use it as a divisor.
  let guardedProduct other =
        ["step ((n,m),_) = let d = n*m in if n > 0 && m > 0 then (n / d,m % (m*n)) else " ++ other]
  accept "GuardedProduct" (guardedProduct "(0,n)")
  reject 93 "ProductOtherArm" (guardedProduct "(0,n % d)") "expected Positive"
  accept "NestedProduct" ["step ((n,m),_) = ((),1 / ((n+1)*(m+1)*(m+1)))"]
  forM_ ["m*(n+1)","(n+1)*m","(n-m)*(n+1)"] $ \d ->
    reject 93 "PossiblyZeroProduct" ["step ((n,m),_) = ((),1 / (" ++ d ++ "))"] "expected Positive"
  reject 93 "Uncalled" ["bad :: Nat -> Nat","bad x = 12 % (x - 1)","step (_, (s,_)) = (s,bad 2)"] "cannot prove"
  reject 93 "Callback" ["use :: (Nat -> Bool) -> Nat -> Nat",
                     "use f n = if f n then 0 else 10 % n",
                     "step (_, (s,_)) = (s,use (\\x -> True) 0)"] "cannot prove"
  -- A recursive definition alone promises no independent proof. The
  -- demand can cross modules, occur in a proof, or discard its result.
  accept "Loop" ["loop x = loop x"]
  api (scratch "Loop") ["loop : a -> b [checked at use]"]
  fixture "LoopAlias" ["import Loop", "alias = loop", "safe :: Nat -> Nat", "safe n = n"]
  outTypes <- lines <$> success ["types",scratch "LoopAlias"] ""
  unless (all (`elem` outTypes) ["alias : a -> b [checked at use]", "safe : Nat -> Nat"])
    (fail ("unexpected inferred and declared types " ++ show outTypes))
  accept "IdleClient" ["import Loop", "step = snd"]
  accept "UnusedCallback" ["import Loop", "step (_, (s,i)) = (s,const i loop)"]
  reject 90 "ActiveClient" ["import Loop", "step (_, (s,i)) = (s,loop i)"] "cannot bound"
  reject 90 "StrictLoop" ["loop x = loop x", "c = 1 + loop 0"] "cannot bound"
  reject 90 "DiscardedLoop" ["loop x = loop x", "step (_, (s,i)) = let y = loop i in (s,i)"] "cannot bound"
  reject 90 "SignedLoop" ["loop :: Nat -> Nat", "loop x = loop x"] "cannot bound"
  reject 90 "GuardedLoop" ["loop x requires x > 0", "loop x = loop x"] "cannot bound"
  reject 90 "LawLoop" ["loop x = loop x", "law test n = const True (loop n)"] "cannot bound"
  reject 61 "Store" ["bad = (id,0)"] "cannot store"
  reject 60 "TreeAsNumber" ["step (_, (s,x)) = (s,x + 1)"] "cannot unify"
  reject 60 "Child" ["data Tree = Leaf | Branch Tree Tree",
                  "bad = descend (structure Tree) visit","visit keep call layer x = call Leaf x"] "abstract"
  reject 77 "Escape" ["data Tree = Leaf | Branch Tree Tree",
                   "bad = descend (structure Tree) visit","visit keep call (R (child,_)) x = child"] "escapes"
  reject 53 "Cycle" ["import Cycle"] "cyclic import"
  reject 75 "Incomplete" ["only :: Bool -> Nat","only True = 1"] "non-exhaustive"

  api (example "LayeredTree") ["type Tree.Layer a child0",
    "Tree.iso : LayerIso (Tree a)",
    "Tree.recursive : Recursive (Tree a)", "Tree.corecursive : Corecursive (Tree a)",
    "Tree.Layer.Leaf : a -> Tree.Layer a b","Tree.Layer.Node : a -> a -> Tree.Layer b a",
    "Tree.project : Tree a -> Tree.Layer a (Tree a)",
    "Tree.embed : Tree.Layer a (Tree a) -> Tree a","Tree.Layer.functor : Functor (Tree.Layer a)"]
  program (example "TreeFolds") "[2,3,4]\n[5,1]\n" "(9, 9)\n(6, 6)\n"
  program "test/cases/ok_layer.tel" "3\n0\n" "(5, 12)\n(5, 9)\n"
  let carrier = ["import Recursion","data Tree a = Leaf a | Node (Tree a) (Tree a)","derive Layer Tree"]
      readOnly = "export (Tree, Tree.Layer, Tree.Layer.Leaf, Tree.Layer.Node, Tree.recursive, sample)"
  accept "ReadTree" (carrier ++ [readOnly,"sample n = Node (Leaf n) (Leaf 1)"])
  accept "UseTree" ["import ReadTree","import Recursion",
    "law mapIdentity xs = fmap (layerOps Tree.recursive) id xs === xs",
    "add :: Layer (Tree Nat) Nat -> Nat","add (Tree.Layer.Leaf x) = x",
    "add (Tree.Layer.Node l r) = l + r","total = cata Tree.recursive add",
    "step (_, (s,i)) = (s,total (sample (readNat 0 i)))"]
  program (scratch "UseTree") "2\n5\n" "3\n6\n"
  program "test/cases/ok_recursive.tel" "4\n7\n" "(6, 42)\n(9, 42)\n"
  reject 14 "HiddenWriter" ["import ReadTree","bad = Tree.corecursive"] "private name Tree.corecursive"
  reject 14 "HiddenPair" ["import ReadTree","bad = Tree.iso"] "private name Tree.iso"
  reject 14 "HiddenMap" ["import ReadTree","bad = Tree.Layer.functor"] "private name Tree.Layer.functor"
  reject 72 "WrongDirection" ["import ReadTree","import Recursion","bad x = build Tree.recursive x"]
    "does not supply Corecursive"
  reject 14 "NoBuilder" ["import ReadTree","bad = Tree.embed"] "private name Tree.embed"
  reject 14 "NoLayerShape" ["import ReadTree","bad = structure Tree.Layer"] "no visible structure"
  reject 14 "NoTreeShape" ["import ReadTree","bad = structure Tree"] "no visible structure"
  accept "OpaqueTree" (carrier ++ ["export (Tree, sample)", "sample n = Tree.embed (Tree.Layer.Leaf n)"])
  reject 64 "NoAssociation" ["import Recursion","import OpaqueTree",
    "bad :: Layer (Tree Nat) Nat -> Nat","bad _ = 0"] "no visible derived layer"
  reject 79 "LeakingLayer" (carrier ++ ["export (Tree, Tree.project)"]) "private domain"
  reject 79 "LeakingMap" (carrier ++ ["export (Tree, Tree.Layer.functor)"]) "private domain"
  reject 79 "LeakingReader" (carrier ++ ["export (Tree, Tree.recursive)"]) "private domain"
  reject 79 "LeakingWriter" (carrier ++ ["export (Tree, Tree.corecursive)"]) "private domain"
  reject 79 "LeakingPair" (carrier ++ ["export (Tree, Tree.iso)"]) "private domain"
  reject 79 "OrphanLayer" (carrier ++ ["export (Tree.Layer)"]) "export Tree with Tree.Layer"
  reject 64 "ForeignLayer" ["import Recursion","import ReadTree","derive Layer Tree"] "local data declaration"
  reject 62 "DuplicateLayer" (carrier ++ ["derive Layer Tree"]) "duplicate derive Layer Tree"
  reject 12 "AddMember" ["import ReadTree","Tree.embed x = x"] "cannot bind a qualified name"
  reject 12 "SpoofLayer" ["data Tree.Layer r = Spoof r"] "cannot bind a qualified name"
  reject 12 "SpoofConstructor" (carrier ++ ["data Forged = Tree.Layer.Leaf"]) "cannot bind a qualified name"
  reject 66 "NoChildren" ["import Recursion","data Box a = Box a","derive Layer Box"] "direct recursive field"
  reject 66 "NestedLayer" ["import Recursion","data T = End | Next (List T)","derive Layer T"] "in Next, field"
  reject 66 "Irregular" ["import Recursion","data T a = End | Next (T Nat)","derive Layer T"] "in Next, field"
  let cycleGroup = ["import Recursion","data Other = Other (List T)","data T = End | Next T Other"]
  accept "OrdinaryCycle" cycleGroup
  reject 66 "MutualLayer" (cycleGroup ++ ["derive Layer T"]) "recursive declaration cycle"
  accept "LayerKinds" ["import Recursion","data Uses f = Wrap (Tree.Layer f Bool)",
    "derive Layer Tree","data Tree f = Tip (f Nat) | Fork (Tree f) Nat (Tree f)",
    "data TreeF child0 = LeafF child0 | NodeF (TreeF child0)","derive Layer TreeF",
    "mapOne = fmap Tree.Layer.functor","wrap :: Uses List","wrap = Wrap (Tree.Layer.Tip [2])",
    "unwrap :: Layer (Fix f) a -> f a","unwrap x = x"]
  api (scratch "LayerKinds") ["type TreeF.Layer child0 child1","wrap : Uses List",
    "mapOne : (a -> b) -> Tree.Layer f a -> Tree.Layer f b"]
  accept "Dotted.name" (carrier ++ ["sample = Tree.project (Leaf 1)"])
  let foldLayer = carrier ++
        ["fold :: Functor (Layer t) -> (t -> Layer t t) -> (Layer t a -> a) -> t -> a",
         "fold ops out alg = cataWith ops out alg"]
      algebra = ["add (Tree.Layer.Leaf n) = n","add (Tree.Layer.Node l r) = l + r"]
  accept "DeferredLayer" (foldLayer ++ algebra ++
    ["again :: t -> Layer (Fix (Layer t)) a -> Layer t a","again _ x = x",
     "total t = fold Tree.Layer.functor (let out x = Tree.project x in out) add t",
     "pick :: Functor (Layer t) -> t -> t","pick _ t = t",
     "chosen :: Tree Nat -> Tree Nat","chosen = pick Tree.Layer.functor",
     "step (_, (s,i)) = (s,total (chosen (Leaf (readNat 0 i))))"])
  program (scratch "DeferredLayer") "3\n" "3\n"
  reject 65 "AmbiguousLayer" (foldLayer ++ ["bad = fold Tree.Layer.functor"]) "cannot determine carrier"
  reject 65 "AmbiguousCarrier" ["import Recursion","keep :: (t -> Nat) -> Layer t a -> Layer t a",
    "keep _ x = x","bad = keep (const 0)"] "ambiguous carrier"
  reject 65 "IndependentLayers" ["import Recursion","bad :: t -> u -> Layer t a -> Layer u a",
    "bad _ _ x = x"] "cannot determine carrier"
  reject 65 "NoLayerReader" ["import Recursion","bad :: Recursive Nat -> Nat","bad _ = 1"]
    "no visible derived layer"
  reject 60 "WrongMap" (carrier ++ ["implementation wrong :: Recursive (Tree a) where",
    "  observe = Tree.project","  layerOps = listOps"]) "cannot unify List with Tree.Layer"
  reject 60 "WrongBuilderMap" ["import Recursion","bad :: Functor g -> Recursive (Fix f)",
    "bad ops = implementation","  observe = project","  layerOps = ops"] "Functor for the result's layer"
  reject 66 "StoredMap" (carrier ++ ["data Box = Box (Functor (Layer (Tree Nat)))"]) "cannot store Functor"
  reject 60 "SpecialReader" (carrier ++ ["implementation wrong :: Recursive (Tree a) where",
    "  observe _ = Tree.Layer.Leaf 0","  layerOps = Tree.Layer.functor"]) "abstract"
  reject 90 "ReaderLoop" (carrier ++ algebra ++ ["implementation again :: Recursive (Tree Nat) where",
    "  observe t = Tree.Layer.Node t t","  layerOps = Tree.Layer.functor",
    "total :: Tree Nat -> Nat","total = cata again add"]) "cannot bound the recursion"
  accept "LayerEvidence" (carrier ++
    ["interface Both t extends Recursive t, Corecursive t",
     "implementation access :: Both (Tree a) where",
     "  observe = Tree.project","  layerOps = Tree.Layer.functor","  build = Tree.embed",
     "law unit r x = fmap (layerOps r) id x === x",
     "law fixedUnit f x = fmap (layerOps (fixed f)) id x === x",
     "law comp r p q x = fmap (layerOps r) q (fmap (layerOps r) p x) === fmap (layerOps r) (compose q p) x",
     "readLeaf (Leaf n) = n","readLeaf _ = 0",
     "step (_, (s,i)) = (s, readLeaf (build access (observe access (Leaf (readNat 0 i)))))"])
  program (scratch "LayerEvidence") "7\n" "7\n"
  reject 99 "MixedReaders" (carrier ++
    ["law mixed r s p q x = fmap (layerOps (s :: Recursive (Tree Nat))) q",
     "  (fmap (layerOps (r :: Recursive (Tree Nat))) p x) === fmap (layerOps r) (compose q p) x"])
    "cannot prove mapping equation"
  reject 99 "NoInverse" ["import Recursion","law inverse r w x = build w (observe r x) === x"] "cannot prove"
  accept "WriteTree" (carrier ++ ["export (Tree, Tree.Layer, Tree.Layer.Leaf, Tree.corecursive, readLeaf)",
    "readLeaf (Leaf n) = n","readLeaf _ = 0"])
  accept "UseWriter" ["import WriteTree","import Recursion",
    "step (_, (s,i)) = (s,readLeaf (build Tree.corecursive (Tree.Layer.Leaf (readNat 0 i))))"]
  program (scratch "UseWriter") "7\n" "7\n"
  reject 14 "HiddenReader" ["import WriteTree","bad = Tree.recursive"] "private name Tree.recursive"
  reject 72 "WriterAsPair" ["import WriteTree","import Recursion",
    "bad = (Tree.corecursive :: LayerIso (Tree Nat))"] "does not supply LayerIso"
  copyFile "test/cases/ok_layer_iso.tel" (scratch "Mirrored")
  program (scratch "Mirrored") "7\n2\n" "(7, 1)\n(2, 1)\n"
  let pairs = ["import Recursion","import Mirrored"]
  accept "PairLaws" (pairs ++
    ["law named x = build Tree.iso (observe Tree.iso x) === x",
     "law custom y = observe mirror (build mirror y) === y",
     "law generic f x = build (fixed f) (observe (fixed f) x) === x",
     "law fixedLayer x = observe (fixed Tree.Layer.functor) (build (fixed Tree.Layer.functor) x) === x"])
  reject 99 "MixedPairs" (pairs ++ ["law mixed x = build Tree.iso (observe mirror x) === x"])
    "cannot prove layer equation"
  reject 99 "SeparateParents" (pairs ++ ["law mixed x = build Tree.corecursive (observe Tree.recursive x) === x"])
    "cannot prove layer equation"
  reject 99 "DifferentMaps" ["import Recursion","law mixed f g x = build (fixed f) (observe (fixed g) x) === x"]
    "cannot prove layer equation"
  let relay = ["import Recursion","choose :: LayerIso t -> LayerIso t -> LayerIso t",
               "choose p q = implementation","  observe = observe p","  layerOps = layerOps p"]
  accept "Relay" (relay ++ ["  build = build p",
    "law same p q x = build (choose p q) (observe (choose p q) x) === x"])
  reject 99 "MixedArguments" (relay ++ ["  build = build p",
    "law mixed p q x = build (choose p q) (observe (choose q p) x) === x"]) "cannot prove layer equation"
  reject 99 "MixedProvider" (relay ++ ["  build = build q"]) "cannot prove law choose.treeRoundTrip"
  accept "CustomFix" ["import Recursion","implementation local :: LayerIso (Fix List) where",
    "  observe = project","  build = embed","  layerOps = listOps"]
  reject 99 "UnusedChild" (carrier ++ ["interface Child t extends LayerIso t",
    "implementation wrong :: Child (Tree Nat) where","  observe = Tree.project",
    "  build _ = Leaf 42","  layerOps = Tree.Layer.functor"]) "cannot prove law wrong.treeRoundTrip"
  reject 99 "OneSided" ["import Recursion","data Stack = End | Next Stack","derive Layer Stack",
    "discard Stack.Layer.End = End","discard (Stack.Layer.Next x) = x",
    "implementation half :: LayerIso Stack where","  observe x = Stack.Layer.Next x",
    "  build = discard","  layerOps = Stack.Layer.functor"] "cannot prove law half.layerRoundTrip"
  let alternate = ["import Recursion","interface Alternate t where",
        "  get :: t -> Layer t t","  put :: Layer t t -> t","  law trip z = z === put (get z)"]
  accept "Alternate" (alternate ++ ["law aligned p x = put p (get p x) === x"])
  reject 99 "Converse" (alternate ++ ["law other p x = get p (put p x) === x"]) "cannot prove layer equation"
  reject 68 "InvalidRoundTrip" (init alternate ++ ["  law invalid x = get (get x) === x"])
    "expected an unconditional round trip"
  -- The second split would need 1 + 2^6 cases. Never accept a prefix.
  reject 99 "LayerCaseLimit" ["import Recursion","data Wide = End | Fork Wide Wide Wide Wide Wide Wide",
    "derive Layer Wide","out (Fork End a b c d e) = Wide.Layer.Fork End a b c d e",
    "out t = Wide.project t","implementation deep :: LayerIso Wide where",
    "  observe = out","  build = Wide.embed","  layerOps = Wide.Layer.functor"] "layer case limit"
  accept "Flipped" ["import Recursion","data Bit = End | Join Bit Bit","derive Layer Bit",
    "out End = Bit.Layer.Join End End","out (Join End End) = Bit.Layer.End",
    "out (Join l r) = Bit.Layer.Join l r","into Bit.Layer.End = Join End End",
    "into (Bit.Layer.Join End End) = End","into (Bit.Layer.Join l r) = Join l r",
    "implementation flipped :: LayerIso Bit where","  observe = out","  build = into",
    "  layerOps = Bit.Layer.functor"]
  reject 90 "InverseLoop" ["import Recursion","import Flipped","count Bit.Layer.End = 1",
    "count (Bit.Layer.Join l r) = 1 + l + r","step (_, (s,i)) = (s,cata flipped count End)"]
    "cannot bound the recursion"
  reject 64 "MissingRecursion" (drop 1 carrier) "requires import Recursion"
  fixture "Recursion" ["data Layer a b = Local b"]
  reject 64 "SiblingRecursion" carrier "requires import Recursion"
