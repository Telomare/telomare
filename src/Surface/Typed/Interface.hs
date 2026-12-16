-- | Static bundles of operations. A bundle passes its components to a
-- selector, so the existing specializer eliminates both at every use.
module Surface.Typed.Interface
  ( projections, implementation, equationsOf, proofBindings
  , requireView, solveViews, withViews
  ) where

import Control.Monad (forM, forM_, unless, when)
import Control.Monad.State.Strict (gets, modify)
import Data.List (nub)
import qualified Data.IntSet as IS
import qualified Data.Map.Strict as M
import Surface.Parser
import Surface.Syntax
import Surface.Typed.Data (parseType, signature, slotKinds)
import Surface.Typed.Equation
import Surface.Typed.Environment
import Surface.Typed.Types

-- A method takes the bundle as an extra first argument.
projections :: Algebra -> Infer [((String,Entry),Def)]
projections alg = forM (ownMethods alg) $ \(p,n,template) -> do
  let t = Slot 0
      name = selector alg n
      args = [PVar p ("@field." ++ m) | (_,m,_) <- methods alg]
      pick = ELam p args (EVar p ("@field." ++ n))
      body = EApp (EVar p "@dict") pick
  sig <- closed (T (identity alg) [t] ~> template)
  pure ((n,Entry name sig Nothing),Def name p [Clause p [PVar p "@dict"] body] Nothing Nothing)

proofBindings :: Infer [(String,Entry)]
proofBindings = do
  sig <- closed (Slot 0 ~> Slot 0 ~> bool)
  pure [("@sides",Entry "@sides" sig Nothing),("@apart",Entry "@apart" sig Nothing),
        ("@given",binding "@given" (bool ~> bool ~> bool)),
        ("@natEq",binding "==" (nat ~> nat ~> bool)),
        ("@treeEq",Entry "same" sig Nothing)]

-- Type-check both sides and infer the abstract parameter in the usual
-- dependency order. The proof checker consumes these before erasure.
equationsOf :: [Equation] -> [Def]
equationsOf eqs =
  [ Def ("@equation." ++ name) p
      [Clause p (map (PVar p) vs) (foldr (binary p "@given") (encode p goal) (map (encode p) guards))]
      Nothing Nothing
  | Equation p name vs guards goal <- eqs ]
  where
    binary p n a b = EApp (EApp (EVar p n) a) b
    encode p (Equal a b) = binary p "@sides" a b
    encode p (Distinct a b) = binary p "@apart" a b

-- The hidden packer is the only introduction form for an interface.
-- Its source name cannot be spelled by a program.
implementation :: String -> Env -> Implementation -> Infer ((String,Entry),Def,[Def],[(String,Type)])
implementation owner env (Implementation p name iface carrier bodies) =
  at p ("in implementation " ++ name) $ do
    alg <- case M.lookup iface (domains env) >>= \(k,_) -> M.lookup k (algebras env) of
      Nothing -> reject ("unknown interface " ++ iface)
      Just a -> pure a
    t <- if isFamily (identity alg)
      then do
        headType <- signature (domains env) [EApp (EVar p iface) carrier]
        case headType of
          T _ [x@(T "@constructor" _)] | not (any snd (slotKinds x)) -> pure x
          _ -> reject "an implementation needs a named data constructor with ordinary parameters"
      else do x <- parseType (domains env) [] carrier
              value x
              pure x
    let names = map fst bodies
        ms = methods alg
        fields = [m | (_,m,_) <- ms]
        private m = "@impl." ++ name ++ "." ++ m
        pack = "@pack." ++ name
        packed = "@" ++ owner ++ "." ++ pack
        signatures = [(private m,methodType t r) | (_,m,r) <- ms]
        var = EVar p
        args = map ("@field." ++) fields
        packPos = p {posFile = "<pack " ++ show p ++ ">"}
        packBody = foldl EApp (var "@select") (map var args)
        factory = Def packed packPos
          [Clause packPos (map (PVar p) (args ++ ["@select"])) packBody] Nothing Nothing
        bundle = Def name p [Clause p [] (foldl EApp (var pack) (map (var . private) fields))] Nothing Nothing
    when (length names /= length (nub names)) (reject "duplicate method definition")
    unless (all (`elem` fields) names) (reject ("unknown method in " ++ iface))
    defs <- forM ms $ \(_,m,r) -> case lookup m bodies of
      Nothing -> reject ("missing method " ++ m)
      Just c -> do
        when (length (clPats c) > arity r) (reject ("too many parameters for " ++ m))
        pure (Def (private m) (clPos c) [c] Nothing Nothing)
    -- Open each field independently. The separate promises below check
    -- universality before the hidden packer can use any of these fields.
    arg <- open t
    types <- mapM (\(_,_,r) -> open (methodType arg r)) ms
    packSig <- generalize IS.empty (foldr (~>) (T (identity alg) [arg]) types)
    -- Check every equation as a separate ordinary universal obligation.
    -- Method names are resolved at the implementation, never at the caller.
    let obligation (Rule law xs guards goal) =
          let q = p {posFile = posFile p ++ " [" ++ iface ++ "." ++ law ++ "]"}
              term (V x) = EVar q ("@arg." ++ x)
              term (Op "@if" [c,a,b]) = EIf q (term c) (term a) (term b)
              term (Op m []) | m `elem` ["True","False"] = EVar q m
              term (Op m ts) = foldl EApp (EVar q (private m)) (map term ts)
              equal domain x y
                | domain == nat = EApp (EApp (EVar q "@natEq") x) y
                | domain == bool = EIf q x y (EIf q y (EVar q "False") (EVar q "True"))
                | otherwise = EApp (EApp (EVar q "@treeEq") x) y
              test (Equal a b) = equal (if predicates alg && booleanTerm a then bool else t) (term a) (term b)
              test (Distinct a b) = EIf q (test (Equal a b)) (EVar q "False") (EVar q "True")
              given cond body = EIf q (test cond) body (EVar q "True")
              ps = if null xs then [PWild] else [PVar q ("@arg." ++ x) | x <- xs]
              sig = replicate (length ps) carrier ++ [EVar q "Bool"]
              post = ELam q [PVar q "@result"] (EVar q "@result")
              hdr = Header q ps Nothing (Just post) Nothing
          in Def ("@law." ++ name ++ "." ++ law) q
               [Clause q ps (foldr given (test goal) guards)] (Just hdr) (Just sig)
    pure ((pack,Entry packed packSig Nothing),factory,bundle : defs ++ map obligation (rules alg),signatures)

