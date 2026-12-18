-- Experiment on specialized IR. Only enrich the origin annotations of calls.
module Origins (recover) where

import Control.Applicative ((<|>))
import qualified Data.Map.Strict as M
import qualified Data.Set as S
import Numeric.Natural (Natural)
import Surface.IR

-- A constructed pair carries facts about its fields, never an origin
-- for the pair itself. Alternatives keep the tag with its payload.
data Shape = Source Origin | Lit Natural | Pair Facts Facts | Unknown
type Facts = [Shape]
data Env = Env
  { roots :: M.Map Name Facts
  , aliases :: M.Map Name (Name, Path)
  , nonzero :: S.Set Name
  }

recover :: Inst -> Inst
recover inst = inst { instBody = fst (block initial (instBody inst)) }
  where
    initial = Env (M.fromList [(x,[Source (i,[])]) | (i,x) <- zip [0..] (instParams inst)])
                  M.empty S.empty

-- On overflow forget the entire result. Dropping individual alternatives
-- could make an ambiguous origin appear unique.
limit :: Facts -> Facts
limit xs | null (drop 32 xs) = xs
         | otherwise = [Unknown]

project :: Path -> Facts -> Facts
project [] xs = xs
project (b:bs) xs = project bs (limit (concatMap child xs))
  where
    child (Source (i,p)) = [Source (i,p ++ [b])]
    child (Pair l r) = if b then r else l
    child (Lit n) = [Lit (if b && n > 0 then n - 1 else 0)]
    child Unknown = [Unknown]

reference :: Env -> Name -> (Name,Path)
reference e x = M.findWithDefault (x,[]) x (aliases e)

facts :: Env -> Atom -> Facts
facts _ (ANat n) = [Lit n]
facts e (AVar x) = project path (M.findWithDefault [Unknown] root (roots e))
  where (root,path) = reference e x

origin :: Facts -> Maybe Origin
origin (Source o:xs) | all agrees xs = Just o
  where
    agrees (Source p) = p == o
    agrees _ = False
origin _ = Nothing

-- A match on a projected tag rules out incompatible alternatives of the
-- whole value. Source parameters and opaque results may have either shape.
assume :: Env -> Atom -> Bool -> Env
assume e (ANat _) _ = e
assume e (AVar x) yes = e
  { roots = M.adjust (filter compatible) root (roots e)
  , nonzero = if yes then S.insert x (nonzero e) else nonzero e }
  where
    (root,path) = reference e x
    compatible v = any possible (project path [v])
    possible (Lit n) = (n > 0) == yes
    possible Pair{} = yes
    possible _ = True

block :: Env -> Block -> (Block,Facts)
block start (Block ss a) = let (ss',out) = walk start ss in (Block ss' a,out)
  where
    walk e [] = ([],facts e a)
    walk e (s:rest) =
      let (e',s') = statement e s
          (more,result) = walk e' rest
      in (s':more,result)

statement :: Env -> Stmt -> (Env,Stmt)
statement e (SOblig o b) = (e,SOblig o (fst (block e b)))
statement e (SAssume b) = (e,SAssume (fst (block e b)))
statement e s@(SLet x rhs) = case rhs of
  RAtom a -> bind (facts e a) s
  RPair l r -> bind [Pair (facts e l) (facts e r)] s
  RFst a -> select False a
  RSnd a -> select True a
  RIf c t f ->
    let (t',yes) = block (assume e c True) t
        (f',no) = block (assume e c False) f
    in bind (limit (yes ++ no)) (SLet x (RIf c t' f'))
  RCall i args os fuel ->
    let keep a old = old <|> (origin (facts e a) >>= callOrigin . pure)
    in bind [Unknown] (SLet x (RCall i args (zipWith keep args os) fuel))
  RPrim{} -> bind [Unknown] s
  where
    bind fs out = (e {roots = M.insert x fs (roots e)},out)
    -- A projection at zero returns zero. Only a successful pair test
    -- licenses extending a source path.
    select b (AVar y) | S.member y (nonzero e) =
      let (base,path) = reference e y
      in (e {aliases = M.insert x (base,path ++ [b]) (aliases e)},s)
    select _ _ = bind [Unknown] s
statement e s = (e,s)
