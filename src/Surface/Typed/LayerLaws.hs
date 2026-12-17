-- | Check round trips on resolved provider methods before granting their
-- laws to clients. No client assumptions or optimizer rules are in scope.
module Surface.Typed.LayerLaws (checkProvider) where

import Control.Monad (forM_, unless, when)
import Control.Monad.State.Strict (evalStateT)
import Data.Bifunctor (first)
import qualified Data.Map.Strict as M
import Surface.Syntax (Expr(EVar), noPos)
import qualified Surface.Typed.Data as D
import Surface.Typed.Equation (Algebra, LayerLaw(..), layerInterface, layerLaws, methods)
import Surface.Typed.Symbolic
import Surface.Typed.Types (Type(..), layerKey)

data Input = Hole | Con String [Input]

data Atom = Fresh Int | Applied String String (Tree Atom) deriving Eq

-- A builder can delegate to an argument's checked operations. Keep
-- applications opaque except for a declared inverse from that same
-- argument. In particular, never assume the laws currently being proved.
parameter :: M.Map String Algebra -> (String,Type) -> Symbol Atom
parameter theories (x,T k [_])
  | Just alg <- M.lookup k theories, layerInterface alg =
    Bundle (Witness x []) (Fn (\select -> call select (map (field alg) (methods alg))))
  where
    field alg (_,m,T "->" _) = Fn $ \v -> do
      t <- tree v
      pure $ Data $ case t of
        Unknown (Applied y n u)
          | x == y, (n,m) `elem` [(a,b) | LayerLaw _ a b <- layerLaws alg] -> u
        _ -> Unknown (Applied x m t)
    field _ _ = Fn (\_ -> bad "opaque layer map")
parameter _ _ = Fn (\_ -> bad "opaque implementation")

-- Equal field types do not imply equal values. Give every occurrence
-- a fresh unknown, including repeated occurrences of a recursive field.
materialize :: Defs -> Input -> Proof (Symbol Atom)
materialize _ Hole = Data . Unknown . Fresh <$> tick
materialize defs (Con name fields) = do
  ctor <- evaluate defs [] [] (EVar noPos name)
  mapM (materialize defs) fields >>= call ctor

-- Both descriptions come from the same checked derivation. The original
-- declaration identifies recursive positions before type instantiation.
cases :: D.Description -> D.Description -> Int -> [Input]
cases _ _ 0 = [Hole]
cases carrier root depth =
  [Con (D.constructorName root name) args
  | (name,fields) <- D.alternatives carrier
  , args <- mapM field fields]
  where
    field t | t == D.nameOf carrier = cases carrier carrier (depth-1)
            | otherwise = [Hole]

checkProvider :: M.Map String Algebra -> Defs -> M.Map String D.Description ->
                 String -> String -> [(String,Type)] -> Algebra -> Type -> Bool -> Either String ()
checkProvider theories defs shapes owner impl args alg carrier generated =
  forM_ (layerLaws alg) $ \(LayerLaw label inner outer) ->
    first (("cannot prove law " ++ impl ++ "." ++ label ++ ": ") ++) $ do
      let ops = [inner,outer]
      -- For generated conversions also check representation preservation
      -- independently. Inverse user methods may legitimately permute fields.
      when generated (checked [inner] Hole)
      case checked ops Hole of
        Right () -> Right ()
        Left reason -> case carrier of
          T key _ | Just d <- M.lookup key shapes
                  , Just base <- M.lookup (layerKey key) shapes -> do
            let onTree = inner `elem` [m | (_,m,T "->" [Slot 0,_]) <- methods alg]
                root = if onTree then d else base
                split depth = do
                  let inputs = take 65 (cases d root depth)
                  when (null inputs || length inputs > 64) (Left "layer case limit")
                  forM_ inputs (checked ops)
            case split 1 of
              Left e | e == opaquePattern -> split 2
              result -> result
          _ -> Left reason
  where
    checked ops input = flip evalStateT 4096 $ do
      x <- materialize defs input
      let params = map (parameter theories) args
          run v [] = pure v
          run v (op:rest) = do
            let key = "@" ++ owner ++ ".@impl." ++ impl ++ "." ++ op
            f <- evaluate defs [] [] (EVar noPos key)
            call f (params ++ [v]) >>= flip run rest
      expected <- tree x
      actual <- run x ops >>= tree
      unless (expected == actual) (bad "different symbolic results")
