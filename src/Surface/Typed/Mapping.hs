-- | Structural induction at a mapping provider, pointwise reasoning
-- at a client. Both operate on the actual definitions after resolution.
module Surface.Typed.Mapping (checkProvider, checkClient, evidence) where

import Control.Monad (forM_, foldM, unless, when, zipWithM)
import Control.Monad.State.Strict
import Data.Bifunctor (first)
import qualified Data.Map.Strict as M
import Surface.Parser (Relation(..))
import Surface.Syntax
import qualified Surface.Typed.Data as D
import Surface.Typed.Equation
import Surface.Typed.Types (Type(..), Infer, at, reject, isFamily)

-- A path is a sequence of abstract operations in outermost-first order.
-- Equal names mean the SAME bound witness, never just the same type.
data Key = Key String String [Mapping] deriving (Eq,Show)
data Op = Atom String | Lift Key [Op] deriving (Eq,Show)
data Origin = Element Int | Child Int | Probe Int | Input String | Whole deriving (Eq,Show)
data Tree = Z | Pair Tree Tree | Unknown Origin [Op] deriving (Eq,Show)

-- Normal forms for the identity and composition equations.
push :: Op -> [Op] -> [Op]
push (Lift (Key _ _ laws) []) rest | Identity `elem` laws = rest
push (Lift f@(Key _ _ laws) as) (Lift g bs:rest)
  | f == g, Composition `elem` laws = push (Lift f (foldr push bs as)) rest
push op rest = op:rest

type Proof = StateT Int (Either String)
data Value = Data Tree | Fn (Value -> Proof Value)
type Defs = M.Map String Def
type Env = [(String,Value)]

bad :: String -> Proof a
bad = lift . Left

tick :: Proof Int
tick = do
  n <- get
  when (n <= 0) (bad "symbolic expansion limit")
  put (n-1)
  pure n

tree :: Value -> Proof Tree
tree (Data t) = pure t
tree _ = bad "unapplied operation"

apply :: Value -> Value -> Proof Value
apply (Fn f) x = tick >> f x
apply _ _ = bad "expected an operation"

call :: Value -> [Value] -> Proof Value
call = foldM apply

arrow :: [Op] -> Value
arrow ops = Fn $ \x -> case x of
  Data (Unknown i path) -> pure (Data (Unknown i (foldr push path ops)))
  _ -> bad "cannot inspect a field"

-- Compare functions extensionally at a fresh opaque argument. In this
-- fragment the result must be a path starting at that very argument.
pathOf :: Value -> Proof [Op]
pathOf f = do
  i <- Probe <$> tick
  t <- apply f (Data (Unknown i [])) >>= tree
  case t of
    Unknown j ops | i == j -> pure ops
    _ -> bad "outside the path fragment"

abstractMap :: Key -> Value
abstractMap key = Fn $ \f -> do
  ops <- pathOf f
  pure (arrow [Lift key ops])

-- The induction hypotheses apply only to a strict recursive field.
-- The second call in composition can be on its already mapped image.
induction :: Key -> Value
induction key = Fn $ \f -> pure $ Fn $ \x -> case x of
  Data (Unknown (Child _) ops) | all self ops -> call (abstractMap key) [f,x]
  _ -> bad "recursion outside the induction hypothesis"
  where
    self (Lift k _) = k == key
    self _ = False

numeral :: Integral n => n -> Tree
numeral 0 = Z
numeral n = Pair Z (numeral (n-1))

match :: Pat -> Value -> Proof (Maybe Env)
match PWild _ = pure (Just [])
match (PVar _ n) v = pure (Just [(n,v)])
match _ (Data Unknown{}) = bad "pattern inspects an opaque argument"
match (PNat 0) (Data Z) = pure (Just [])
match (PNat _) (Data Z) = pure Nothing
match (PNat 0) (Data Pair{}) = pure Nothing
match (PNat n) x@(Data Pair{}) = match (PPair (PNat 0) (PNat (n-1))) x
match (PPair a b) (Data (Pair x y)) = do
  l <- match a (Data x)
  case l of
    Nothing -> pure Nothing
    Just ps -> fmap (ps ++) <$> match b (Data y)
