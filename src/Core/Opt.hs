-- | Peephole simplification of core terms. Every rewrite preserves the
-- function denoted. Time under the reference model never increases. Space
-- can shift slightly because frames hold different values.
module Core.Opt (simplify) where

import Control.Monad.State.Strict
import Control.Monad.Trans.Maybe (MaybeT(..))
import qualified Data.IntMap as IM

import Core.Dag
import Core.Library (primitiveFactors, matchPrefix)
import Core.Syntax (Term, Factor(..), factors, assemble)

type Part = Factor Int

-- Keep one interning table throughout. Root equality detects a fixed
-- point without comparing trees. Retain the original three-pass limit.
simplify :: Term -> Term
simplify t = toTerm (uncurry Graph (runState optimize dag))
  where
    Graph root dag = canonical t
    optimize = do
      library <- primitiveFactors
      let match = matchPrefix library
          run 0 i = pure i
          run n i = do
            j <- pass match i
            if i == j then pure j else run (n-1) j
      run (3 :: Int) root

parts :: Int -> Build [Part]
parts i = do
  ns <- gets dNodes
  pure (factors (ns IM.!) i)

recompose :: [Part] -> Build Int
recompose [] = insertNode NId
recompose [t] = assemble insertNode compose t
recompose (t:ts) = do
  i <- assemble insertNode compose t
  recompose ts >>= compose i

-- Preserve whole defining terms so backends can recognize them (7.1).
-- A control factor is simplified through its payloads only.
pass :: ([Part] -> Maybe (p,Int)) -> Int -> Build Int
pass match = memoNodes $ \rec i -> do
  ts <- lift (parts i)
  us <- subs rec ts
  lift (rewrite us >>= recompose)
  where
    subs _ [] = pure []
    subs rec ts@(u:rest)
      | Just (_,n) <- match ts = (take n ts ++) <$> subs rec (drop n ts)
      | otherwise = (:) <$> sub rec u <*> subs rec rest
    sub rec (Loop h) = Loop <$> rec h
    sub rec (Branch p f g) = Branch <$> rec p <*> rec f <*> rec g
    sub rec (Plain i) = do
      n <- lift (gets ((IM.! i) . dNodes))
      Plain <$> (traverse rec n >>= lift . insertNode)

    rewrite [] = pure []
    rewrite ts@(t:rest)
      | Just (_,n) <- match ts = (take n ts ++) <$> rewrite (drop n ts)
      | otherwise = do
          ns <- gets dNodes
          let keep = (t:) <$> rewrite rest
          case (t,rest) of
            -- Anything followed by zero is zero (terms are total).
            (_,Plain j:_) | NZero <- ns IM.! j -> rewrite rest
            (Plain i,Plain j:tail') | NPair a b <- ns IM.! i, Nothing <- match rest -> do
              -- Only the first factor consumes this pair. Leave the rest
              -- alone on a failed rewrite, especially on long let chains.
              result <- absorb a b j
              case result of
                Just u -> recompose (Plain u:tail') >>= parts >>= rewrite
                Nothing -> keep
            _ -> keep

-- Push a pair through projections only if neither component's work is
-- duplicated. Memoization is local to this particular pair of arguments.
-- Counts saturate at two, even for exponentially many uses.
absorb :: Int -> Int -> Int -> Build (Maybe Int)
absorb a b t = do
  result <- memoNodes push t
  ns <- gets dNodes
  let ok i n = n <= (1 :: Int) || trivial (ns IM.!) i
  pure $ case result of
    Just (i,x,y) | ok a x && ok b y -> Just i
    _ -> Nothing
  where
    push rec i = do
      ns <- lift (gets dNodes)
      let append x = case ns IM.! i of
            NComp _ r -> lift (compose x r)
            _ -> pure x
      case factors (ns IM.!) i of
        Plain h:_ -> case ns IM.! h of
          NFst -> do u <- append a; pure (Just (u,1,0))
          NSnd -> do u <- append b; pure (Just (u,0,1))
          NZero -> pure (Just (i,0,0))
          NPair f g -> runMaybeT $ do
            (x,xa,xb) <- MaybeT (rec f)
            (y,ya,yb) <- MaybeT (rec g)
            u <- lift (lift (insertNode (NPair x y)) >>= append)
            pure (u,min 2 (xa+ya),min 2 (xb+yb))
          _ -> pure Nothing
        _ -> pure Nothing

-- Projection paths and zero cost nothing worth sharing.
trivial :: (Int -> Node Int) -> Int -> Bool
trivial at i = case at i of
  NId -> True
  NComp a b -> simple a && simple b
  _ -> simple i
  where
    simple x = case at x of
      NFst -> True
      NSnd -> True
      NZero -> True
      _ -> False
