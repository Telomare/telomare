-- Let insertion for a planner that returns both a core expression and
-- typed metadata. Only the expression is wrapped by the local bindings.
module Backend.Arena.Planner.PlanBuild (module E,G,runPlan,scoped,share,reset,ifz,fresh,lam) where

import Control.Monad.State.Strict (State,evalState,state)
import Control.Monad.Writer.Strict (WriterT,runWriterT,tell,lift)
import Core.Build as E hiding (G,runG,share,reset,ifz,fresh,lam)
import Core.Term (Term(Id))
import Data.Monoid (Endo(..))

type G = WriterT (Endo E) (State Int)

fresh :: String -> G String
fresh base = lift (state (\n -> (base ++ "%" ++ show n,n+1)))

share :: E -> G E
share e@V{} = pure e
share Z = pure Z
share e = do
  name <- fresh "t"
  tell (Endo (Let name e))
  pure (V name)

bindings :: G (E,a) -> State Int (E,a)
bindings m = do
  ((e,a),wrap) <- runWriterT m
  pure (appEndo wrap e,a)

runPlan :: G (E,a) -> (E,a)
runPlan m = evalState (bindings m) 0

scoped :: G (E,a) -> G (E,a)
scoped = lift . bindings

reset :: G E -> G E
reset action = fst <$> scoped ((,()) <$> action)

ifz :: E -> G E -> G E -> G E
ifz c a b = IfZ c <$> reset a <*> reset b

lam :: (E -> G E) -> Term
lam f = compileE [("x%in",Id)] (fst (runPlan ((,()) <$> f (V "x%in"))))
