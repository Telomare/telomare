-- Run from the repository root with runghc -isrc experiments/FreshSpace.hs
-- Synchronized reference-model experiment. No cell identities or release events.
module Main where

import Control.Monad (forM_, unless)
import Core.Demand (Mask(..), Plan(..), slots, need, infer)
import qualified Core.Demand as D
import qualified Data.Set as Set
import Numeric.Natural (Natural)
import Core.Cost
import Core.Term
import Core.Value

data Policy = Fixed Int | Direct | Feedback | Descend | Spine | DirectSpine
            | Separate | ProducerOnly | TransferOnly | Collective | Inferred deriving Show

loopMask :: Policy -> Term -> Mask
loopMask (Fixed d) _ = full d
  where full n | n <= 0 = Leaf
               | otherwise = let m = full (n-1) in Fork m m
loopMask Direct h = Fork Leaf (need h (Fork Leaf Leaf))
loopMask DirectSpine h = loopMask Direct h
loopMask _ h = D.loopMask h

-- Preserve field caps through straight-line code. Only the loop back edge
-- truncates descriptions, so their depth is bounded by the term.
data V = V Val !Natural Detail
data Detail = Unknown | Children V V | Decreasing | RightSpine !Natural
            | ListCaps !Natural !Natural !Natural  -- per-head, element union, backbone
data Run = Run V !Natural !Natural  -- result, fresh peak, cumulative allocation

size :: V -> Natural
size (V _ n _) = n

opaque :: Val -> Natural -> V
opaque v n = V v (if isZero v then 0 else n) Unknown

-- Maximum cap of a physical left child along zero or more right edges.
-- Only follows retained descriptions. Never walks an opaque logical list.
heads :: V -> Natural
heads (V (N _) _ _) = 0
heads (V _ _ (Children l r)) = max (size l) (heads r)
heads (V _ _ (RightSpine h)) = h
heads (V _ _ (ListCaps h _ _)) = h
heads (V _ n _) = below n

-- The union of all elements and the storage of the physical right spine
-- cover the value. They can overlap: never recover one by subtraction.
parts :: V -> (Natural, Natural)
parts (V (N _) n _) = (0,n)
parts (V _ _ (ListCaps _ u b)) = (u,b)
parts (V _ n (Children l r)) =
  let (u,b) = parts r in (min (below n) (size l + u), min n (1+b))
parts (V _ n _) = (below n,n)

summarize :: Maybe Natural -> V -> V
summarize limit x@(V v n _) =
  let (elements,b) = parts x
      u = maybe elements (min elements) limit
  in V v (min n (b+u)) (ListCaps (min (heads x) u) u b)

-- If the parent is inherited, all descendants are inherited. Otherwise
-- the child excludes at least the fresh ordinary pair at the root.
below :: Natural -> Natural
below 0 = 0
below n = n - 1

trim :: Policy -> Mask -> V -> V
trim p (Fork a b) (V v n (Children l r)) =
  V v n (Children (trim p a l) (trim p b r))
trim DirectSpine _ x = spine x
trim Spine _ x = spine x
trim Separate _ x = summarize Nothing x
trim ProducerOnly _ x = summarize Nothing x
trim TransferOnly _ x = summarize Nothing x
trim Collective _ x = summarize Nothing x
trim Inferred _ x = summarize Nothing x
trim Descend _ (V v n _) = V v n Decreasing
trim _ Leaf (V v n _) = opaque v n
trim _ _ v = v

spine :: V -> V
spine x@(V v n _) = V v n (RightSpine (min (below n) (heads x)))

-- The second component is allocation, including numeral splits.
left, right :: V -> (V, Natural)
left (V (N _) _ _) = (opaque zeroV 0,0)
left (V _ _ (Children l _)) = (l,0)
left (V v n Unknown) = (opaque (fstV v) n, 0)
left (V v n Decreasing) = (V (fstV v) (below n) Decreasing,0)
left (V v _ (RightSpine h)) = (V (fstV v) h Decreasing,0)
left (V v _ (ListCaps h _ _)) = (V (fstV v) h Decreasing,0)
right (V (N n) _ _) = numeral (sndV (N n))
right (V (P _ (N 0)) _ _) = (opaque zeroV 0,0)
right (V _ _ (Children _ r)) = (r,0)
right (V v n Unknown) = (opaque (sndV v) n, 0)
right (V v n Decreasing) = (V (sndV v) (below n) Decreasing,0)
right (V v n (RightSpine h)) =
  let k = below n in (V (sndV v) k (RightSpine (min h (below k))),0)
