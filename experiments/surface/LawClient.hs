-- Client reasoning using the public interface and certified facts alone.
module LawClient (Outcome(..), checkClaims) where

import Control.Monad (forM, replicateM, unless, when)
import Data.Bifunctor (first)
import Data.List (intercalate, nub, sort)
import Data.Maybe (listToMaybe, mapMaybe)
import Families (Env, Source, bool, expr)
import PublicLaw (Law, Verified, equation, facts)
import Sealing (client, enter)
import Surface.Syntax
import Unify

-- Bound names in the goal are rigid. Only a rule's own variables can
-- match expressions. Source positions do not affect term equality.
data Term = Name String | Bound String | App Term Term | Tuple Term Term
          | Branch Term Term Term | And [Term] deriving (Eq,Ord)
type Rule = (Term,Term)
type Subst = [(String,Term)]

yes, no :: Term
yes = Name "True"
no = Name "False"

term :: Bool -> [String] -> Expr -> Either String Term
term inLaw scope = go
  where
    go (EVar _ x) = pure (if elem x scope then Bound x else Name x)
    go (EApp f x) = App <$> go f <*> go x
    go (EPair x y) = Tuple <$> go x <*> go y
    -- Only the law parser guarantees that the zero arm denotes False.
    go (EIf _ a b (ENat 0)) | inLaw = And <$> mapM go [a,b]
    go (EIf _ a b c) = Branch <$> go a <*> go b <*> go c
    go _ = Left "unsupported proof expression"

spine :: Term -> (Term,[Term])
spine t = collect t []
  where
    collect (App f x) xs = collect f (x:xs)
    collect f xs = (f,xs)

substitute :: Subst -> Term -> Term
substitute s = go
  where
    go v@(Bound x) = maybe v id (lookup x s)
    go (App f a) = App (go f) (go a)
    go (Tuple a b) = Tuple (go a) (go b)
    go (Branch c x y) = Branch (go c) (go x) (go y)
    go (And xs) = And (map go xs)
    go t = t

rewrite :: Term -> Rule -> Maybe Term
rewrite actual (patternTerm,rhs) = flip substitute rhs <$> match [] patternTerm actual
  where
    match s (Bound x) t = case lookup x s of
      Nothing -> Just ((x,t):s)
      Just old | old == t -> Just s
      _ -> Nothing
    match s (App f x) (App g y) = match s f g >>= \s' -> match s' x y
    match s (Name x) (Name y) | x == y = Just s
    match _ _ _ = Nothing

-- Orient only observer equations. The right side can call the supplied
-- predicate on bound fields. It cannot introduce more observer calls.
observer :: Law -> Either String Rule
observer law = do
  let (p,vars,l,r) = equation law
      invalid = Left (show p ++ "  expected a public observation equation")
  lhs <- term True vars l
  rhs <- term True vars r
  case (vars,spine lhs) of
    (op:fields,(Name _,Bound f:args)) | op == f && not (null args) -> do
      let payload t = case spine t of
            (Name _,xs) | all (flip elem (map Bound fields)) xs -> Right xs
            _ -> invalid
          allowed (And xs) = all allowed xs
          allowed t | elem t [yes,no] = True
                    | otherwise = case spine t of
                        (Bound g,xs) -> g == op && all (flip elem (map Bound fields)) xs
                        _ -> False
      bound <- concat <$> mapM payload args
      unless (all (flip elem bound . Bound) fields && allowed rhs) invalid
    _ -> invalid
  pure (lhs,rhs)

-- Helpers are already typechecked in definition order by the client
-- checker. They can abbreviate partial applications as well as calls.
helper :: [String] -> Def -> Either String Rule
helper public def = case defClauses def of
  [Clause _ pats body] -> do
    let name = defName def
        vars = [x | PVar _ x <- pats]
    when (elem name public || length (nub vars) /= length pats) $
      Left "shadowed operation or unsupported client pattern"
    rhs <- term False vars body
    pure (foldl App (Name name) (map Bound vars),rhs)
  _ -> Left "expected one client equation"

