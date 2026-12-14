-- Portable accounting for one instruction. The plan supplies the
-- allocation bound and root sizes, not heap addresses or visit marks.
module SumWindowRule (rule,withRoots,update,updateWith,foldRoots,State(..),encode,encodeWith,decode,step) where

import Core.Build
import Core.Eval (evalWith)
import Core.Library (addT,monusT)
import Core.Term (Term)
import Core.Value
import Numeric.Natural

data State = State !Natural !Natural !Natural !Natural !Natural deriving (Eq,Show)

-- Input (capacity, slack, pinned, allocation, root list, state).
-- State (current, credit, peak, cumulative, checks).
rule :: Term
rule = withRoots foldRoots

foldRoots :: E -> E -> G E
foldRoots roots base = do
  name <- fresh "roots"
  let rest = Fs (V name)
      total = Sn (V name)
      body = oneE :& Sn rest :& ap2 addT total (Fs rest)
  pure (Sn (Loop roots (roots :& base) (name,body)))

-- The generator runs inside the refresh branch's let-insertion scope.
withRoots :: (E -> E -> G E) -> Term
withRoots accumulate = lam $ \x -> do
  let c = Fs x
      slack = Fs (Sn x)
      pinned = Fs (Sn (Sn x))
      a = Fs (Sn (Sn (Sn x)))
      roots = Fs (Sn (Sn (Sn (Sn x))))
      old = Sn (Sn (Sn (Sn (Sn x))))
  update (accumulate roots) c slack pinned a old

-- Block generation can read the surrounding size bindings directly,
-- without packaging a frame for a separate call.
update :: (E -> G E) -> E -> E -> E -> E -> E -> G E
update = updateWith share ifz

updateWith :: Monad m => (E -> m E) -> (E -> m E -> m E -> m E)
           -> (E -> m E) -> E -> E -> E -> E -> E -> m E
updateWith share ifz accumulate c slack pinned a old = do
  let current = Fs old
      credit = Fs (Sn old)
      peak = Fs (Sn (Sn old))
      attempts = Fs (Sn (Sn (Sn old)))
      checks = Sn (Sn (Sn (Sn old)))
      add = ap2 addT
      sub = ap2 monusT
      save b left count =
        b :& left :& add peak (sub b peak) :& add attempts a :& count
      skip = do
        b <- share (add current a)
        pure (save b (sub credit a) checks)
      refresh = do
        b <- accumulate (add pinned (Sn a)) >>= share
        let free = Sn (sub c b)
        pure (save b (sub slack (sub slack free)) (sucE checks))
  ifz a (pure old) (ifz (sub a credit) skip refresh)

encode :: Natural -> Natural -> Natural -> Natural -> [Natural] -> State -> Val
encode c w p a roots = encodeWith c w p a (listV (map N roots))

encodeWith :: Natural -> Natural -> Natural -> Natural -> Val -> State -> Val
encodeWith c w p a roots (State b k l n j) =
  foldr1 pairV (map N [c,w,p,a] ++ [roots] ++ map N [b,k,l,n,j])

decode :: Val -> State
decode v = State (at 0) (at 1) (at 2) (at 3) (num (tails !! 4))
  where
    tails = iterate sndV v
    at i = num (fstV (tails !! i))
    num (N n) = n
    num _ = error "nonnumeric window state"

step :: Natural -> Natural -> Natural -> Natural -> [Natural] -> State -> State
step c w p a roots st = decode (run (encode c w p a roots st))
  where run = evalWith True rule
