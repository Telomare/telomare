-- Interpret Previous by folding the actual right spine. Plain statements
-- (including calls to other groups) keep the seed interpreter's semantics.
module Execute (execute) where

import Control.Monad (foldM, when)
import qualified Data.Map as M
import Data.Void (absurd)
import Core.Value
import Surface.IR
import qualified Interpreter as I
import Recursor

execute :: Program -> Inst -> Rec -> [Val] -> Either String Val
execute p f rec args = foldSpine (args !! k) (map (args !!) state)
  where
    k = cursor rec
    state = updates rec
    names = instParams f
    fixed = [(names !! j,args !! j) | j <- captures rec]
    env x xs = M.fromList ((names !! k,x) : zip (map (names !!) state) xs ++ fixed)
    foldSpine x
      | isZero x = \xs -> run (const absurd) (env x xs) (emptyCase rec)
      | otherwise =
          let prev = foldSpine (sndV x)
          in \xs -> run (\get as -> prev (map get as)) (env x xs) (cellCase rec)

    run :: ((Atom -> Val) -> a -> Either String Val) -> I.Env -> Body a -> Either String Val
    run prev start (Body ss a) = flip I.atom a <$> foldM step start ss
      where
        step e s =
          let get = I.atom e
              bind x action = (\v -> M.insert x v e) <$> action
              plain stmt result = I.block p (instId f) e (Block [stmt] result)
          in case s of
            Plain stmt@(SLet x _) -> bind x (plain stmt (AVar x))
            Plain stmt -> e <$ plain stmt (ANat 0)
            Choose x c yes no -> bind x (run prev e (if isZero (get c) then no else yes))
            Previous x as -> bind x (prev get as)
            Check ob b -> do
              v <- run prev e b
              when (isZero v) (Left (maybe "assumption" obWhat ob))
              pure e
