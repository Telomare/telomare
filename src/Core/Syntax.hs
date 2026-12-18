{-# LANGUAGE ViewPatterns #-}
-- | The same one-layer view works on lazy terms and on graph node IDs.
module Core.Syntax
  ( Term(..), Node(..), view, rebuild, PathStep(..), simplePath
  , Factor(..), factors, splitComp, conditional, repeated, assemble
  ) where

-- | Core terms. Every term denotes a total function from values to values.
data Term
  = Id
  | Comp Term Term      -- ^ @f ; g@: f then g
  | Zero
  | Pair Term Term      -- ^ @\<f, g\>@
  | Fst
  | Snd
  | Iter Term           -- ^ @iter(f)@: once per right-spine node
  deriving (Eq, Ord, Show)

data Node a = NId | NZero | NFst | NSnd | NComp a a | NPair a a | NIter a
  deriving (Eq, Ord, Functor, Foldable, Traversable)

view :: Term -> Node Term
view t = case t of
  Id -> NId
  Zero -> NZero
  Fst -> NFst
  Snd -> NSnd
  Comp a b -> NComp a b
  Pair a b -> NPair a b
  Iter h -> NIter h

rebuild :: Node Term -> Term
rebuild n = case n of
  NId -> Id
  NZero -> Zero
  NFst -> Fst
  NSnd -> Snd
  NComp a b -> Comp a b
  NPair a b -> Pair a b
  NIter h -> Iter h

-- A right-associated path has no branching subprograms to share, and
-- cannot contain a derived control or intrinsic. Never flatten a Comp
-- on the left here: both sides could point at the same large prefix.
data PathStep = TakeLeft | TakeRight | Clear

simplePath :: Term -> Maybe [PathStep]
simplePath = walk
  where
    walk (Comp a b) = step a (walk b)
    walk a = step a (Just [])
    step Id rest = rest
    step Fst rest = (TakeLeft :) <$> rest
    step Snd rest = (TakeRight :) <$> rest
    step Zero rest = (Clear :) <$> rest
    step _ _ = Nothing

-- Keep the three factors of a derived control together, even in the
-- middle of a chain. The saved identity supplies the empty suffix of snd.
data Factor a = Plain a | Loop a | Branch a a a deriving Eq

afterSnd :: (a -> Node a) -> a -> a -> Maybe a
afterSnd at ident t = case at t of
  NSnd -> Just ident
  NComp (at -> NSnd) h -> Just h
  _ -> Nothing

isOne :: (a -> Node a) -> a -> Bool
isOne at (at -> NPair (at -> NZero) (at -> NZero)) = True
isOne _ _ = False

conditional :: (a -> Node a) -> a -> a -> a -> Maybe (a,a,a)
conditional at a b c
  | NPair test tagged <- at a
  , NComp initial (at -> NIter (at -> NZero)) <- at test
  , NPair p (isOne at -> True) <- at initial
  , NPair (isOne at -> True) ident@(at -> NId) <- at tagged
  , NIter (at -> NPair (at -> NZero) f) <- at b
  , NIter g <- at c
  , Just arm <- afterSnd at ident f = Just (p,arm,g)
  | otherwise = Nothing

repeated :: (a -> Node a) -> a -> a -> a -> Maybe a
repeated at a b c
  | NPair (at -> NFst) (at -> NPair (isOne at -> True) (at -> NSnd)) <- at a
  , NIter (at -> NComp x (at -> NComp y z)) <- at b
  , NSnd <- at c
  , Just (at -> NFst, ident@(at -> NId), h) <- conditional at x y z = afterSnd at ident h
  | otherwise = Nothing

-- | Take the first factor of a canonical composition, retaining the
-- original suffix so a graph traversal can memoize it by ID.
splitComp :: (a -> Node a) -> a -> a -> (Factor a, Maybe a)
splitComp at a r
  | NComp b s <- at r
  , let (c,rest) = case at s of
          NComp h tail' -> (h,Just tail')
          _ -> (s,Nothing)
  , Just part <- control b c = (part,rest)
  | otherwise = (Plain a,Just r)
  where
    control b c
      | Just h <- repeated at a b c = Just (Loop h)
      | Just (p,f,g) <- conditional at a b c = Just (Branch p f g)
      | otherwise = Nothing

factors :: (a -> Node a) -> a -> [Factor a]
factors at = walk
  where
    walk t = case at t of
      NId -> []
      NComp a r -> case splitComp at a r of
        (part,rest) -> part : maybe [] walk rest
      _ -> [Plain t]

-- Rebuild controls with the same encoding on lazy terms and node IDs.
assemble :: Monad m => (Node a -> m a) -> (a -> a -> m a) -> Factor a -> m a
assemble node compose part = case part of
  Plain t -> pure t
  Branch p f g -> do
    z <- node NZero
    one <- node (NPair z z)
    tagged <- node NId >>= node . NPair one
    test <- node (NPair p one)
    fuel <- node (NIter z) >>= compose test
    start <- node (NPair fuel tagged)
    yes <- node NSnd >>= (\s -> compose s f) >>= node . NPair z >>= node . NIter
    no <- node (NIter g)
    compose yes no >>= compose start
  Loop h -> do
    z <- node NZero
    one <- node (NPair z z)
    f <- node NFst
    s <- node NSnd
    start <- node (NPair one s) >>= node . NPair f
    ident <- node NId
    body <- compose s h
    step <- assemble node compose (Branch f ident body) >>= node . NIter
    compose step s >>= compose start
