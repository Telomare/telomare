-- | Elaborate unconditional client equalities in an isolated type store.
-- Only checked selectors and public implementation types supply evidence.
module Surface.Typed.Calculus (proves) where

import Control.Monad (foldM, unless, when)
import Control.Monad.State.Strict (StateT, get, put, modify, runStateT, lift)
import qualified Data.IntSet as IS
import Data.List (isPrefixOf, nubBy)
import qualified Data.Map.Strict as M
import qualified Data.Set as S
import Surface.Parser (Relation(..))
import Surface.Syntax
import qualified Surface.Typed.Equation as Q
import Surface.Typed.Proof
import Surface.Typed.Symbolic (Defs, Witness(..))
import Surface.Typed.Types

data Evidence = Evidence Witness Q.Algebra Type
data Binding = Dictionary Evidence | Term ExprT
type Build = StateT (Int,[Evidence]) Infer

-- Inherited laws refer to the selector of its declaring ancestor.
methods :: Q.Algebra -> [(String,String,Type)]
methods alg = [(Q.selector origin m,m,t) | origin <- Q.lineage alg, (_,m,t) <- Q.ownMethods origin]

constant :: String -> Type -> Infer ExprT
constant name template = do
  t <- open template
  wellFormed t
  pure (At t (Global name))

method :: Evidence -> String -> Type -> Infer ExprT
method (Evidence w _ carrier) selector t =
  constant (show (w,selector)) (Q.methodType carrier t)

apply :: ExprT -> ExprT -> Infer ExprT
apply f x = do
  out <- fresh
  unify (ty f) (ty x ~> out)
  pure (At out (App f x))

-- Check the two definitions that license reduction, including when
-- checking the Prelude module itself.
combinator :: Defs -> String -> Infer ExprT
combinator defs key
  | Just d <- M.lookup key defs, Nothing <- defHeader d
  , [Clause _ ps body] <- defClauses d = case (key,ps,body) of
      ("@Prelude.id",[PVar _ x],EVar _ y) | x == y -> constant "id" (a ~> a)
      ("@Prelude.compose",[PVar _ f,PVar _ g,PVar _ x],
        EApp (EVar _ h) (EApp (EVar _ k) (EVar _ y))) | [f,g,x] == [h,k,y] ->
          constant "compose" ((b ~> c) ~> (a ~> b) ~> a ~> c)
      _ -> unknown
  | otherwise = unknown
  where
    a = Slot 0
    b = Slot 1
    c = Slot 2
    unknown = reject "unsupported prelude definition"

equate :: (Type -> Type) -> ExprT -> ExprT -> Infer Goal
equate close a b = do
  when (any ((> 512) . nodes) [a,b]) (reject "equation too large")
  unify (ty a) (ty b)
  (,) <$> finish close a <*> finish close b

-- Only variables introduced while building the schema are flexible.
-- The carrier (including a partially applied constructor) stays rigid.
laws :: Defs -> Evidence -> Infer [Rule]
laws defs ev@(Evidence w alg carrier) = sequence $
  [do a <- scalar l
      b <- scalar r
      -- A variable alone has no selector at which to start a rewrite.
      -- As in the scalar checker, prefer the smaller side as the result.
      if nodes a < nodes b then rule label b a else rule label a b
    | Q.Rule label _ [] (Equal l r) <- Q.rules alg] ++
  [mapping label m kind | Q.MapLaw label m kind <- Q.mapLaws alg] ++
  [do x <- At <$> fresh <*> pure (Param "x")
      y <- call inner [x]
      z <- call outer [y]
      rule label z x
    | Q.LayerLaw label inner outer <- Q.layerLaws alg]
  where
    rule label a b = Rule (show (w,carrier,label)) <$> equate id a b
    call m args = case [(s,t) | (s,n,t) <- methods alg, n == m] of
      [(s,t)] -> method ev s t >>= \f -> foldM apply f args
      _ -> reject "unknown law method"
    scalar (Q.V n) = pure (At carrier (Param n))
    scalar (Q.Op m xs) = mapM scalar xs >>= call m
    mapping label m kind = do
      a <- fresh
      let xs = At (application carrier a) (Param "xs")
      case kind of
        Q.Identity -> do
          i <- combinator defs "@Prelude.id"
          lhs <- call m [i,xs]
          rule label lhs xs
        Q.Composition -> do
          b <- fresh
          c <- fresh
          let p = At (a ~> b) (Param "p")
              q = At (b ~> c) (Param "q")
          inner <- call m [p,xs]
          lhs <- call m [q,inner]
          compose <- combinator defs "@Prelude.compose"
          comp <- foldM apply compose [q,p]
          rhs <- call m [comp,xs]
          rule label lhs rhs

