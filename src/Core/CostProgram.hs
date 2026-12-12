-- | The reference cost translation (spec 14.4, Appendix B): a core term
-- that runs the program on sized values with a clock and a peak-space
-- counter, and returns sound upper bounds for the reference cost model.
module Core.CostProgram
  ( costProgram
  , translate
  , sizedLeaf, initialCtx
  ) where

import Numeric.Natural (Natural)

import Core.Build
import Core.Library
import Core.Term
import Core.Value

-- Sized values: sv = (tag, (meta, payload)), meta = (sigma, (delta, T)).
tagOf, metaOf, payload, sigma, dT, delta, bigT :: E -> E
tagOf sv   = Fs sv
metaOf sv  = Fs (Sn sv)
payload sv = Sn (Sn sv)
sigma      = Fs . metaOf
dT         = Sn . metaOf
delta      = Fs . dT
bigT       = Sn . dT

-- Contexts: ctx = (base, (t, p)).
baseOf, clock, peak :: E -> E
baseOf c = Fs c
clock c  = Fs (Sn c)
peak c   = Sn (Sn c)

addE, ltE :: E -> E -> E
addE = ap2 addT
ltE  = ap2 ltT

maxE :: E -> E -> G E
maxE a b = ifz (ltE a b) (pure a) (pure b)

max1 :: E -> G E
max1 d = ifz d (pure oneE) (pure d)

zeroSv :: E
zeroSv = Z :& ((Z :& (Z :& oneE)) :& Z)

-- B.2: fst and snd of a sized value.
svProj :: (E -> E) -> E -> G E
svProj proj sv =
  share =<< ifz (tagOf sv)
    (pure (Z :& ((Sn (sigma sv) :& dT sv) :& proj (payload sv))))
    (pure (proj (payload sv)))

svFst, svSnd :: E -> G E
svFst = svProj Fs
svSnd = svProj Sn