match (PPair _ _) (Data Z) = pure Nothing
match _ _ = bad "unsupported pattern"

-- Globals have been resolved by Surface.Typed. Evaluate every global
-- with a fresh lexical scope, keeping only the chosen induction hypothesis.
evaluate :: Defs -> Env -> Env -> Expr -> Proof Value
evaluate defs special = expr
  where
    global n | Just v <- lookup n special = pure v
    global "Nil" = pure (Data Z)
    global "Cons" = pure (Fn (\a -> pure (Fn (\b -> pair a b))))
    global n = case M.lookup n defs of
      Just d | Nothing <- defHeader d -> tick >> collect [] (defArity d) (defClauses d) []
      _ -> bad ("unsupported global " ++ n)
    collect env 0 cs args = select env cs (reverse args)
    collect env n cs args = pure (Fn (\a -> collect env (n-1) cs (a:args)))
    select _ [] _ = bad "uncovered patterns"
    select env (Clause _ ps body:cs) args = do
      unless (length ps == length args) (bad "wrong clause arity")
      parts <- zipWithM match ps args
      case sequence parts of
        Nothing -> select env cs args
        Just locals -> expr (concat locals ++ env) body
    pair a b = Data <$> (Pair <$> tree a <*> tree b)
    expr env e = tick >> case e of
      EVar _ n -> maybe (global n) pure (lookup n env)
      EApp f x -> do fn <- expr env f; arg <- expr env x; apply fn arg
      EPair a b -> do x <- expr env a; y <- expr env b; pair x y
      ENat n | n <= 4096 -> pure (Data (numeral n))
      ELam p ps body -> collect env (length ps) [Clause p ps body] []
      ECase p x bs -> do
        v <- expr env x
        select env [Clause p [pat] b | (pat,b) <- bs] [v]
      EIf _ cond yes no -> do
        t <- expr env cond >>= tree
        case t of
          Z -> expr env no
          Pair _ _ -> expr env yes
          _ -> bad "branch on an opaque result"
      _ -> bad "unsupported expression"

-- Follow aliases only. Inside a recursive helper, the induction
-- hypothesis must refer to exactly the operation being proved.
root :: Defs -> [String] -> String -> Either String String
root defs seen n
  | n `elem` seen = Left "cyclic method alias"
  | Just d <- M.lookup n defs, Nothing <- defHeader d,
    [Clause _ ps body] <- defClauses d,
    (EVar _ m,args) <- spine body,
    let names = [x | PVar _ x <- ps],
    length names == length ps, m `notElem` names,
    length args == length names, [x | EVar _ x <- args] == names =
      root defs (n:seen) m
  | otherwise = Right n

-- Only the description visible to the implementation can supply cases.
-- The recursive fields are precisely those admitted by Data.describe.
shapes :: M.Map String D.Description -> Type -> Either String [(String,[Origin])]
shapes _ (T "@constructor" [T "List" []]) =
  Right [("Nil",[]),("Cons",[Element 0,Child 1])]
shapes descriptions (T "@constructor" [T k _])
  | Just d <- M.lookup k descriptions =
      let field i t = if t == D.nameOf d then Child i else Element i
      in Right [(D.constructorName d c,zipWith field [0..] ts) | (c,ts) <- D.alternatives d]
shapes _ _ = Left "mapping proof needs a visible structural description"

same :: Value -> Value -> Proof ()
same a b = do
  x <- tree a
  y <- tree b
  -- Sharing in a local definition can double the expanded result in one
  -- step. Bound comparison work independently of the evaluation budget.
  when (any ((> 4096) . length . take 4097 . nodes) [x,y]) (bad "symbolic result limit")
  unless (x == y) (bad "different symbolic results")
  where
    nodes Z = [()]
    nodes (Pair x y) = () : (nodes x ++ nodes y)
    nodes (Unknown _ ops) = () : concatMap action ops
    action (Atom _) = [()]
    action (Lift _ ops) = () : concatMap action ops

