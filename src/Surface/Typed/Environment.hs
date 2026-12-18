{-# LANGUAGE DeriveAnyClass #-}
module Surface.Typed.Environment where

import Data.Binary (Binary)
import GHC.Generics (Generic)
import Control.Monad (forM, unless)
import qualified Data.IntSet as IS
import qualified Data.Map.Strict as M
import Surface.Syntax
import Surface.Typed.Data
import Surface.Typed.Equation (Algebra)
import Surface.Typed.Types

-- The checker sees only exported entries. The erased program uses unique
-- symbols so a private binding in another import cannot shadow a public one.
data Entry = Entry { symbol :: String, scheme :: Scheme, constructor :: Maybe Constructor }
  deriving (Generic,Binary)

-- Keep the representation explicit so a stored environment contains
-- exactly the same pattern compiler inputs as a freshly checked one.
data Encoding = Numeral | Fields | Variant deriving (Generic,Binary)

data Constructor = Constructor
  { branch :: Int
  , arities :: [Int]
  , encoding :: Encoding
  } deriving (Generic,Binary)

unpack :: Constructor -> [Pat] -> Pat
unpack c = case encoding c of
  Numeral -> const (PNat (fromIntegral (branch c)))
  Fields -> \ps -> case ps of
    [x,y] -> PPair x y
    _ -> PWild
  Variant -> constructorPat (branch c) (length (arities c))

data Env = Env
  { guarded :: Bool
  , terms :: M.Map String Entry
  , domains :: Domains
  , descriptions :: M.Map String Description
  , algebras :: M.Map String Algebra
  } deriving (Generic,Binary)

empty :: Env
empty = Env False M.empty M.empty M.empty M.empty

union :: Env -> Env -> Env
union a b = Env (guarded a || guarded b) (join terms) (join domains) (join descriptions) (join algebras)
  where join field = M.union (field a) (field b)

binding :: String -> Type -> Entry
binding name t = Entry name (mono t) Nothing

extend :: Env -> [(String,Entry)] -> Env
extend env entries = env {terms = M.union (M.fromList entries) (terms env)}

find :: Env -> Pos -> String -> Infer Entry
find env p n = case M.lookup n (terms env) of
  Just e -> pure e
  Nothing -> reject (show p ++ ": unknown or private name " ++ n)

-- Templates use numbered slots. Opening them once and generalizing avoids
-- sharing inference variables between clients or between imports.
closed :: Type -> Infer Scheme
closed t = open t >>= generalize IS.empty

declaration :: Description -> Infer [(String,Entry)]
declaration d = do
  let cs = alternatives d
      ns = map (length . snd) cs
      shape = ("structure " ++ short, binding (shapeName d) (T "@shape" [T (identity d) []]))
      short = domainName (identity d)
      member n = if '.' `elem` short then short ++ "." ++ n else n
  cons <- forM (zip [0..] cs) $ \(i,(n,args)) -> do
    sig <- closed (foldr (~>) (nameOf d) args)
    pure (member n,Entry (constructorName d n) sig
              (Just (Constructor i ns Variant)))
  pure (shape:cons)

-- A tree is the list of left subtrees along its right spine.
-- PackFix erases to identity and Cons already uses the host pair.
hostTree :: Type
hostTree = T "Fix" [index Unary (unary "List" [])]

standard :: Infer Env
standard = do
  let a = Slot 0
      b = Slot 1
      fixed = T "Fix" [index Unary a]
      arithmetic = [(op,nat ~> nat ~> nat) | op <- ["+","-","*"]] ++
                   [(op,nat ~> positive ~> nat) | op <- ["/","%","mod","div"]]
      orders = [(op,nat ~> nat ~> bool) | op <- ["==","/=","<","<=",">",">="]]
      functions =
        [ ("fst",pair a b ~> a), ("snd",pair a b ~> b)
        , ("withNat",a ~> (nat ~> a) ~> hostTree ~> a)
        , ("spine",hostTree ~> nat), ("same",hostTree ~> hostTree ~> bool)
        , ("natTree",nat ~> hostTree), ("nonempty",list a ~> bool)
        , ("boolTree",bool ~> hostTree)
        , ("shorter",list a ~> list b ~> bool)
        , ("dropLength",list a ~> list b ~> list a)
        , ("lengthProduct",list a ~> list b ~> nat)
        , ("firstOrLeaf",list hostTree ~> hostTree)
        , ("tailOrEmpty",list a ~> list a)
        , ("prependLeaves",hostTree ~> list a ~> hostTree) ]
      ctors =
        [ ("False",bool,0,[0,0],Numeral)
        , ("True",bool,1,[0,0],Numeral)
        , ("Unit",unit,0,[0],Numeral)
        , ("Nil",list a,0,[0,2],Numeral)
        , ("Cons",a ~> list a ~> list a,1,[0,2],Fields)
        , ("L",a ~> plus a b,0,[1,1],Variant)
        , ("R",b ~> plus a b,1,[1,1],Variant) ]
      types = [(n,(n,[])) | n <- ["Nat","Positive","Bool","Unit","Text","Char"]] ++
              [("Fix",("Fix",[Unary])),("List",("List",[Ordinary])),("NonEmpty",("NonEmpty",[Ordinary])),
               ("Sum",("+",[Ordinary,Ordinary]))]
  fs <- forM (arithmetic ++ orders ++ functions) $ \(n,t) -> do
    s <- closed t
    let actual = case n of
          "mod" -> "%"
          "div" -> "/"
          "nonempty" -> "@nonempty"
          "shorter" -> "<"
          "dropLength" -> "-"
          "lengthProduct" -> "*"
          -- Resolve the projections in the kernel's scope. A source
          -- binding named fst or snd may be in scope at the call site.
          "firstOrLeaf" -> "@firstOrLeaf"
          "tailOrEmpty" -> "@tailOrEmpty"
          "prependLeaves" -> "+"
          "natTree" -> "@identity"
          "boolTree" -> "@identity"
          _ -> n
    pure (n,Entry actual s Nothing)
  cs <- forM ctors $ \(n,t,i,ns,pat) -> do
    s <- closed t
    pure (n,Entry n s (Just (Constructor i ns pat)))
  -- A single field and a single alternative give the pattern exactly
  -- the representation of its layer. Only the constructor can introduce Fix.
  pack <- closed (application a fixed ~> fixed)
  let intro = ("PackFix",Entry "@packFix" pack (Just (Constructor 0 [1] Variant)))
  pure (Env False (M.fromList (intro : fs ++ cs)) (M.fromList types) M.empty M.empty)

-- These small definitions are erased/specialized by the normal elaborator.
-- Only type-checked source can refer to the internal descent and derive
-- combinators. Their names are not in the surface environment.
extraPrelude :: String
extraPrelude = unlines
  [ "", "Unit = 0", "Nil = 0", "Cons x xs = (x,xs)"
  , "L x = (0,x)", "R x = (1,x)"
  , "spine x = 0 + x", "isPositive n = n > 0", "hasHead xs = if xs then True else False"
  , "withNat fallback accept x = if Nat x then accept x else fallback"
  , "interpretStructure u b c n shape = shape u b c n"
  , "descendLayer visit tree p = visit id (descendLayer visit) tree p"
  ]

-- Constructor coverage is checked before erasure. In the erased tree
-- representation some bit patterns are impossible for a typed caller.
-- A wildcard row discharges those paths only for a total pattern matrix.
covers :: Env -> [[Pat]] -> Bool
covers _ [] = False
covers _ ([]:_) = True
covers env rows = case [p | p:_ <- rows, not (wild p)] of
  [] -> defaults
  PPair{}:_ -> specialize 0 2
  PCon _ c _:_ -> case M.lookup c (terms env) >>= constructor of
    Nothing -> False
    Just form -> and [specialize i n | (i,n) <- zip [0..] (arities form)]
  _ -> defaults
  where
    defaults = covers env [rest | p:rest <- rows,wild p]
    wild PVar{} = True
    wild PWild = True
    wild _ = False
    specialize i n = covers env [args ++ rest | x:rest <- rows, args <- match x]
      where
        match x | wild x = [replicate n PWild]
        match (PPair a b) = [[a,b]]
        match (PCon _ name ps)
          | Just k <- M.lookup name (terms env) >>= constructor, branch k == i = [ps]
        match _ = []

patternEnv :: Env -> [(Pat,Type)] -> Infer (Env,[Pat])
patternEnv env ps = do
  results <- mapM match ps
  let names = concatMap fst results
  unless (length names == M.size (M.fromList names)) (reject "duplicate pattern binding")
  pure (extend env names,map snd results)
  where
    match (p@(PVar _ n),t) = pure ([(n,binding n t)],p)
    match (PWild,_) = pure ([],PWild)
    match (PNat n,t) = unify t nat >> pure ([],PCheckedNat n)
    match (PCheckedNat n,t) = match (PNat n,t)
    match (PPair a b,t) = do
      l <- fresh
      r <- fresh
      unify t (pair l r)
      children makePair [(a,l),(b,r)]
    match (PCon p c xs,t) = at p ("in pattern " ++ c) $ do
      e <- find env p c
      case constructor e of
        Nothing -> reject (c ++ " is not a constructor")
        Just form -> do
          let n = arities form !! branch form
          unless (length xs == n) (reject (c ++ " expects " ++ show n ++ " fields"))
          args <- mapM (const fresh) xs
          target <- resolve t
          let domain = case target of
                T "NonEmpty" [a] | c == "Cons" -> list a
                _ -> target
          instantiate (scheme e) >>= unify (foldr (~>) domain args)
          children (unpack form) (zip xs args)
    children make fields = do
      results <- mapM match fields
      pure (concatMap fst results,make (map snd results))
    makePair [a,b] = PPair a b
    makePair _ = PWild
