-- Decode verified first-order code. No parsing, specialization, proof
-- search or reconstruction of missing declarations happens on this side.
module FrontReply (decodeProgram) where

import Control.Monad (unless)
import Data.Char (chr)
import qualified Data.IntMap as IM
import qualified Data.Set as S
import Numeric.Natural (Natural)
import Runtime.Primitive (allPrims)
import Runtime.Value
import SourceBundle (diagnostic)
import Surface.IR
import Runtime.Location (Pos(..))

type Record = (Pos,Natural,[Natural])

field :: Val -> Either String Natural
field = maybe (Left "expected numeral") Right . asNat

record :: Val -> Either String Record
record v = do
  l <- field (fstV v)
  c <- field (fstV (sndV v))
  k <- field (fstV (sndV (sndV v)))
  xs <- traverse field (fromListV (sndV (sndV (sndV v))))
  pure (Pos "<bundle>" (fromIntegral l) (fromIntegral c),k,xs)

reg :: Natural -> Name
reg n = 'v':show n

atom :: [Natural] -> Either String Atom
atom [0,i] = pure (AVar (reg i))
atom [1,n] = pure (ANat n)
atom _ = Left "invalid atom"

atoms :: [Natural] -> Either String [Atom]
atoms [] = pure []
atoms (t:x:xs) = (:) <$> atom [t,x] <*> atoms xs
atoms _ = Left "truncated operand"

rhs :: Natural -> [Natural] -> Either String Rhs
rhs 101 xs = RAtom <$> atom xs
rhs 102 xs = RPair <$> atom (take 2 xs) <*> atom (drop 2 xs)
rhs 103 xs = RFst <$> atom xs
rhs 104 xs = RSnd <$> atom xs
rhs 105 (i:xs) | i < fromIntegral (length allPrims) =
  RPrim (allPrims !! fromIntegral i) <$> atom (take 2 xs) <*> atom (drop 2 xs)
rhs 106 (i:xs) = do
  args <- atoms xs
  pure (RCall (fromIntegral i) args (map (const Nothing) args))
rhs k _ = Left ("invalid instruction " ++ show k)

block :: [Stmt] -> [Record] -> Either String (Block,[Record])
block prev ((_,108,x):xs) = do
  result <- atom x
  pure (Block (reverse prev) result,xs)
block prev ((_,107,i:x):xs) = do
  test <- atom x
  (yes,ys) <- block [] xs
  (no,zs) <- block [] ys
  block (SLet (reg i) (RIf test yes no):prev) zs
block prev ((_,k,i:x):xs) = do
  op <- rhs k x
  block (SLet (reg i) op:prev) xs
block _ _ = Left "incomplete block"

decodeProgram :: Val -> Either String Program
decodeProgram v
  | isZero v = Left "missing reply"
  | fstV v /= zeroV = Left (diagnostic v)
  | otherwise = traverse record (fromListV (sndV v)) >>= program IM.empty
  where
    program defs ((pos,100,i:rank:slot:n:xs):rest) = do
      let (params,name) = splitAt (fromIntegral n) xs
          k = fromIntegral i
          validOrder = case rank of
            0 -> slot == 0
            3 -> slot == 0
            _ -> (rank <= 2 || rank == 4) && slot `elem` params
      unless (IM.notMember k defs && length params == fromIntegral n &&
              validOrder && all (<= 0x10ffff) name) (Left "invalid instance header")
      (body,ys) <- block [] rest
      let inst = Inst k (map (chr . fromIntegral) name) pos (map reg params) body Nothing (i==0) (i==1) False
      program (IM.insert k inst defs) ys
    program defs ((pos,109,[]):rest) = do
      (body,ys) <- block [] rest
      unless (null ys) (Left "trailing records")
      let validate args b@(Block ss _) = do
            unless (freeVarsBlock b `S.isSubsetOf` S.fromList args) (Left "unbound register")
            mapM_ check ss
          check (SLet _ (RCall i args _)) =
            unless (fmap (length . instParams) (IM.lookup i defs) == Just (length args)) (Left "bad call")
          check (SLet _ (RIf _ (Block a _) (Block b _))) = mapM_ check (a ++ b)
          check _ = pure ()
      mapM_ (\i -> validate (instParams i) (instBody i)) defs
      validate (map reg [0..3]) body
      pure (Program defs body (reg 0,reg 1,reg 2,reg 3) pos)
    program _ _ = Left "expected instance or entry"