-- Establish all of a method's equations by simultaneous induction. The
-- root is unfolded; only recursive calls on children get the hypotheses.
checkProvider :: Defs -> Env -> M.Map String D.Description -> String -> String -> Algebra -> Type -> Either String ()
checkProvider defs proven descriptions owner impl alg carrier =
  forM_ (mapLaws alg) $ \(MapLaw label m kind) ->
    first (("cannot prove law " ++ impl ++ "." ++ label ++ ": ") ++) $ do
      let symbol = "@" ++ owner ++ ".@impl." ++ impl ++ "." ++ m
          hyp = Key impl m [k | MapLaw _ n k <- mapLaws alg,n == m]
      key <- root defs [] symbol
      d <- maybe (Left "unknown mapping") Right (M.lookup key defs)
      let var = EVar noPos
          opaque i = Data (Unknown i [])
          prove x = do
            method <- evaluate (M.insert "@entry" d defs) ((key,induction hyp):proven) [] (var "@entry")
            let run f input = call method [arrow f,input]
            case kind of
              Identity -> run [] x >>= flip same x
              Composition -> do
                left <- run [Atom "p"] x >>= run [Atom "q"]
                right <- run [Atom "q",Atom "p"] x
                same left right
      -- Delegation can discharge the law without opening the data type.
      -- Whole is never eligible for the induction hypothesis.
      case evalStateT (prove (opaque Whole)) 4096 of
        Right () -> pure ()
        Left _ -> do
          cases <- shapes descriptions carrier
          forM_ cases $ \(c,fields) -> first ((c ++ ": ") ++) $ flip evalStateT 4096 $ do
            constructor <- evaluate defs [] [] (var c)
            call constructor (map opaque fields) >>= prove

-- Pass symbolic fields through the real, checked selectors and views.
-- A parent projection retains the key of the original parameter.
parameter :: M.Map String Algebra -> (String,Type) -> (String,Value)
parameter theories (x,t) = (x,case t of
  T k [_] | Just alg <- M.lookup k theories ->
    let field (_,m,_) = case [r | MapLaw _ n r <- mapLaws alg,n == m] of
          [] -> Fn (\_ -> bad ("no mapping laws for " ++ m))
          laws -> abstractMap (Key x m laws)
    in Fn (\select -> call select (map field (methods alg)))
  T "->" _ -> arrow [Atom x]
  _ -> Data (Unknown (Input x) []))

-- Only previously checked bundles may supply facts about opaque fields.
evidence :: M.Map String Algebra -> [(String,Type)] -> Env
evidence theories xs =
  [parameter theories entry | entry@(_,T k [_]) <- xs, Just alg <- [M.lookup k theories],
                              not (null (mapLaws alg))]

checkClient :: M.Map String Algebra -> Defs -> Env -> Def -> Type -> Infer ()
checkClient theories defs proven d ty = at (defPos d) ("in law " ++ label) $ do
  let params = arguments d ty
      witness (T k [_]) = M.member k theories && not (isFamily k)
      witness _ = False
  when (any (witness . snd) params) (reject "cannot mix carrier and constructor proofs")
  case defClauses d of
    [Clause _ _ body] -> do
      relations <- relationsOf body
      case relations of
        [Equal a b] -> do
          let evaluateSide = evaluate defs proven (map (parameter theories) params)
          lift $ first ("cannot prove mapping equation: " ++) $ flip evalStateT 4096 $ do
            l <- evaluateSide a
            r <- evaluateSide b
            same l r
        _ -> reject "expected an unconditional mapping equality"
    _ -> reject "invalid mapping equation"
  where label = reverse (takeWhile (/='.') (reverse (defName d)))
