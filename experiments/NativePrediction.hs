-- Experimental implementation of Core.CostProgram on valid step boundaries.
module NativePrediction (native) where

import Core.Cost (Model(..))
import qualified Core.Demand as D
import Core.Library
import Core.Report (Schema(..))
import Core.Term
import Core.Value
import qualified Data.Set as Set
import Numeric.Natural

type Size = Natural
data Desc = Desc { value :: !Val, width :: !Size, fresh :: !Size,
                   heads :: !Size, group :: !Size, back :: !Size,
                   kids :: !(Maybe (Desc,Desc)) }
data Run = Run !Desc !Size !Size !Size
type Action = Desc -> Run

dec :: Size -> Size
dec 0 = 0
dec n = n-1

empty :: Desc
empty = Desc zeroV 0 0 0 0 0 Nothing

-- Keep the prefix approximation even though the host knows the tag.
price :: Val -> Size -> Size
price v w
  | isZero v || not (isZero (fstV v)) = 0
  | isZero t = 1
  | not (isZero (fstV t)) = 0
  | isZero (sndV t) = 2
  | otherwise = digits w
  where t = sndV v

make :: Size -> Desc -> Desc -> (Desc,Size)
make available a b = (Desc v w f h u bb (Just (a,b)),max 1 k)
  where
    v = pairV (value a) (value b)
    w = max (width a) (1+width b)
    k = price v w
    f = max k (1+min available (fresh a+fresh b))
    u = min (dec f) (fresh a+group b)
    h = min u (max (fresh a) (heads b))
    bb = min f (max k (1+back b))

first :: Desc -> Desc
first x
  | isZero v = empty
  | otherwise = maybe (Desc v (width x) n n n n Nothing) fst (kids x)
  where v = fstV (value x)
        n = heads x

split :: Desc -> (Desc,Size)
split x
  | isZero v = (empty,0)
  | otherwise = (r { fresh=max k (fresh r), back=max k (back r) },k)
  where
    v = sndV (value x)
    b = dec (back x)
    f = min (dec (fresh x)) (b+group x)
    u = min (dec f) (group x)
    r = maybe (Desc v (width x) f (min u (heads x)) u b Nothing) snd (kids x)
    k = if isZero (fstV (value x)) then price v (width r) else 0

trim :: D.Mask -> Desc -> Desc
trim mask x = x { kids = case (mask,kids x) of
  (D.Fork a b,Just (l,r)) -> Just (trim a l,trim b r)
  _ -> Nothing }

limitFor :: D.Plan -> Desc -> Size
limitFor (D.Plan count pins) = walk 1
  where
    field i = if Set.member i pins then fresh else group
    walk i x | i == count = field i x
             | otherwise = field i (first x) + walk (i+1) (fst (split x))

refine :: D.Plan -> Size -> Desc -> Desc
refine (D.Plan count pins) limit = fst . walk 1
  where
    field i x | Set.member i pins = (x,0)
              | otherwise = (x { fresh=min (fresh x) (u+back x),
                                 heads=min u (heads x),group=u },back x)
      where u = min limit (group x)
    walk i x
      | i == count = field i x
      | Just (l,r) <- kids x, not (isZero (fstV (value x))) =
          let (a,p) = field i l
              (b,q) = walk (i+1) r
              extra = 1+p+q
          in (x { fresh=min (fresh x) (extra+limit),kids=Just (a,b) },extra)
      | otherwise = (x,fresh x)

loop :: Maybe D.Plan -> D.Mask -> Action -> Action
loop plan mask body x = step (Run x 0 (fresh x) 0)
  where
    adjust = case plan of
      Nothing -> id
      Just proof -> refine proof (limitFor proof (fst (split x)))
    step (Run cur t p a)
      | isZero (value n) = Run s t1 p1 a1
      | isZero (fstV (value y)) = Run u t2 p2 a2
      | otherwise = step (Run (trim mask z) (t2+max 1 kb+kz)
          (max p2 (max (fresh b+fresh u) (fresh z))) (a2+kb+kz))
      where
        n = first cur
        (s,ks) = split cur
        t1 = t+1+ks
        p1 = max p (fresh n+fresh s)
        a1 = a+ks
        Run y ty py ay = body s
        (next,kn) = split y
        u = adjust next
        t2 = t1+ty+kn
        p2 = max p1 (fresh n+max py (fresh u))
        a2 = a1+ay+kn
        (b,kb) = split n
        (z,kz) = make (fresh cur+ks+ay+kn+kb) b u

