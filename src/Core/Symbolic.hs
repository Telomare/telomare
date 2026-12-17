-- | Abstract execution of the cost program for every valid boundary.
-- D = digits (2 * (|state| + |input|) + 3), so D >= 2. The caller
-- adds the inherited boundary reserve H0 to the extra space bound.
module Core.Symbolic
  ( Affine(..), atWidth, within, render, bounds, certifyAll ) where

import Control.Monad (when)
import Control.Monad.State.Strict
import Data.List (minimumBy)
import Data.Ord (comparing)
import Numeric.Natural (Natural)
import Core.Cost (Model)
import Core.CostProgram (localReport)
import Core.Library (Prim(..),matchPrim)
import Core.Report (Field(..),fieldName)
import Core.Term

data Affine = Affine !Natural !Natural deriving (Eq,Show)

atWidth :: Natural -> Affine -> Natural
atWidth d (Affine a b) = a + b*d

-- Necessary and sufficient on the whole ray D >= 2.
within :: Affine -> Affine -> Bool
within x@(Affine _ b) y@(Affine _ d) = b <= d && atWidth 2 x <= atWidth 2 y

render :: Affine -> String
render (Affine a 0) = show a
render (Affine a b) = (if a == 0 then "" else show a ++ "+") ++
                      (if b == 1 then "" else show b) ++ "D"

plus :: Affine -> Affine -> Affine
plus (Affine a b) (Affine c d) = Affine (a+c) (b+d)

upper :: Affine -> Affine -> Affine
upper x@(Affine a b) y@(Affine c d)
  | within x y = y
  | within y x = x
  | otherwise = Affine (max a c) (max b d)

-- A cell denotes a logical pair, including when its representation is
-- compressed. A number is a numeral with a constant lower bound and an
-- optional affine upper bound. Unknown includes every tree.
data A = Unknown | Cell A A | Number !Natural !(Maybe Affine)

constant :: Natural -> A
constant n = Number n (Just (Affine n 0))

pair :: A -> A -> A
pair (Number _ (Just (Affine 0 0))) (Number n u) =
  Number (n+1) (plus (Affine 1 0) <$> u)
pair a b = Cell a b

first, second :: A -> A
first (Cell a _) = a
first Number{} = constant 0
first Unknown = Unknown
second (Cell _ b) = b
second (Number n u) = Number (dec n) (shrink <$> u)
  where
    dec x = x - min 1 x
    shrink (Affine a b) = Affine (dec a) b
second Unknown = Unknown

zero :: A -> Maybe Bool
zero (Number _ (Just (Affine 0 0))) = Just True
zero (Number n _) | n > 0 = Just False
zero Cell{} = Just False
zero _ = Nothing

merge :: A -> A -> A
merge (Cell a b) (Cell c d) = pair (merge a c) (merge b d)
merge (Number n x) (Number m y) = Number (min n m) (upper <$> x <*> y)
-- A positive numeral also denotes a pair with head zero. Width
-- metadata for an empty subtree can have this compressed form.
merge n@Number{} c@Cell{} | zero n == Just False = merge (Cell (constant 0) (second n)) c
merge c@Cell{} n@Number{} = merge n c
merge _ _ = Unknown

-- Arithmetic library definitions operate on spine lengths. In
-- particular, add on a nonnumeric left operand can return a tree.
primitive :: Prim -> A -> A
primitive p x = case (p,first x,second x) of
  (PAdd,Number n a,Number m b) -> Number (n+m) (plus <$> a <*> b)
  (PAdd,Number n _,_) -> Number n Nothing
  (PMonus,Number _ u,_) -> Number 0 u
  (PLt,a,b) | smaller a b -> constant 1
            | smallerEq b a -> constant 0
            | otherwise -> bit
  (PEq,_,_) -> bit
  (PMul,_,_) -> Number 0 Nothing
  _ -> Unknown
  where
    bit = Number 0 (Just (Affine 1 0))
    smaller (Number _ (Just (Affine a 0))) (Number b _) = a < b
    smaller _ _ = False
    smallerEq (Number _ (Just (Affine a 0))) (Number b _) = a <= b
    smallerEq _ _ = False

type Analysis = StateT Int (Either String)

-- Use the same canonical definitions as the core interpreter. Keep a
-- conditional together to avoid losing correlation between its flags.
interpret :: Term -> A -> Analysis A
interpret t = pipeline (chain t)
  where
    pipeline [] x = pure x
    pipeline ts@(op:rest) x = do
      fuel <- get
      when (fuel <= 0) (lift (Left "symbolic analysis limit reached"))
      put (fuel-1)
      case matchPrim ts of
        Just (p,n) -> pipeline (drop n ts) (primitive p x)
        Nothing -> instruction op x >>= pipeline rest
    instruction Zero _ = pure (constant 0)
    instruction Fst x = pure (first x)
    instruction Snd x = pure (second x)
    instruction (Pair f g) x = pair <$> interpret f x <*> interpret g x
    instruction (IfZero test yes no) x = do
      c <- interpret test x
      case zero c of
        Just True -> interpret yes x
        Just False -> interpret no x
        Nothing -> merge <$> interpret yes x <*> interpret no x
    instruction (Repeat body) x = loop (64::Int) (first x) (second x)
      where
        loop k count s
          | zero count == Just True = pure s
          | k == 0 = lift (Left "loop exceeds symbolic unrolling limit")
          | otherwise = do
              r <- interpret body s
              let next = second r
                  continue = loop (k-1) (second count) next
              result <- case zero (first r) of
                Just True -> pure next
                _ | Number _ (Just (Affine _ 0)) <- count ->
                      if zero (first r) == Just False then continue else merge next <$> continue
                  | otherwise -> lift (Left "unbounded loop in cost program")
              pure (if zero count == Nothing then merge s result else result)
    instruction _ _ = lift (Left "unsupported cost program instruction")

-- localReport returns (value,((time,extra space),(peak,allocation))).
-- The wrapper always caps extra space by allocation, even when merging
-- branches loses a precise bound on peak storage.
bounds :: Model -> Term -> Either String [(Field,Affine)]
bounds model t = do
  let size = Number 0 Nothing
      boundary = pair (pair size size) (pair Unknown Unknown)
      width = pair (Number 3 Nothing) (pair (Number 2 (Just (Affine 0 1))) (Number 4 Nothing))
      result = interpret (canon (localReport model t)) (pair boundary width)
      bound _ (Number _ (Just n)) = Right n
      bound f _ = Left ("no affine bound for " ++ fieldName f)
  r <- evalStateT result 500000
  let report = first (second r)
  time <- bound Time (first report)
  allocation <- bound Allocation (second (second (second r)))
  let space = case bound Space (second report) of
        Right s | within s allocation -> s
        _ -> allocation
  pure [(Time,time),(Space,space),(Allocation,allocation)]

-- Every eligible candidate has a universal proof. Prefer slower growth,
-- then smaller constants, in time/space/allocation order. A smaller upper
-- bound does not by itself establish pointwise dominance of predictors.
certifyAll :: [(Field,Affine)] -> [Either String [(Field,Affine)]] -> Maybe Int
certifyAll caps results =
  let fits bs (field,limit) = maybe False (\v -> within v limit) (lookup field bs)
      feasible = [(i,bs) | (i,Right bs) <- zip [0..] results, all (fits bs) caps]
      rank (_,bs) = [(b,a) | (_,Affine a b) <- bs]
  in case feasible of
       [] -> Nothing
       _ -> Just (fst (minimumBy (comparing rank) feasible))