right (V v n (ListCaps h u b)) =
  let b' = below b
      k = min (below n) (b'+u)
      u' = min u (below k)
  in (V (sndV v) k (ListCaps (min h u') u' b'),0)

numeral :: Val -> (V, Natural)
numeral v@(N n) = (opaque v d, d) where d = digits n
numeral _ = error "expected a numeral"

-- 'prior' bounds the union of the children's fresh cells.
build :: Natural -> V -> V -> (V, Natural)
build prior a@(V x _ _) b@(V y _ _) = case pairV x y of
  v@(N _) -> numeral v
  v -> (V v (1 + min prior (size a + size b)) (Children a b), 1)

project :: (V -> (V, Natural)) -> V -> Run
project f x = Run y (max (size x) (size y)) k where (y,k) = f x

-- Initial group cap. The same origin can serve multiple result fields.
initialCap :: Plan -> V -> Natural
initialCap (Plan arity pinned) = gather 1
  where
    cost i v | Set.member i pinned = size v
             | otherwise = fst (parts v)
    gather i v | i == arity = cost i v
               | otherwise = cost i (fst (left v)) + gather (i+1) (fst (right v))

-- Apply the cap only where the concrete description exposes the tuple.
-- Account for each outer pair, each unpinned spine and the group once.
applyPlan :: Plan -> Natural -> V -> V
applyPlan (Plan arity pinned) limit input = maybe input fst (walk 1 input)
  where
    field i x | Set.member i pinned = (x,0)
              | otherwise = (summarize (Just limit) x,snd (parts x))
    walk i x | i == arity = Just (field i x)
    walk i (V v n (Children l r)) = do
      let (a,sa) = field i l
      (b,sb) <- walk (i+1) r
      let extra = 1 + sa + sb
          cap = minimum [n,1 + size a + size b,extra + limit]
      pure (V v cap (Children a b),extra)
    walk _ _ = Nothing

-- Handwritten controls retained only for comparison with Inferred.
-- Match on code, never on equality of the values in the two fields.
data Source = Stable | Moving

source :: Term -> Maybe Source
source (Pair flag (Pair advance (Pair item Snd)))
  | flag == one, advance == Fst, item == Fst = Just Stable
  | flag == one, advance == (Fst >>> Snd), item == (Fst >>> Fst) = Just Moving
source _ = Nothing

coverage :: Policy -> Term -> V -> Maybe (Source,Natural)
coverage policy h input = do
  kind <- source h
  case (policy,kind) of
    (Collective,_) -> pure ()
    (ProducerOnly,Stable) -> pure ()
    (TransferOnly,Moving) -> pure ()
    _ -> Nothing
  let (s,_) = right input
      (x,_) = left s
      (acc,_) = right s
      initial = case kind of
        Stable -> size x
        Moving -> fst (parts x)
  pure (kind, initial + fst (parts acc))

-- State (x,acc). At every continuation all heads of acc are covered.
-- If the state compressed to a numeral, both logical lists have zero
-- heads only. Numeral splits are accounted for by the ordinary rules.
refine :: Maybe (Source,Natural) -> V -> V
refine (Just (kind,limit)) (V v n (Children x acc)) =
  let a = summarize (Just limit) acc
      bx = case kind of
        Stable -> 0
        Moving -> snd (parts x)
      joint = bx + snd (parts a) + limit
  in V v (min n (1 + min joint (size x + size a))) (Children x a)
refine _ v = v

-- Peak includes the current input, excluding enclosing frames. Enclosing
-- callers add their retained roots, conservatively counting aliases twice.
bound :: Policy -> Term -> V -> Run
bound _ Id x = Run x (size x) 0
bound _ Zero x = Run (opaque zeroV 0) (size x) 0
bound _ Fst x = project left x
bound _ Snd x = project right x
bound policy (Comp f g) x = Run z (max p q) (a+b)
  where
    Run y p a = bound policy f x
    Run z q b = bound policy g y
bound policy (Pair f g) x = Run z peak (a+b+k)
  where
    Run y p a = bound policy f x
    Run w q b = bound policy g x
    (z,k) = build (size x+a+b) y w
    -- Later allocations cannot explain an earlier peak during f.
    peak = maximum [size x + min p a, min (size y+q) (size x+a+b), size z]
bound policy (Repeat h) x = loop x 0 0
  where
    mask = loopMask policy h
    group = coverage policy h x
    adjust = case policy of
      Inferred -> case infer h of
        Nothing -> id
        Just plan -> applyPlan plan (initialCap plan (fst (right x)))
      _ -> refine group
    loop cur peak alloc =
      let (n@(V fuel _ _),_) = left cur
          (s,k) = right cur
          p = maximum [peak, size cur, size n + size s]
      in if isZero fuel then Run s p (alloc+k) else
        let Run r@(V result _ _) q a = bound policy h s
            (raw,j) = right r
            u = adjust raw
            p' = max p (size n + max q (size u))
            a' = alloc+k+a+j
        in if isZero (fstV result) then Run u p' a' else
          let (b,l) = right n
              (next,m) = build (size cur+k+a+j+l) b u
              p'' = maximum [p', size b + size u, size next]
          in loop (trim policy mask next) p'' (a'+l+m)

-- Cumulative allocation is also a cap on fresh peak across the entire step.
check :: Policy -> Term -> Val -> IO (Natural,Natural,Natural,Natural)
check policy t x = do
  let Run (V v _ _) p a = bound policy t (opaque x 0)
      (expected,c) = measure Reference t x
      actual = costSpace (snd (measureFresh t x))
      initial = costSpace (snd (measure Reference Id x))
      fresh = min p a
  unless (v == expected && actual <= fresh && costSpace c <= initial + fresh && a <= costTime c)
    (error (show (policy,t,x,c,initial,actual,p,a)))
  pure (initial, actual, fresh, a)

main :: IO ()
main = do
  let atoms = [Id,Zero,Fst,Snd,one,swap]
      terms = atoms ++ [op f g | op <- [Pair,Comp], f <- atoms, g <- atoms]
                    ++ map Repeat atoms
      bodies = terms ++ map go terms ++ map stop terms
      inputs = [pairV n s | n <- [N 0,N 1,N 4,listV [N 2,N 1]],
                           s <- [N 0,N 1,N 7,listV [N 3,N 1]]]
      cases = [(Repeat h,x) | h <- bodies, x <- inputs]
      policies = [Fixed 1, Fixed 2, Fixed 3, Direct, Feedback, Descend, Spine, DirectSpine,
                  Separate, ProducerOnly, TransferOnly, Collective, Inferred]
  forM_ policies $ \policy -> forM_ cases $ \(t,x) -> check policy t x
  putStrLn (show (length cases) ++ " loop cases passed under " ++ show policies)
  let replace k = foldr Pair suffix (replicate k one)
        where suffix = comps (replicate k Snd)
      tailOfList = listV (replicate 12 (N 1))
      refresh = Pair one Snd
      rotate = Pair Snd (Fst >>> refresh)
      examples =
        [ ("retain",Id), ("replaceHead",refresh), ("replaceTwo",replace 2)
        , ("replaceEight",replace 8), ("replace",Pair one one)
        , ("conditional",cond Fst Id (replace 8))
        , ("rotate",rotate), ("traverse",Snd), ("duplicate",Pair Id Id)
        , ("temporary",Pair (Pair Id Id) Id >>> Snd)
        , ("nested",Pair Zero (Pair one Id) >>> Snd >>> Snd)
        , ("deeper",Pair Zero (Pair one (Pair one Id)) >>> Snd >>> Snd >>> Snd)
        ]
  putStrLn "body,iterations,actual,depth2,depth3,direct,feedback,allocation,directSlots,feedbackSlots,directSpine,spine,inferred"
  forM_ examples $ \(name,f) ->
    forM_ [1,8,16,64 :: Int] $ \n -> do
      let s = if name == "rotate" then pairV tailOfList tailOfList else tailOfList
          x = pairV (listV (replicate n (N 1))) s
          h = go f
          t = Repeat h
          count :: Policy -> Natural
          count policy = fromIntegral (slots (loopMask policy h))
      -- Comparing the unfolded duplicated result would take exponential time.
      if name == "duplicate" && n > 16 then pure () else do
        (_,actual,p2,total) <- check (Fixed 2) t x
        (_,_,p3,_) <- check (Fixed 3) t x
        (_,_,direct,_) <- check Direct t x
        (_,_,feedback,_) <- check Feedback t x
        (_,_,ds,_) <- check DirectSpine t x
        (_,_,sbound,_) <- check Spine t x
        (_,_,auto,_) <- check Inferred t x
        let row = [actual,p2,p3,direct,feedback,total,count Direct,count Feedback,ds,sbound,auto]
        unless (feedback <= direct && count Feedback <= 2 * count Direct)
          (error ("unexpected mask regression: " ++ show (name,n,row)))
        case (name,n) of
          ("rotate",64) -> unless (feedback <= 8 && feedback < direct) (error "lost feedback")
          ("replaceEight",64) -> unless (feedback <= 25) (error "lost suffix")
          ("conditional",64) -> unless (feedback <= 26) (error "lost conditional demand")
          _ -> pure ()
        putStrLn (name ++ "," ++ show n ++ concatMap ((',' :) . show) row)
  traversalTests
  coverageTests
  provenanceTests

-- Build the list inside the measured step so dropping a node matters.
-- Input is (fuel, inherited element). Each stage reuses the same fuel.
traversalTests :: IO ()
traversalTests = do
  let stage initState update = Pair Fst initState >>> Repeat (go update)
      produce item = stage (Pair Snd Zero) (Pair Fst (Pair item Snd)) >>> Snd
      rev = Pair (Fst >>> Snd) (Pair (Fst >>> Fst) Snd)
      lastItem = Pair (Fst >>> Snd) (Fst >>> Fst)
      traverseWith update = stage (Pair Snd Zero) update >>> Snd
      -- Retain the extracted element while constructing another list.
      scratch = Pair Snd (stage Zero (Pair one Id))
      phases make visit = Pair Fst make >>> Pair Fst visit >>> scratch
      examples =
        [ ("reverseInherited",phases (produce Fst) (traverseWith rev))
        , ("reverseFresh",phases (produce one) (traverseWith rev))
        , ("lastInherited",phases (produce Fst) (traverseWith lastItem))
        , ("lastFresh",phases (produce one) (traverseWith lastItem))
        , ("lastShared",phases (produce (Pair Fst Fst)) (traverseWith lastItem))
        , ("reverseShared",phases (Pair Fst (Pair one one) >>> produce Fst) (traverseWith rev))
        , ("reverseDistinct",phases (produce (Pair one one)) (traverseWith rev))
        , ("reverseMixed",phases (produce (cond Snd (Pair one one) Fst)) (traverseWith rev))
        , ("reverseRebuilt",phases (produce (cond Snd (Pair one one) Fst)) (traverseWith rev))
        , ("numeral",phases (produce Zero) (traverseWith lastItem))
        ]
  putStrLn "traversal,n,actual,feedback,descend,spine,directSpine,separate,producer,transfer,collective,inferred,allocation"
  forM_ examples $ \(name,t) -> forM_ [8,32,128 :: Int] $ \n -> do
    -- In the mixed case the inherited pair equals the one fresh pair.
    -- A numeral instead gets recreated by the derived conditional's split.
    let item = if name == "reverseMixed" then pairV (N 1) (N 1) else N 3
        x = pairV (listV (replicate n (N 1))) item
    (_,actual,f,a) <- check Feedback t x
    (_,_,d,_) <- check Descend t x
    (_,_,s,_) <- check Spine t x
    (_,_,ds,_) <- check DirectSpine t x
    (_,_,sep,_) <- check Separate t x
    (_,_,producer,_) <- check ProducerOnly t x
    (_,_,transfer,_) <- check TransferOnly t x
    (_,_,joint,_) <- check Collective t x
    (_,_,auto,_) <- check Inferred t x
    unless (auto == joint) (error ("unexpected change on control: " ++ name))
    unless (s <= d && d <= f) (error ("lost traversal precision: " ++ name))
    unless (name `notElem` ["reverseInherited","reverseFresh","lastFresh","lastShared"]
            || (s == actual && s < f)) (error ("lost recursive bound: " ++ name))
    unless (name /= "reverseShared" || (joint == actual && joint < min producer transfer))
      (error "shared case requires both construction and transfer")
    unless (name /= "reverseMixed" || (joint == actual && joint < sep))
      (error "lost mixed-element bound")
    putStrLn (name ++ "," ++ show n ++ concatMap ((',' :) . show)
      [actual,f,d,s,ds,sep,producer,transfer,joint,auto,a])

-- The small generic generator rarely hits a recognized body. Exercise
-- both rules explicitly with fresh, overlapping and nonempty arguments.
coverageTests :: IO ()
coverageTests = do
  let stable = go (Pair Fst (Pair Fst Snd))
      moving = go (Pair (Fst >>> Snd) (Pair (Fst >>> Fst) Snd))
      fresh = Pair one one
      dup = Pair Id Id
      seeds = [Zero, Id, one, fresh, Pair Zero Id, Pair fresh Id,
               Pair Id fresh, Pair fresh fresh, fresh >>> dup,
               fresh >>> Pair (Pair Id Id) Id, fresh >>> dup >>> dup]
      fuels = [N 0,N 1,N 3,listV [N 2,N 3,N 4,N 1]]
      values = [N 0,N 2,listV [N 3],listV [N 1,N 0,N 0]]
      cases = [(Pair Fst (Snd >>> seed) >>> Repeat h, pairV fuel v)
              | h <- [stable,moving], seed <- seeds, fuel <- fuels, v <- values]
  forM_ cases $ \(t,x) -> check Collective t x >> check Inferred t x
  putStrLn (show (length cases) ++ " targeted coverage cases passed")
  -- Structurally equal lists can have very different element unions.
  let make item = Pair Fst (Pair fresh Zero) >>> Repeat (go (Pair Fst (Pair item Snd))) >>> Snd
      xs = pairV (listV (replicate 32 (N 1))) zeroV
      result item = let Run v _ _ = bound Inferred (make item) (opaque xs 0) in v
      shared@(V vs _ _) = result Fst
      distinct@(V vd _ _) = result fresh
  unless (vs == vd && parts shared == (3,32) && parts distinct == (96,32))
    (error "equal elements do not imply a common allocation")

-- No syntactic recognition of the bodies below in the Inferred policy.
provenanceTests :: IO ()
provenanceTests = do
  let hd = Fst >>> Fst
      tl = Fst >>> Snd
      addHead = Pair hd Snd
      moving = go (Pair tl addHead)
      stable = go (Pair Fst (Pair Fst Snd))
      duplicate = go (Pair tl (Pair hd addHead))
      keepSome = go (Pair tl (cond hd Snd addHead))
      a = Snd >>> Fst
      b = Snd >>> Snd
      route = go (Pair tl (cond hd (Pair a (Pair hd b)) (Pair (Pair hd a) b)))
      multi = go (Pair tl (Pair (Pair hd a) (Pair hd b)))
      three = go (Pair tl (Pair (Pair hd a) (Pair (Pair hd (b >>> Fst)) (Pair hd (b >>> Snd)))))
      fresh = Pair one one
      inject item = go (Pair tl (Pair item Snd))
      cases =
        [ ("stable",stable), ("move",moving)
        , ("composed",swap >>> swap >>> moving)
        , ("duplicate",duplicate), ("keepSome",keepSome)
        , ("partition",route), ("fanout",multi), ("threeOutputs",three)
        , ("swap",go swap), ("earlyExit",Pair hd (Pair tl addHead))
        , ("allocate",inject fresh), ("compressed",inject (hd >>> Snd))
        , ("conditionalNew",inject (cond hd fresh hd))
        , ("newSource",go (Pair one (Pair Fst Snd)))
        , ("nestedReuse",inject (Pair one hd >>> Repeat (go Id)))
        ]
      expected name = case name of
        "stable" -> Just (Plan 2 (Set.singleton 1))
        "partition" -> Just (Plan 3 Set.empty)
        "fanout" -> Just (Plan 3 Set.empty)
        "threeOutputs" -> Just (Plan 4 Set.empty)
        _ | name `elem` ["allocate","compressed","conditionalNew","newSource","nestedReuse"] -> Nothing
          | otherwise -> Just (Plan 2 Set.empty)
      seed item = Pair Fst (Pair item Zero) >>> Repeat stable >>> Snd
      -- Construct a shared list in this step. Only the projection proof,
      -- not a special producer/consumer rule, is available to Inferred.
      runBody item h = Pair Fst (Pair (seed item) Zero) >>> Repeat h
      input n = pairV (listV (replicate n (N 1))) zeroV
  forM_ cases $ \(name,h) -> do
    let plan = infer h
    unless (plan == expected name) (error (show (name,plan)))
    forM_ [Zero,one,fresh] $ \item -> forM_ [0,1,4,8] $ \n ->
      check Inferred (runBody item h) (input n)
    -- Mix zero and nonzero heads in one run, with an overlapping initial
    -- accumulator. This forces both sides of partition and filter.
    let mixed = fresh >>> Pair (Pair Zero (Pair Id (Pair Zero (Pair Id Zero)))) (Pair Id Id)
    forM_ [0..6] $ \n -> check Inferred (Pair Fst mixed >>> Repeat h) (input n)
    let t = runBody fresh h
    (_,measured,manual,_) <- check Collective t (input 64)
    (_,_,auto,_) <- check Inferred t (input 64)
    unless (name `notElem` ["composed","duplicate","keepSome","partition","fanout","threeOutputs"]
            || auto < manual) (error ("lost inference benefit: " ++ name))
    putStrLn (name ++ " " ++ show plan ++ " (actual,manual,inferred)="
              ++ show (measured,manual,auto))
