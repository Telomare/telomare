-- | A direct interpreter for the intermediate form, used only for testing.
-- Recursion is real recursion here, so it is an independent check on the
-- loops, fuel and size bounds that "Surface.Lower" builds. Obligations are
-- checked as it runs: on a program the prover accepted, none may fail.
module Surface.Interp (interp) where

import qualified Data.IntMap as IM
import qualified Data.Map as M

import Core.Library (primVal)
import Core.Value
import Surface.IR

type Env = M.Map Name Val

-- | Run the program (with its obligations) on a boundary value.
interp :: Program -> Val -> Either String Val
interp prog x =
  let (ns, ni, s, i) = progInputs prog
      env = M.fromList [ (ns, fstV (fstV x)), (ni, sndV (fstV x)), (s, fstV (sndV x)), (i, sndV (sndV x)) ]
  in block prog (-1) env (progMain prog)

atom :: Env -> Atom -> Val
atom env a = case a of
  ANat n -> natV n
  AVar v -> M.findWithDefault zeroV v env

block :: Program -> Int -> Env -> Block -> Either String Val
block prog self env0 (Block ss r) = go env0 ss
  where
    go env [] = Right (atom env r)
    go env (s : rest) = case s of
      SUniversal _ -> Left "cannot execute an interface proof"
      SLet v rhs -> do
        val <- rhsV env rhs
        go (M.insert v val env) rest
      SOblig ob b -> do
        val <- block prog self env b
        if isZero val then Left ("obligation violated: " ++ show (obPos ob) ++ ": " ++ obWhat ob)
          else go env rest
      SAssume b -> do
        val <- block prog self env b
        if isZero val then Left "an assumption does not hold" else go env rest
      SFail ob -> Left ("reached unreachable code: " ++ show (obPos ob) ++ ": " ++ obWhat ob)
      SDecr p caller callee m' m
        | caller == callee && caller == self && spineLen (atom env m') >= spineLen (atom env m) ->
            Left ("measure did not decrease: " ++ show p)
        | otherwise -> go env rest
    rhsV env rhs = case rhs of
      RAtom a -> Right (atom env a)
      RPair a b -> Right (pairV (atom env a) (atom env b))
      RFst a -> Right (fstV (atom env a))
      RSnd a -> Right (sndV (atom env a))
      RPrim p a b -> Right (primVal p (pairV (atom env a) (atom env b)))
      RIf c a b -> block prog self env (if isZero (atom env c) then b else a)
      RCall i as _ _ -> case IM.lookup i (progInsts prog) of
        Nothing -> Left "unknown instance"
        Just inst ->
          block prog i (M.fromList (zip (instParams inst) (map (atom env) as))) (instBody inst)
