-- | First-order code: what is left of a program after specialization,
-- match compilation and erasure. Function values are gone. Recursive
-- functions survive as instances that call each other.
module Surface.IR
  ( Name, Atom (..), Rhs (..), Stmt (..), Block (..), Inst (..), Program (..)
  , blockCalls, freeVarsBlock, dce, ppProgram
  ) where

import qualified Data.IntMap as IM
import qualified Data.IntSet as IS
import qualified Data.Set as S
import Numeric.Natural (Natural)

import Runtime.Primitive (Prim, primName)
import Runtime.Location (Pos)

type Name = String

data Atom = AVar Name | ANat Natural
  deriving (Eq, Ord, Show)

data Rhs
  = RAtom Atom
  | RPair Atom Atom
  | RFst Atom
  | RSnd Atom
  | RPrim Prim Atom Atom
  | RIf Atom Block Block                    -- ^ nonzero: first block
  | RCall Int [Atom]                        -- ^ instance and arguments
  deriving (Eq, Ord, Show)

data Stmt = SLet Name Rhs
  deriving (Eq, Ord, Show)

data Block = Block [Stmt] Atom
  deriving (Eq, Ord, Show)

data Inst = Inst
  { instId :: Int
  , instName :: String
  , instPos :: Pos
  , instParams :: [Name]
  , instBody :: Block
  } deriving Show

data Program = Program
  { progInsts :: IM.IntMap Inst
  , progMain :: Block
    -- ^ free variables: the four parts of the boundary value (8.2)
  , progInputs :: (Name, Name, Name, Name)  -- ^ |s|, |i|, s, i
  , progStepPos :: Pos
  }

-- | Dead code elimination. Everything is pure and total, so any unused
-- binding can go.
dce :: Block -> Block
dce b = fst (go b S.empty)
  where
    go (Block ss r) live0 =
      let (ss', live) = foldr step ([], S.union (atomVars r) live0) ss
      in (Block ss' r, live)
    step (SLet x rhs) (acc, live)
      | x `S.member` live =
          let (rhs', live') = goRhs rhs (S.delete x live)
          in (SLet x rhs' : acc, live')
      | otherwise = (acc, live)
    goRhs rhs live = case rhs of
      RIf c a b ->
        let (a', la) = go a live
            (b', lb) = go b live
        in (RIf c a' b', S.unions [atomVars c, la, lb])
      _ -> (rhs, S.unions (live : map atomVars (rhsAtoms rhs)))

atomVars :: Atom -> S.Set Name
atomVars (AVar x) = S.singleton x
atomVars _ = S.empty

rhsAtoms :: Rhs -> [Atom]
rhsAtoms rhs = case rhs of
  RAtom a -> [a]
  RPair a b -> [a, b]
  RFst a -> [a]
  RSnd a -> [a]
  RPrim _ a b -> [a, b]
  RIf c _ _ -> [c]
  RCall _ as -> as

freeVarsBlock :: Block -> S.Set Name
freeVarsBlock (Block ss r) = foldr step (atomVars r) ss
  where
    step (SLet x rhs) live = S.union (rhsFree rhs) (S.delete x live)
    rhsFree rhs = case rhs of
      RIf c a b -> S.unions [atomVars c, freeVarsBlock a, freeVarsBlock b]
      _ -> S.unions (map atomVars (rhsAtoms rhs))

blockCalls :: Block -> IS.IntSet
blockCalls (Block ss _) = IS.unions [calls rhs | SLet _ rhs <- ss]
  where
    calls (RCall i _) = IS.singleton i
    calls (RIf _ a b) = IS.union (blockCalls a) (blockCalls b)
    calls _ = IS.empty

-- Printing (for telomare ir) ------------------------------------------------

ppAtom :: Atom -> String
ppAtom (AVar x) = x
ppAtom (ANat n) = show n

ppBlock :: Int -> Block -> String
ppBlock ind (Block ss r) = concatMap stmt ss ++ pad ++ "=> " ++ ppAtom r ++ "\n"
  where
    pad = replicate ind ' '
    stmt (SLet x (RIf c a b)) =
      pad ++ x ++ " = if " ++ ppAtom c ++ "\n" ++ ppBlock (ind + 4) a
        ++ pad ++ "  else\n" ++ ppBlock (ind + 4) b
    stmt (SLet x rhs) = pad ++ x ++ " = " ++ rhsS rhs ++ "\n"
    rhsS rhs = case rhs of
      RAtom a -> ppAtom a
      RPair a b -> "(" ++ ppAtom a ++ ", " ++ ppAtom b ++ ")"
      RFst a -> "fst " ++ ppAtom a
      RSnd a -> "snd " ++ ppAtom a
      RPrim p a b -> primName p ++ " " ++ ppAtom a ++ " " ++ ppAtom b
      RCall i as -> "#" ++ show i ++ "(" ++ commas (map ppAtom as) ++ ")"
      RIf {} -> "if"
    commas [] = ""
    commas xs = foldr1 (\a b -> a ++ ", " ++ b) xs

ppProgram :: Program -> String
ppProgram p =
  concat [ "#" ++ show (instId i) ++ " " ++ instName i ++ "(" ++ unwords (instParams i) ++ ")\n"
           ++ ppBlock 2 (instBody i) ++ "\n"
         | i <- IM.elems (progInsts p) ]
  ++ "main\n" ++ ppBlock 2 (progMain p)