-- Project by declaration, not by a prefix of the bundle. In a diamond
-- the second parent can have its fields interleaved with the first's.
requireView :: Pos -> Type -> Type -> Expr -> Infer Expr
requireView p actual needed e = do
  i <- freshId
  let name = "@@view." ++ show i
  modify (\s -> s {pendingViews = View p name actual needed : pendingViews s})
  pure (EApp (EVar p name) e)

solveViews :: Env -> Infer ()
solveViews env = do
  views <- gets pendingViews
  uses <- forM views $ \(View p _ from to) -> do
    t <- resolve from
    pure (t,(p,to))
  let algs = algebras env
      supplies a (_,T parent [_]) = entails a parent
      supplies _ _ = False
      entailsAll requirements (T k [_]) | Just a <- M.lookup k algs =
        all (supplies a) requirements
      entailsAll _ _ = False
  -- Pick the strongest *requested* interface. Inventing a descendant
  -- here would change inference when an unrelated module was imported.
  let groups = M.fromListWith (++) [(v,[r]) | (v@Var{},r) <- uses]
  forM_ (M.toList groups) $ \(t,rs) ->
    case [r | (_,r) <- rs, entailsAll rs r] of
      best:_ -> unify t best
      [] -> reject (show (fst (head rs)) ++ ": incomparable interface requirements, give a signature")
  forM_ views $ \(View p _ from to) -> at p "in interface argument" $ do
    actual <- resolve from
    case (actual,to) of
      (T k [a],T parent [b]) | Just alg <- M.lookup k algs, entails alg parent -> unify a b
      _ -> reject (display actual ++ " does not supply " ++ display to)

withViews :: Env -> IS.IntSet -> Infer a -> Infer (a,[Def])
withViews env captured check = do
  outer <- gets pendingViews
  modify (\s -> s {pendingViews = []})
  result <- check
  -- A let-bound helper may use a captured implementation before its
  -- enclosing function requests a stronger interface. The enclosing
  -- group owns these uses and their as-yet unknown carrier types.
  outsideVars <- outside (map (mono . Var) (IS.toList captured))
  pending <- gets pendingViews
  uses <- forM pending $ \v@(View _ _ from _) -> do
    t <- resolve from
    let deferred = case t of
          Var i -> IS.member i outsideVars
          _ -> False
    pure (deferred,v)
  let views = [v | (False,v) <- uses]
  modify (\s -> s {pendingViews = views})
  solveViews env
  modify (\s -> s {pendingViews = [v | (True,v) <- uses] ++ outer})
  defs <- forM views $ \(View site name from to) -> do
    actual <- resolve from
    let fields (T k _) = [m | (_,m,_) <- methods (algebras env M.! k)]
        fields _ = []
        p = site {posFile = "<" ++ name ++ ">"}
        var = EVar p
        arg m = "@field." ++ m
        pick = foldl EApp (var "@select") (map (var . arg) (fields to))
        select = ELam p (map (PVar p . arg) (fields actual)) pick
        adapt = EApp (var "@dict") select
        clause | fields actual == fields to = Clause p [PVar p "@dict"] (var "@dict")
               | otherwise = Clause p [PVar p "@dict",PVar p "@select"] adapt
    pure (Def name p [clause] Nothing Nothing)
  pure (result,defs)
