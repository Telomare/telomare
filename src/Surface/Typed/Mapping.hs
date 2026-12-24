-- | Structural induction at a mapping provider, pointwise reasoning
-- at a client. Both operate on the actual definitions after resolution.
module Surface.Typed.Mapping (checkProvider, checkClient, evidence) where

import Control.Monad (forM_, unless, when)
import Control.Monad.State.Strict
import Data.Bifunctor (first)
import qualified Data.Map.Strict as M
import Surface.Parser (Relation(..))
import Surface.Syntax
import qualified Surface.Typed.Data as D
import Surface.Typed.Equation
import Surface.Typed.Symbolic
import Surface.Typed.Types (Type(..), Infer, at, reject, isFamily)

-- A path is a sequence of abstract operations in outermost-first order.
-- Equal names mean the SAME bound witness, never just the same type.
data Key = Key Witness String [Mapping] deriving (Eq,Show)
data Op = Atom String | Lift Key [Op] deriving (Eq,Show)
data Origin = Element Int | Child Int | Probe Int | Input String | Whole deriving (Eq,Show)
type Value = Symbol (Origin,[Op])
type Env = Environment (Origin,[Op])

-- Normal forms for the identity and composition equations.
push :: Op -> [Op] -> [Op]
push (Lift (Key _ _ laws) []) rest | Identity `elem` laws = rest
push (Lift f@(Key _ _ laws) as) (Lift g bs:rest)
  | f == g, Composition `elem` laws = push (Lift f (foldr push bs as)) rest
push op rest = op:rest

arrow :: [Op] -> Value
arrow ops = Fn $ \x -> case x of
  Data (Unknown (i,path)) -> pure (Data (Unknown (i,foldr push path ops)))
  _ -> bad "cannot inspect a field"

-- Compare functions extensionally at a fresh opaque argument. In this
-- fragment the result must be a path starting at that very argument.
pathOf :: Value -> Proof [Op]
pathOf f = do
  i <- Probe <$> tick
  t <- apply f (Data (Unknown (i,[]))) >>= tree
  case t of
    Unknown (j,ops) | i == j -> pure ops
    _ -> bad "outside the path fragment"

abstractMap :: Key -> Value
abstractMap key = Fn $ \f -> do
  ops <- pathOf f
  pure (arrow [Lift key ops])

-- The induction hypotheses apply only to a strict recursive field.
-- The second call in composition can be on its already mapped image.
induction :: Key -> [String] -> Value
induction key (expected:rest) = Fn $ \arg -> case arg of
  Bundle (Witness actual []) _ | actual == expected -> pure (induction key rest)
  _ -> bad "recursive mapping changed its implementation arguments"
induction key [] = Fn $ \f -> pure $ Fn $ \x -> case x of
  Data (Unknown (Child _,ops)) | all self ops -> call (abstractMap key) [f,x]
  _ -> bad "recursion outside the induction hypothesis"
  where
    self (Lift k _) = k == key
    self _ = False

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
    nodes (Unknown (_,ops)) = () : concatMap action ops
    action (Atom _) = [()]
    action (Lift _ ops) = () : concatMap action ops

-- Establish all of a method's equations by simultaneous induction. The
-- root is unfolded; only recursive calls on children get the hypotheses.
checkProvider :: M.Map String Algebra -> Defs -> Env -> M.Map String D.Description ->
                 String -> String -> [(String,Type)] -> Algebra -> Type -> Either String ()
checkProvider theories defs proven descriptions owner impl params alg carrier =
  forM_ (mapLaws alg) $ \(MapLaw label m kind) ->
    first (("cannot prove law " ++ impl ++ "." ++ label ++ ": ") ++) $ do
      let symbol = "@" ++ owner ++ ".@impl." ++ impl ++ "." ++ m
          hyp = Key (Witness symbol []) m [k | MapLaw _ n k <- mapLaws alg,n == m]
      key <- root defs [] symbol
      methodDef <- maybe (Left "unknown mapping") Right (M.lookup key defs)
      -- An independently checked postcondition adds no input restriction.
      -- Unfold the actual clauses without assuming the claim.
      let d = case defHeader methodDef of
            Just (Header _ ps Nothing (Just _) Nothing) | all binder ps -> methodDef { defHeader = Nothing }
            _ -> methodDef
          binder PVar{} = True
          binder PWild = True
          binder _ = False
      let var = EVar noPos
          opaque i = Data (Unknown (i,[]))
          inputs = map (snd . parameter theories) params
          -- A hypothesis about this particular map requires both the
          -- same evidence in the same order and a strict child.
          globals = (key,induction hyp (map fst params)):proven
          prove x = do
            method <- evaluate (M.insert "@entry" d defs) globals [] (var "@entry")
            let run f input = call method (inputs ++ [arrow f,input])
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
bundle :: M.Map String Algebra -> Witness -> Algebra -> Value
bundle theories w alg = Bundle w (Fn (\select -> call select (map field (methods alg))))
  where
    -- Project the verified map from this specific reader. Equal layer
    -- types alone give no reason to identify two readers' methods.
    field (_,m,T k [T "@layer" _])
      | isFamily k, Just functor <- M.lookup k theories =
          bundle theories (Witness ("@layer." ++ m) [w]) functor
    field (_,m,_) = case [r | MapLaw _ n r <- mapLaws alg,n == m] of
      [] -> Fn (\_ -> bad ("no mapping laws for " ++ m))
      laws -> abstractMap (Key w m laws)

parameter :: M.Map String Algebra -> (String,Type) -> (String,Value)
parameter theories (x,t) = (x,case t of
  T k [_] | Just alg <- M.lookup k theories -> bundle theories (Witness x []) alg
  T "->" _ -> arrow [Atom x]
  _ -> Data (Unknown (Input x,[])))

-- Only previously checked bundles may supply facts about opaque fields.
evidence :: M.Map String Algebra -> [(String,Type)] -> Env
evidence theories xs =
  [(x,build x alg [] t) | (x,t) <- xs, T k [_] <- [result t],
                          Just alg <- [M.lookup k theories], isFamily k || layerInterface alg, accepts t]
  where
    accepts (T "->" [T k [_],r]) =
      (isFamily k || maybe False layerInterface (M.lookup k theories)) && accepts r
    accepts (T "->" _) = False
    accepts _ = True
    build x alg args (T "->" [_,r]) = Fn $ \v -> case v of
      Bundle w _ -> do
        -- Bound duplication even when a let shares a large proof term.
        when (length (take 513 (nodes w)) > 512) (bad "witness expansion limit")
        pure (build x alg (w:args) r)
      _ -> bad "expected a checked constructor implementation"
    build x alg args _ = bundle theories (Witness x (reverse args)) alg
    nodes (Witness _ args) = () : concatMap nodes args

checkClient :: M.Map String Algebra -> Defs -> Env -> Def -> Type -> Infer ()
checkClient theories defs proven d ty = at (defPos d) ("in law " ++ label) $ do
  let params = arguments d ty
      witness (T k [_]) = maybe False (not . layerInterface) (M.lookup k theories) && not (isFamily k)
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