-- Only saturated builders with implementation arguments have a fixed
-- witness identity. Never open their bodies or equate two builders by
-- the implementation they happen to return.
builder :: String -> Type -> [Binding] -> Infer (Witness,Type)
builder name signature args = do
  t <- instantiate (Forall (IS.toList (free signature)) IS.empty signature)
  (ws,out) <- foldM consume ([],t) args
  result <- resolve out
  let w = Witness name (reverse ws)
  unless (null (drop 512 (parts w))) (reject "witness expansion limit")
  pure (w,result)
  where
    consume (ws,T "->" [T k [a],b]) (Dictionary (Evidence w alg t))
      | Q.entails alg k = unify a t >> pure (w:ws,b)
    consume _ _ = reject "expected implementation argument"
    parts (Witness _ ws) = () : concatMap parts ws

-- Nothing leaves the entire obligation (including its diagnostic) to
-- the other checkers. Just False means a well-formed goal lacked a proof.
proves :: S.Set String -> M.Map String Q.Algebra -> Defs -> M.Map String Type -> Def -> Type -> Maybe Bool
proves layers theories defs signatures d signature
  | [Clause _ _ (EApp (EApp (EVar _ "@sides") l) r)] <- defClauses d =
      either (const Nothing) Just $ run $ do
        modify (\s -> s {visibleLayers = layers})
        let inputs = [(n,parameter n t) | (n,t) <- Q.arguments d (fixInput signature)]
        (goal,(_,ws)) <- flip runStateT (512,[]) $ do
          a <- expand inputs l >>= term
          b <- expand inputs r >>= term
          lift (equate freeze a b)
        when (null ws) (reject "expected an interface selector")
        -- A named pair such as Tree.iso can still be polymorphic at
        -- selection. Its argument fixes the carrier. Close that carrier
        -- with the same rigid variables as the goal before making rules.
        let close (Evidence w a t) = Evidence w a . freeze <$> resolve t
            same (Evidence w _ t) (Evidence v _ u) = w == v && t == u
        used <- nubBy same <$> mapM close ws
        rules <- concat <$> mapM (laws defs) used
        pure (maybe False (replay rules goal) (search 512 rules goal))
  | otherwise = Nothing
  where
    -- Reserve negative rigid IDs for residual polymorphism in partially
    -- applied constants (see 'freeze').
    fixInput (Var i) = Rigid i
    fixInput (T n ts) = T n (map fixInput ts)
    fixInput t = t
    parameter n (T k [t]) | Just alg <- M.lookup k theories =
      Dictionary (Evidence (Witness n []) alg t)
    parameter n t = Term (At t (Param n))

    term (Term x) = pure x
    term _ = lift (reject "cannot compare implementations")
    applyArgs v [] = pure v
    applyArgs (Term f) (Term x:xs) = do
      y <- lift (apply f x)
      applyArgs (Term y) xs
    applyArgs _ _ = lift (reject "expected ordinary arguments")

    expand :: [(String,Binding)] -> Expr -> Build Binding
    expand env e = do
      (fuel,ws) <- get
      when (fuel <= 0) (lift (reject "equation expansion limit"))
      put (fuel-1,ws)
      case Q.spine e of
        (EVar _ f,xs) -> mapM (expand env) xs >>= call env f
        _ -> lift (reject "outside the applicative fragment")

    call :: [(String,Binding)] -> String -> [Binding] -> Build Binding
    call env f args
      | Just x <- lookup f env = applyArgs x args
      | isPrefixOf "@@view." f, [v@Dictionary{}] <- args = pure v
      | f `elem` ["@Prelude.id","@Prelude.compose"] = do
          op <- lift (combinator defs f)
          applyArgs (Term op) args
      | Dictionary ev@(Evidence _ alg _):rest <- args
      , Just t <- lookup f [(s,sig) | (s,_,sig) <- methods alg] = do
          when (Q.predicates alg) (lift (reject "predicate proof"))
          (fuel,ws) <- get
          put (fuel,ev:ws)
          op <- lift (method ev f t)
          applyArgs (Term op) rest
      | Just sig <- M.lookup f signatures
      , T k [_] <- Q.result sig, Just alg <- M.lookup k theories = do
          (w,t) <- lift (builder f sig args)
          case t of
            T _ [carrier] -> pure (Dictionary (Evidence w alg carrier))
            _ -> lift (reject "unsaturated builder")
      | Just helper <- M.lookup f defs, Nothing <- defHeader helper
      , [Clause _ ps body] <- defClauses helper
      , let names = [x | PVar _ x <- ps]
      , length names == length ps, length args >= length ps = do
          body' <- expand (zip names args) body
          applyArgs body' (drop (length ps) args)
      | otherwise = lift (reject "unsupported equation expression")
