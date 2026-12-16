module Unify where

import Control.Monad.State.Strict
import qualified Data.IntMap.Strict as IM

-- Only U variables can be solved. In particular D, P, Q and the signature
-- constructor K are rigid. Arrows also stand for curried static arguments.
data Ty = U Int | Atom String | Rigid Int | Index Int | List Ty | K Ty | Bin String Ty Ty
        | AtLeast Integer Ty deriving (Eq, Show)
infixr 2 ~>
(~>), prod, plus :: Ty -> Ty -> Ty
(~>) = Bin "→"
prod = Bin "×"
plus = Bin "+"

one, nat, txt, work, index :: Ty
one = Atom "1"
nat = Atom "Nat"
txt = Atom "Text"
work = Atom "Work"
index = Index 0

pretty :: Ty -> String
pretty (U i) = "?" ++ show i
pretty (Atom a) = a
pretty (Rigid i) = "S#" ++ show i
pretty (Index 0) = "D"
pretty (Index i) = "D" ++ show (i+1)
pretty (List a) = "List " ++ pretty a
pretty (AtLeast 1 (List a)) = "(NonEmpty " ++ pretty a ++ ")"
pretty (AtLeast 1 (Atom "Nat")) = "Positive"
pretty (AtLeast n t) = "(AtLeast " ++ show n ++ " " ++ pretty t ++ ")"
pretty (K a) = "K " ++ pretty a
pretty (Bin op a b) = "(" ++ pretty a ++ " " ++ op ++ " " ++ pretty b ++ ")"

type Infer = StateT (Int, IM.IntMap Ty) (Either String)

run :: Infer a -> Either String a
run m = evalStateT m (0, IM.empty)

reject :: String -> Infer a
reject = lift . Left

freshId :: Infer Int
freshId = do
  (i,s) <- get
  put (i+1,s)
  pure i

fresh :: Infer Ty
fresh = U <$> freshId

resolve :: Ty -> Infer Ty
resolve t@(U i) = gets (IM.lookup i . snd) >>= maybe (pure t) resolve
resolve (List a) = List <$> resolve a
resolve (AtLeast n a) = AtLeast n <$> resolve a
resolve (K a) = K <$> resolve a
resolve (Bin op a b) = Bin op <$> resolve a <*> resolve b
resolve t = pure t

contains :: Ty -> Ty -> Bool
contains needle t = t == needle || case t of
  List a -> contains needle a
  AtLeast _ a -> contains needle a
  K a -> contains needle a
  Bin _ a b -> contains needle a || contains needle b
  _ -> False

unify :: Ty -> Ty -> Infer ()
unify a b = do
  x <- resolve a
  y <- resolve b
  case (x,y) of
    _ | x == y -> pure ()
    (U i,_) | not (contains x y) -> modify (fmap (IM.insert i y))
    (_,U i) | not (contains y x) -> modify (fmap (IM.insert i x))
    (List p,List q) -> unify p q
    (AtLeast m p,AtLeast n q) | m == n -> unify p q
    (K p,K q) -> unify p q
    (Bin f p q,Bin g r s) | f == g -> unify p r >> unify q s
    _ -> reject ("cannot unify " ++ pretty x ++ " with " ++ pretty y)

apply :: Ty -> Ty -> Infer Ty
apply f arg = do
  out <- fresh
  unify f (arg ~> out)
  pure out
