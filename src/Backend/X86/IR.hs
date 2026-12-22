-- | Structured SSA IR for the optimized x86-64 AOT backend.
module Backend.X86.IR
  ( Ref, Prim2Op(..), XOp(..), PackTree(..), XLoopTail(..), XInstr(..), XBlock(..), XGraph
  , primToPrim2, prim2Code, xopUses, packUses, xopSafe, packSafe
  , validXGraph, allRefs, maxRef, countXOps
  ) where

import Core.Library (Prim(..))
import qualified Data.IntSet as S
import Data.Word (Word32, Word64)

type Ref = Int

data Prim2Op
  = P2Add | P2Monus | P2Mul | P2Lt | P2Eq | P2Divmod | P2Quot | P2Rem
  deriving (Eq, Ord, Enum, Bounded, Show)

primToPrim2 :: Prim -> Prim2Op
primToPrim2 p = case p of
  PAdd    -> P2Add
  PMonus  -> P2Monus
  PMul    -> P2Mul
  PLt     -> P2Lt
  PEq     -> P2Eq
  PDivmod -> P2Divmod

prim2Code :: Prim2Op -> Word32
prim2Code = fromIntegral . fromEnum

data XOp
  = XImm !Word64
  | XCopy !Ref
  | XLeft !Ref
  | XRight !Ref
  | XCons !Ref !Ref
  | XConsNZ !Ref !Ref
  | XSucc !Ref
  | XCall !Int !Ref
  | XPrim1 !Prim !Ref
  | XPrim2 !Prim2Op !Ref !Ref
  deriving (Eq, Ord, Show)

data PackTree
  = PLeaf !Ref
  | PCons !PackTree !PackTree
  deriving (Eq, Show)

data XLoopTail
  = XTailDynamic !Ref !Ref
  | XTailStop !Ref
  | XTailContinue ![Ref] !PackTree
  | XTailChoose !Ref !(XBlock XLoopTail) !(XBlock XLoopTail)
  deriving (Eq, Show)

data XInstr
  = XSimple !XOp
  | XChoose !Ref !(XBlock [Ref]) !(XBlock [Ref])
  | XLoop
      { xlFuel     :: !Ref
      , xlInit     :: ![Ref]
      , xlInitPack :: !PackTree
      , xlParams   :: ![Ref]
      , xlBody     :: !(XBlock XLoopTail)
      }
  deriving (Eq, Show)

data XBlock a = XBlock [([Ref], XInstr)] !a
  deriving (Eq, Show)

type XGraph = XBlock Ref

xopUses :: XOp -> [Ref]
xopUses op = case op of
  XImm _       -> []
  XCopy a      -> [a]
  XLeft a      -> [a]
  XRight a     -> [a]
  XCons a b    -> [a, b]
  XConsNZ a b  -> [a, b]
  XSucc a      -> [a]
  XCall _ a    -> [a]
  XPrim1 _ a   -> [a]
  XPrim2 _ a b -> [a, b]

packUses :: PackTree -> [Ref]
packUses (PLeaf r)   = [r]
packUses (PCons a b) = packUses a ++ packUses b

-- Operations that may allocate or call into the C runtime (and thus need a GC safepoint).
xopSafe :: XOp -> Bool
xopSafe op = case op of
  XImm _    -> False
  XCopy _   -> False
  XLeft _   -> False
  _         -> True

packSafe :: PackTree -> Bool
packSafe (PLeaf _)   = False
packSafe (PCons _ _) = True

allRefs :: XBlock a -> [Ref]
allRefs (XBlock ops _) = concatMap go ops
  where
    go (ds, XSimple _) = ds
    go (ds, XChoose _ l r) = ds ++ allRefs l ++ allRefs r
    go (ds, XLoop _ _ _ ps b) = ds ++ ps ++ allRefsTail b
    allRefsTail (XBlock bops tl) = concatMap go bops ++ tailRefs tl
    tailRefs (XTailChoose _ l r) = allRefsTail l ++ allRefsTail r
    tailRefs _ = []