spine :: Val -> (Size,Size,Size)
spine = goN 0
  where
    goN !p (P _ r) = goN (p+1) r
    goN !p (N n) = (p+n,p,p+digits n)

intrinsic :: Prim -> Action
intrinsic op x = case op of
  PAdd | lb == 0 -> Run a 1 (fresh x) 0
       | pairs == 0 -> numeral wb
       | otherwise -> finish (width a+lb) (fresh a) lb wb
  PMonus -> dropped lb 0 wb
  PMul -> numeral productWork
  PLt -> numeral comparison
  PEq -> numeral comparison
  PDivmod | isZero (fstV result) ->
              if pairs == 0 then finish (width a+1) 0 (digits (la+1)) comparison
              else finish (width a+1) (fresh a) 1 comparison
          | otherwise -> let q = spineLen (fstV result)
                         in dropped (q*lb) (1+digits q) productWork
  where
    result = primVal op (value x)
    a = first x
    (la,pairs,wa) = spine (value a)
    (lb,_,wb) = spine (sndV (value x))
    comparison = min wa wb
    productWork = max 1 wa*wb
    finish w retained k work = Run (Desc result w f f f f Nothing)
                                    (1+work+k) (max (fresh x) f) k
      where f = if isZero result then 0 else retained+k
    numeral = finish (spineLen result) 0 (digits (spineLen result))
    dropped k extra work = finish (width x) (if pairs < k then 0 else fresh a)
      (extra + if pairs < k && k < la then digits (la-k) else 0) (work+min pairs k)

combine :: Action -> Action -> Action
combine f g x = Run z (t+s+k) (max (fresh z) (max left right)) (a+b+k)
  where
    Run l t p a = f x
    Run r s q b = g x
    available = fresh x+a+b
    (z,k) = make available l r
    left = fresh x+min p a
    right = min available (fresh l+q)

compose :: Action -> Action -> Action
compose f g x = Run z (t+s) (max p q) (a+b)
  where Run y t p a = f x
        Run z s q b = g y

translate :: Model -> Term -> Action
translate model = if fast then tr . canon else tr
  where
    fast = model == Digits
    policy = if fast then D.Recurrent else D.Transfer
    tr t | fast, ts <- chain t, Just (p,n) <- matchPrim ts =
      case drop n ts of
        [] -> intrinsic p
        rest -> compose (intrinsic p) (tr (comps rest))
    tr Id = \x -> Run x 0 (fresh x) 0
    tr Zero = \x -> Run empty 1 (fresh x) 0
    tr Fst = \x -> Run (first x) 1 (fresh x) 0
    tr Snd = \x -> let (r,k) = split x in Run r (max 1 k) (max (fresh x) (fresh r)) k
    tr (Comp f g) = compose (tr f) (tr g)
    tr (Pair f g) = combine (tr f) (tr g)
    tr (Repeat h) = loop (D.inferWith policy (compile fast h)) (D.loopMask h) (tr h)

storage :: Val -> Size
storage = walk 0 []
  where
    walk !s stack (P l r) = walk (s+1) (r:stack) l
    walk !s [] (N n) = s+digits n
    walk !s (r:rs) (N n) = walk (s+digits n) rs r

native :: Model -> Schema -> Term -> Val -> Val
native m schema t = predictStep
  where
    run = translate m t
    predictStep x = pairV (N time) (case schema of
      Standard -> space
      WithAllocation -> pairV space (N alloc))
      where
        sizes = fstV x
        logical = 3+2*(spineLen (fstV sizes)+spineLen (sndV sizes))
        Run _ time peak alloc = run (Desc x logical 0 0 0 0 Nothing)
        space = N (storage x+min peak alloc)