-- Only normalize proof terms. Reordering or dropping calls here makes
-- no change to generated code or resource accounting.
normal :: [Rule] -> Term -> Term
normal rules = go
  where
    go (Branch c x y) = case go c of
      t | t == yes -> go x
        | t == no -> go y
        | otherwise -> Branch t (go x) (go y)
    go (And xs) =
      let flatten (And ys) = ys
          flatten v = [v]
          terms = concatMap (flatten . go) xs
      in if elem no terms then no else case sort (nub (filter (/= yes) terms)) of
        [] -> yes
        [v] -> v
        vs -> And vs
    go (App f a) = reduce (App (go f) (go a))
    go (Tuple a b) = Tuple (go a) (go b)
    go t = reduce t
    reduce t = maybe t go (listToMaybe (mapMaybe (rewrite t) rules))

-- Infer the universally bound arguments of a client claim. An operation
-- application on an unknown edit never refines it to a particular case.
arguments :: Env -> Law -> Either String [String]
arguments env law = run $ do
  let (_,vars,l,r) = equation law
  when (any (flip elem (map fst env)) vars) (reject "claim shadows a binding")
  types <- replicateM (length vars) fresh
  let scope = zip vars (map pure types) ++ env
  expr nat scope l >>= unify bool
  expr nat scope r >>= unify bool
  resolved <- mapM resolve types
  pure [x | (x,Bin "app" (Rigid 0) _) <- zip vars resolved]

data Outcome = Proved Int | Open String deriving (Eq,Show)

display :: Term -> String
display (Name x) = x
display (Bound x) = x
display (Tuple a b) = "(" ++ display a ++ ", " ++ display b ++ ")"
display (App f x) = display f ++ " " ++ case x of
  Name a -> a
  Bound a -> a
  _ -> "(" ++ display x ++ ")"
display (And xs) = intercalate " && " (map display xs)
display (Branch c t f) = "if " ++ display c ++ " then " ++ display t ++ " else " ++ display f

-- Try the unsplit goal first. Split each abstract input at most once.
-- Share its substitution between both sides and all occurrences.
prove :: [Rule] -> [(String,Int)] -> [String] -> Term -> Term -> Outcome
prove rules alternatives = go
  where
    go vars l r = case (vars,normal rules l,normal rules r) of
      (_,a,b) | a == b -> Proved 1
      ([],a,b) -> Open ("cannot establish " ++ display a ++ " = " ++ display b)
      _ | null alternatives -> Open ("no public coverage for " ++ unwords vars)
      (v:vs,a,b) -> split v vs a b
    split v vs l r =
      let branch (name,n) =
            let fields = [Bound (v ++ "." ++ show i) | i <- [1..n]]
                subst = substitute [(v,foldl App (Name name) fields)]
            in case go vs (subst l) (subst r) of
              Open why -> Open ("when " ++ v ++ " = " ++ display (subst (Bound v)) ++ ", " ++ why)
              success -> success
          combine (Proved a) (Proved b) = Proved (a+b)
          combine (Proved _) failure = failure
          combine failure _ = failure
      in foldr (combine . branch) (Proved 0) alternatives

checkClaims :: String -> Verified -> Source -> [Law] -> Either String [Outcome]
checkClaims owner verified src claims = do
  let (api,laws,alternatives) = facts verified
      identity = Rigid 0
      exported = enter identity api ++ [("True",pure bool),("False",pure bool)]
  (m,locals) <- client [] owner api identity src
  observers <- mapM observer laws
  helpers <- mapM (helper (map fst exported)) (modDefs m)
  let env = locals ++ exported
  forM claims $ \claim -> do
    let (p,vars,l,r) = equation claim
    first ((show p ++ "  ") ++) $ do
      edits <- arguments env claim
      prove (helpers ++ observers) alternatives edits <$> term True vars l <*> term True vars r
