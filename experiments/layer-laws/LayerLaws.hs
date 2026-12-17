-- A bounded provider check for the associated-layer experiment. Reuse
-- checked, resolved implementations and the compiler's symbolic evaluator.
module LayerLaws (verify) where

import Control.Monad (forM_, replicateM, unless, when)
import Control.Monad.State.Strict (evalStateT)
import Data.Bifunctor (first)
import qualified Data.Map.Strict as M
import Surface.Syntax (Expr(EVar), noPos)
import qualified Surface.Typed.Data as D
import Surface.Typed.Symbolic
import Surface.Typed.Types (Type(..))

-- Each hole is a different arbitrary value, even for equal field types.
data Input = Hole | Con String [Input]

materialize :: Defs -> Input -> Proof (Symbol Int)
materialize _ Hole = Data . Unknown <$> tick
materialize defs (Con name fields) = do
  ctor <- evaluate defs [] [] (EVar noPos name)
  mapM (materialize defs) fields >>= call ctor

-- Split every root constructor. At the next depth split immediate
-- recursive fields too. Payloads and deeper subtrees stay opaque.
cases :: D.Description -> D.Description -> Bool -> Int -> [Input]
cases carrier base layer depth
  | depth == 0 = [Hole]
  | otherwise =
      [Con (D.constructorName root name) args
      | ((_,types),(name,_)) <- zip (D.alternatives carrier) (D.alternatives root)
      , args <- mapM field types]
  where
    root = if layer then base else carrier
    field t | t == D.nameOf carrier = cases carrier base False (depth-1)
            | otherwise = [Hole]

verify :: Defs -> M.Map String D.Description -> String -> String -> Int ->
          Type -> Bool -> Either String ()
verify defs shapes owner impl arity carrier canonical = do
  law "build after observe" False ["observe","build"]
  law "observe after build" True ["build","observe"]
  when canonical $ do
    law "canonical observe" False ["observe"]
    law "canonical build" True ["build"]
  where
    method name = "@" ++ owner ++ ".@impl." ++ impl ++ "." ++ name
    checked ops input = flip evalStateT 4096 $ do
      x <- materialize defs input
      -- A builder's static arguments are opaque. No unfolding via callers.
      params <- replicateM arity (materialize defs Hole)
      let run v [] = pure v
          run v (op:rest) = do
            f <- evaluate defs [] [] (EVar noPos (method op))
            call f (params ++ [v]) >>= flip run rest
      expected <- tree x
      actual <- run x ops >>= tree
      unless (expected == actual) (bad "different symbolic results")
    law label layer ops = first (("cannot prove " ++ label ++ " for " ++ impl ++ ": ") ++) $
      case checked ops Hole of
        Right () -> Right ()
        Left problem -> case carrier of
          T key _ | Just d <- M.lookup key shapes,
                    Just base <- M.lookup (key ++ ".Layer") shapes -> do
            let split depth = do
                  let inputs = take 65 (cases d base layer depth)
                  when (length inputs > 64) (Left "case limit")
                  forM_ inputs (checked ops)
            case split 1 of
              Left "pattern inspects an opaque argument" -> split 2
              result -> result
          _ -> Left problem