maxRef :: XGraph -> Int
maxRef g = maximum (0 : allRefs g)

-- Check SSA dominance, scope, and definition uniqueness.
validXGraph :: XGraph -> Bool
validXGraph g =
  let ids = 0 : allRefs g
  in length ids == S.size (S.fromList ids) && checkBlock (:[]) (S.singleton 0) g
  where
    checkBlock :: (a -> [Ref]) -> S.IntSet -> XBlock a -> Bool
    checkBlock outRefs env (XBlock ops out) = walk env ops
      where
        walk e [] = all (`S.member` e) (outRefs out)
        walk e ((ds, ins):rest) = ok && walk (foldl' (flip S.insert) e ds) rest
          where
            ok = case ins of
              XSimple op -> length ds == 1 && all (`S.member` e) (xopUses op)
              XChoose c l@(XBlock _ lo) r@(XBlock _ ro) ->
                S.member c e
                && length lo == length ds && length ro == length ds
                && checkBlock id e l && checkBlock id e r
              XLoop fuel initVals initPack ps body ->
                length ds == 1
                && length initVals == length ps && not (null ps)
                && S.member fuel e
                && all (`S.member` e) initVals
                && all (`S.member` e) (packUses initPack)
                && checkTail (length ps) (foldl' (flip S.insert) e ps) body
    checkTail :: Int -> S.IntSet -> XBlock XLoopTail -> Bool
    checkTail arity env (XBlock ops tl) = walk env ops
      where
        walk e [] = case tl of
          XTailDynamic f s -> arity == 1 && S.member f e && S.member s e
          XTailStop r -> S.member r e
          XTailContinue vs pk ->
            length vs == arity && all (`S.member` e) vs && all (`S.member` e) (packUses pk)
          XTailChoose c l r ->
            S.member c e && checkTail arity e l && checkTail arity e r
        walk e ((ds, ins):rest) =
          let ok = case ins of
                XSimple op -> length ds == 1 && all (`S.member` e) (xopUses op)
                XChoose c l@(XBlock _ lo) r@(XBlock _ ro) ->
                  S.member c e && length lo == length ds && length ro == length ds
                  && checkBlock id e l && checkBlock id e r
                XLoop fuel initVals initPack ps body ->
                  length ds == 1 && length initVals == length ps && not (null ps)
                  && S.member fuel e && all (`S.member` e) initVals
                  && all (`S.member` e) (packUses initPack)
                  && checkTail (length ps) (foldl' (flip S.insert) e ps) body
          in ok && walk (foldl' (flip S.insert) e ds) rest

-- Count simple ops, cons ops, fused prim2 ops, loops, choices for diagnostics.
countXOps :: XBlock a -> (Int, Int, Int, Int, Int)
countXOps = goBlock
  where
    add5 (a1,b1,c1,d1,e1) (a2,b2,c2,d2,e2) = (a1+a2, b1+b2, c1+c2, d1+d2, e1+e2)
    goBlock :: XBlock b -> (Int, Int, Int, Int, Int)
    goBlock (XBlock ops _) = foldl' (\acc (_, i) -> add5 acc (goInstr i)) (0,0,0,0,0) ops
    goTailBlock (XBlock ops tl) =
      add5 (foldl' (\acc (_, i) -> add5 acc (goInstr i)) (0,0,0,0,0) ops) (goTail tl)
    goTail (XTailChoose _ l r) = add5 (0,0,0,0,1) (add5 (goTailBlock l) (goTailBlock r))
    goTail _ = (0,0,0,0,0)
    goInstr (XSimple op) = case op of
      XCons _ _    -> (1,1,0,0,0)
      XConsNZ _ _  -> (1,1,0,0,0)
      XSucc _      -> (1,1,0,0,0)
      XPrim2 _ _ _ -> (1,0,1,0,0)
      _            -> (1,0,0,0,0)
    goInstr (XChoose _ l r) = add5 (0,0,0,0,1) (add5 (goBlock l) (goBlock r))
    goInstr (XLoop _ _ _ _ b) = add5 (0,0,0,1,0) (goTailBlock b)