-- B.2: pair(a, b).
pairSv :: E -> E -> G E
pairSv a b = do
  s   <- share (sucE (addE (sigma a) (sigma b)))
  dt  <- share =<< ifz (ltE (bigT a) (bigT b)) (pure (dT a)) (pure (dT b))
  dt' <- share =<< ifz (ltE s (Sn dt))
                       (pure (sucE (Fs dt) :& addE (Sn dt) (Sn dt)))
                       (pure dt)
  share (oneE :& ((s :& dt') :& (a :& b)))

-- B.2: a value that is zero exactly when the sized value's value is zero.
nonzero :: E -> G E
nonzero sv = ifz (tagOf sv) (pure (payload sv)) (pure oneE)

spine2 :: E -> G E
spine2 sv =
  ifz (tagOf sv)
    (ifz (Fs (payload sv)) (pure (Sn (payload sv))) (pure Z))
    (do l <- nonzero (Fs (payload sv))
        ifz l (nonzero (Sn (payload sv))) (pure Z))

created :: E -> E -> G E
created sv r = do
  sp <- spine2 sv
  share =<< ifz sp (pure Z) (max1 (delta r))

cell :: E -> E -> G E
cell a m = do
  nz <- nonzero a
  ifz nz (max1 (Fs (Sn m))) (pure oneE)

mkCtx :: E -> E -> E -> E
mkCtx b t p = b :& (t :& p)

-- | Charge k to the clock; if k > 0, raise the peak to base + extra.
charge :: E -> E -> E -> G E
charge ctx k extra = do
  p' <- ifz k (pure (peak ctx)) (maxE (peak ctx) (addE (baseOf ctx) extra))
  share (mkCtx (baseOf ctx) (addE (clock ctx) k) p')

tick1 :: E -> E
tick1 ctx = mkCtx (baseOf ctx) (sucE (clock ctx)) (peak ctx)

-- | C(term): maps (sv, ctx) to (sv', ctx'). Appendix B.3.
translate :: Term -> Term
translate = go' . canon
  where
    go' t = case t of
      Id       -> Id
      Comp f g -> go' f >>> go' g
      Zero -> lam $ \x -> pure (zeroSv :& tick1 (Sn x))
      Fst  -> lam $ \x -> do
        r <- svFst (Fs x)
        pure (r :& tick1 (Sn x))
      Snd  -> lam $ \x -> do
        let sv = Fs x; ctx = Sn x
        r <- svSnd sv
        k <- created sv r
        k1 <- max1 k
        p' <- ifz k (pure (peak ctx)) (maxE (peak ctx) (addE (baseOf ctx) (sigma r)))
        pure (r :& mkCtx (baseOf ctx) (addE (clock ctx) k1) p')
      Pair f g -> lam $ \x -> do
        let sv = Fs x; ctx = Sn x; base = baseOf ctx
        ra <- share (Ap (go' f) (sv :& (addE base (sigma sv) :& Sn ctx)))
        let a = Fs ra
        rb <- share (Ap (go' g) (sv :& (addE base (sigma a) :& Sn (Sn ra))))
        let b = Fs rb; ctx2 = Sn rb
        r <- pairSv a b
        c <- cell a (metaOf r)
        p' <- maxE (peak ctx2) (addE base (sigma r))
        pure (r :& mkCtx base (addE (clock ctx2) c) p')
      Iter z h -> lam $ \x -> do
        let sv = Fs x
        n0 <- svFst sv
        pure (Loop (sucE (sigma n0)) x ("s", V "s") ("n", "st", runG (body (V "st"))))
        where
          cz = go' z
          ch = go' h
          body st = do
            let cur = Fs st
            n <- svFst cur
            ctx <- share (tick1 (Sn st))
            nz <- nonzero n
            ifz nz
              (do s <- svSnd cur
                  k <- created cur s
                  ctx' <- charge ctx k (sigma s)
                  pure (Z :& Ap cz (s :& ctx')))
              (do let base = baseOf ctx
                  rr <- share (Ap ch (cur :& (addE base (sigma n) :& Sn ctx)))
                  let r = Fs rr
                  ctx1 <- share (base :& Sn (Sn rr))
                  c <- svFst r
                  s' <- svSnd r
                  k <- created r s'
                  ctx2 <- charge ctx1 k (sigma s')
                  cnz <- nonzero c
                  ifz cnz
                    (pure (Z :& (s' :& ctx2)))
                    (do b <- svSnd n
                        kb <- created n b
                        kb1 <- max1 kb
                        p3 <- ifz kb (pure (peak ctx2))
                                (maxE (peak ctx2) (addE base (addE (sigma b) (sigma s'))))
                        cur' <- pairSv b s'
                        cc <- cell b (metaOf cur')
                        p4 <- maxE p3 (addE base (sigma cur'))
                        let t4 = addE (addE (clock ctx2) kb1) cc
                        pure (oneE :& (cur' :& mkCtx base t4 p4))))

-- | Least (delta, T) with n < T = 2^delta.
pow2T :: Term
pow2T = lam $ \n ->
  pure $ Loop n (Z :& oneE) ("s", V "s")
    ("k", "s", IfZ (ltE n (Sn (V "s")))
                 (oneE :& (sucE (Fs (V "s")) :& addE (Sn (V "s")) (Sn (V "s"))))
                 (Z :& V "s"))

-- | B.4: the cost program for a step term. It takes the boundary value
-- ((|s|, |i|), (s, i)) and returns (time, space) for the reference model.
costProgram :: Term -> Term
costProgram step = lam $ \x -> do
  let ns = Fs (Fs x); ni = Sn (Fs x); s = Fs (Sn x); i = Sn (Sn x)
  dts <- share (Ap pow2T ns)
  dti <- share (Ap pow2T ni)
  let leaf v n dt = Z :& ((n :& dt) :& v)
  a <- pairSv (leaf ns ns dts) (leaf ni ni dti)
  b <- pairSv (leaf s ns dts) (leaf i ni dti)
  top <- pairSv a b
  res <- share (Ap (translate step) (top :& (Z :& (Z :& sigma top))))
  pure (Sn (Sn res))

-- | A tag 0 sized value for an arbitrary input (used to test C on terms
-- that are not steps).
sizedLeaf :: Val -> Val
sizedLeaf v =
  let n = nodeCount v
      d = digits n
  in pairV zeroV (pairV (pairV (natV n) (pairV (natV d) (natV (2 ^ d)))) v)

-- | The starting context for an input of the given node count.
initialCtx :: Natural -> Val
initialCtx n = pairV zeroV (pairV zeroV (natV n))
