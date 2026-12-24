{-# LANGUAGE DeriveAnyClass #-}
-- | First-order intermediate form: what is left of a surface program after
-- specialization (item 10) and match compilation. Function values are gone;
-- recursive functions survive as instances that call each other.
module Surface.IR
  ( Name, Path, Origin, CallOrigin (..), callOrigin
  , Atom (..), Rhs (..), Stmt (..), Block (..), Oblig (..)
  , Inst (..), Program (..)
  , erase, eraseProgram, computation, dce
  , blockCalls, rhsCalls, freeVarsBlock, freeVarsStmts
  , ppProgram, ppBlock
  ) where

import Data.Binary (Binary)
import GHC.Generics (Generic)
import qualified Data.IntMap as IM
import qualified Data.IntSet as IS
import Data.List.NonEmpty (NonEmpty)
import qualified Data.List.NonEmpty as NE
import qualified Data.Set as S
import Numeric.Natural (Natural)

import Runtime.Primitive (Prim, primName)
import Runtime.Location (Pos)

type Name = String

-- | A projection path: False is fst, True is snd.
type Path = [Bool]

-- | One exact projection, including the parameter itself at the empty path.
type Origin = (Int, Path)

type ChildPath = NonEmpty Bool

-- | Structural descent evidence for one argument (11.2). Every alternative
-- is a strict child path under the same parameter of the caller. The
-- argument lies there or further down its right spine. Never substitute
-- a call origin for an exact projection.
data CallOrigin = CallOrigin Int (NonEmpty ChildPath)
  deriving (Eq, Ord, Show, Generic, Binary)

-- | The caller must justify every edge before combining the alternatives.
-- Keep a canonical ordering so equivalent choices give identical evidence.
callOrigin :: [Origin] -> Maybe CallOrigin
callOrigin [] = Nothing
callOrigin os@((i,_):_) = do
  paths <- traverse child os
  CallOrigin i <$> NE.nonEmpty (S.toAscList (S.fromList paths))
  where
    child (j,p) | i == j = NE.nonEmpty p
                | otherwise = Nothing

data Atom = AVar Name | ANat Natural
  deriving (Eq, Ord, Show, Generic, Binary)

data Rhs
  = RAtom Atom
  | RPair Atom Atom
  | RFst Atom
  | RSnd Atom
  | RPrim Prim Atom Atom
  | RIf Atom Block Block                    -- ^ nonzero: first block
  | RCall Int [Atom] [Maybe CallOrigin]      -- ^ instance, arguments and their origins
  deriving (Eq, Ord, Show, Generic, Binary)

data Oblig = Oblig { obPos :: Pos, obWhat :: String }
  deriving (Eq, Ord, Show, Generic, Binary)

data Stmt
  = SLet Name Rhs
  | SUniversal Name                         -- ^ fresh input in an interface proof only
  | SOblig Oblig Block                      -- ^ the block's value must be proven nonzero (12.1)
  | SAssume Block                           -- ^ the block's value may be assumed nonzero
  | SFail Oblig                             -- ^ must be proven unreachable
  | SDecr Pos Int Int Atom Atom
    -- ^ caller, callee, callee's measure at the call, caller's measure:
    -- must strictly decrease when both are in one recursive group (11.3)
  deriving (Eq, Ord, Show, Generic, Binary)

data Block = Block [Stmt] Atom
  deriving (Eq, Ord, Show, Generic, Binary)

data Inst = Inst
  { instId :: Int
  , instName :: String
  , instPos :: Pos
  , instParams :: [Name]
  , instBody :: Block
  , instMeasure :: Maybe Block              -- ^ over the parameters
  , instIsNat :: Bool                       -- ^ the prelude's Nat predicate
  , instIsSame :: Bool                      -- ^ the prelude's structural equality
  , instContract :: Bool                    -- ^ the definition states a contract
  } deriving (Show,Generic,Binary)

data Program = Program
  { progInsts :: IM.IntMap Inst
  , progMain :: Block
    -- ^ free variables: the four parts of the boundary value (8.2)
  , progInputs :: (Name, Name, Name, Name)  -- ^ |s|, |i|, s, i
  , progStepPos :: Pos
  } deriving (Generic,Binary)

-- | Remove everything that exists only for proofs (5.2: no trace is left).
erase :: Block -> Block
erase = strip False

-- A symbolic computation still needs the binders for arbitrary callback
-- results. Each evaluation draws a fresh value, even on a recursive edge.
computation :: Block -> Block
computation = strip True

strip :: Bool -> Block -> Block
strip inputs (Block ss r) = dce (Block (concatMap stmt ss) r)
  where
    stmt s = case s of
      SLet x (RIf c a b) -> [SLet x (RIf c (er a) (er b))]
      SLet _ _ -> [s]
      SUniversal{} | inputs -> [s]
      _ -> []
    er (Block ss' r') = Block (concatMap stmt ss') r'

eraseProgram :: Program -> Program
eraseProgram p = p
  { progInsts = IM.map (\i -> i { instBody = erase (instBody i)
                                , instMeasure = Nothing }) (progInsts p)
  , progMain = erase (progMain p) }

-- | Dead code elimination. Everything is pure and total, so any unused
-- binding can go.
dce :: Block -> Block
dce b = fst (go b S.empty)
  where
    go (Block ss r) live0 =
      let (ss', live) = foldr step ([], addAtom r live0) ss
      in (Block ss' r, live)
    step s (acc, live) = case s of
      SLet x rhs
        | x `S.member` live ->
            let (rhs', live') = goRhs rhs (S.delete x live)
            in (SLet x rhs' : acc, live')
        | otherwise -> (acc, live)
      SOblig _ b -> (s : acc, S.union (freeVarsBlock b) live)
      SAssume b -> (s : acc, S.union (freeVarsBlock b) live)
      SUniversal x -> (s : acc, S.delete x live)
      SFail _ -> (s : acc, live)
      SDecr _ _ _ a b -> (s : acc, addAtom a (addAtom b live))
    goRhs rhs live = case rhs of
      RIf c a b ->
        let (a', la) = go a live
            (b', lb) = go b live
        in (RIf c a' b', addAtom c (S.union la lb))
      _ -> (rhs, foldr addAtom live (rhsAtoms rhs))
    addAtom (AVar x) s = S.insert x s
    addAtom _ s = s

rhsAtoms :: Rhs -> [Atom]
rhsAtoms rhs = case rhs of
  RAtom a -> [a]
  RPair a b -> [a, b]
  RFst a -> [a]
  RSnd a -> [a]
  RPrim _ a b -> [a, b]
  RIf c _ _ -> [c]
  RCall _ as _ -> as

freeVarsBlock :: Block -> S.Set Name
freeVarsBlock (Block ss r) = freeVarsStmts ss r

-- | Free variables of statements followed by a result atom.
freeVarsStmts :: [Stmt] -> Atom -> S.Set Name
freeVarsStmts ss r = foldr step (atomS r) ss
  where
    atomS (AVar x) = S.singleton x
    atomS _ = S.empty
    atoms = S.unions . map atomS
    step s live = case s of
      SLet x rhs -> S.union (rhsFree rhs) (S.delete x live)
      SOblig _ b -> S.union (freeVarsBlock b) live
      SAssume b -> S.union (freeVarsBlock b) live
      SUniversal x -> S.delete x live
      SFail _ -> live
      SDecr _ _ _ a b -> S.union (atoms [a, b]) live
    rhsFree rhs = case rhs of
      RIf c a b -> S.unions [atomS c, freeVarsBlock a, freeVarsBlock b]
      _ -> atoms (rhsAtoms rhs)

-- | Before erasure this includes calls used only to discharge obligations.
blockCalls :: Block -> IS.IntSet
blockCalls (Block ss _) = IS.unions (map calls ss)
  where
    calls (SLet _ rhs) = rhsCalls rhs
    calls (SOblig _ b) = blockCalls b
    calls (SAssume b) = blockCalls b
    calls _ = IS.empty

rhsCalls :: Rhs -> IS.IntSet
rhsCalls rhs = case rhs of
  RCall i _ _ -> IS.singleton i
  RIf _ a b -> IS.union (blockCalls a) (blockCalls b)
  _ -> IS.empty

-- Printing (for --dump-ir) --------------------------------------------------

ppAtom :: Atom -> String
ppAtom (AVar x) = x
ppAtom (ANat n) = show n

ppBlock :: Int -> Block -> String
ppBlock ind (Block ss r) = concatMap stmt ss ++ pad ++ "=> " ++ ppAtom r ++ "\n"
  where
    pad = replicate ind ' '
    stmt s = case s of
      SLet x (RIf c a b) ->
        pad ++ x ++ " = if " ++ ppAtom c ++ "\n" ++ ppBlock (ind + 4) a
          ++ pad ++ "  else\n" ++ ppBlock (ind + 4) b
      SLet x rhs -> pad ++ x ++ " = " ++ rhsS rhs ++ "\n"
      SOblig o b -> pad ++ "prove   -- " ++ obWhat o ++ "\n" ++ ppBlock (ind + 4) b
      SAssume b -> pad ++ "assume\n" ++ ppBlock (ind + 4) b
      SUniversal x -> pad ++ "arbitrary " ++ x ++ "\n"
      SFail o -> pad ++ "unreachable   -- " ++ obWhat o ++ "\n"
      SDecr _ _ g a b -> pad ++ "decreases " ++ ppAtom a ++ " < " ++ ppAtom b
                           ++ "   -- call to #" ++ show g ++ "\n"
    rhsS rhs = case rhs of
      RAtom a -> ppAtom a
      RPair a b -> "(" ++ ppAtom a ++ ", " ++ ppAtom b ++ ")"
      RFst a -> "fst " ++ ppAtom a
      RSnd a -> "snd " ++ ppAtom a
      RPrim p a b -> primName p ++ " " ++ ppAtom a ++ " " ++ ppAtom b
      RCall i as _ -> "#" ++ show i ++ "(" ++ commas (map ppAtom as) ++ ")"
      RIf {} -> "if"
    commas [] = ""
    commas xs = foldr1 (\a b -> a ++ ", " ++ b) xs

ppProgram :: Program -> String
ppProgram p =
  concat [ "#" ++ show (instId i) ++ " " ++ instName i ++ "(" ++ unwords (instParams i) ++ ")\n"
           ++ maybe "" (\m -> "  measure:\n" ++ ppBlock 4 m) (instMeasure i)
           ++ ppBlock 2 (instBody i) ++ "\n"
         | i <- IM.elems (progInsts p) ]
  ++ "main\n" ++ ppBlock 2 (progMain p)
