-- Experimental cost artifact. Keep the released model registry unchanged.
module ArenaReport
  ( Schema(..), fields, generate, save, load, decode
  , Model(..), fieldsFor, generateFor, saveFor, loadFor, decodeFor ) where

import qualified Backend.Arena.Graph as G
import qualified Backend.Arena.Machine as M
import Backend.Arena.Requirements (requirementsModel)
import qualified BlockPrediction as Block
import Control.Monad (when)
import Core.Build
import Core.Library
import Core.Term
import Core.Text
import Core.Value
import Data.List (isPrefixOf)
import Numeric.Natural

data Schema = Standard | Resources deriving (Eq,Show,Enum,Bounded)

data Model = Cumulative | Requirements deriving (Eq,Show)

fields :: Schema -> [String]
fields = fieldsFor Cumulative

fieldsFor :: Model -> Schema -> [String]
fieldsFor _ Standard = ["time","space"]
fieldsFor m Resources = fieldsFor m Standard ++
  ["instructions","fresh-cells","capacity-cells","bank-words"] ++ ["host-gc" | m == Cumulative]

modelName :: Model -> String
modelName Cumulative = "arena-cumulative-draft1"
modelName Requirements = requirementsModel

header :: Model -> Schema -> [String]
header m s = ["--","newlang-cost","1",modelName m,name]
  where name = case s of Standard -> "standard"; Resources -> "resources"

save :: Schema -> Term -> String
save = saveFor Cumulative

saveFor :: Model -> Schema -> Term -> String
saveFor m s term = unwords (header m s) ++ "\n" ++ printTerm "cost" term

load :: String -> Either String (Schema,Term)
load = loadFor Cumulative

loadFor :: Model -> String -> Either String (Schema,Term)
loadFor m src = case lines src of
  [] -> Left "missing arena metadata"
  h:rest -> do
    when (any (isPrefixOf ["--","newlang-cost"] . words) rest)
      (Left "duplicate cost metadata")
    case [s | s <- [minBound..maxBound], header m s == words h] of
      [s] -> (s,) <$> parseTerm (unlines rest)
      _ -> Left "unsupported arena metadata"

-- A compressed nonzero numeral is a valid internal pair.
decode :: Schema -> Val -> Either String [(String,Natural)]
decode = decodeFor Cumulative

decodeFor :: Model -> Schema -> Val -> Either String [(String,Natural)]
decodeFor m schema = go (fieldsFor m schema)
  where
    leaf name x = maybe (Left ("expected numeral for " ++ name)) (Right . (name,)) (asNat x)
    go [name] v = (:[]) <$> leaf name v
    go (name:rest) v | not (isZero v) = (:) <$> leaf name (fstV v) <*> go rest (sndV v)
    go _ _ = Left "expected report pair"

literal :: Natural -> G E
literal n | n <= 3 = pure (natE n)
literal n = do
  half <- literal (n `div` 2)
  share ((if odd n then sucE else id) (ap2 addT half half))

generate :: Schema -> Term -> Either String Term
generate = generateFor Cumulative

generateFor :: Model -> Schema -> Term -> Either String Term
generateFor model schema step = do
  let graph = G.lower G.Branch (compile True step)
  (plan,_) <- either (Left . show) Right (M.prepareScheduled graph)
  body <- Block.accounting graph
  let flat = M.flatten plan
      layout = M.layout plan
      n = fromIntegral :: Int -> Natural
      fixed = 8*(17+n (M.slots layout)+n (M.fuelSlots flat)
                          +n (M.instructionCount flat))
            + n (M.bitmapBytes layout)+n (M.indexBytes layout)
      add = ap2 addT
      floorAt x y = add x (ap2 monusT y x)
      scale k x = (\a -> ap2 mulT a x) <$> literal k
  pure $ body >>> lam (\x -> do
    let work = Fs x
        instructions = Fs (Sn x)
        freshCells = Fs (Sn (Sn x))
        capacity = Fs (Sn (Sn (Sn x)))
        wordsNeeded = Sn (Sn (Sn (Sn x)))
    case model of
      Requirements -> do
        base <- literal fixed
        heap <- scale 25 capacity
        banks <- scale 32 wordsNeeded
        let space = add base (add heap banks)
        pure $ case schema of
          Standard -> work :& space
          Resources -> work :& space :& instructions :& freshCells :& capacity :& wordsNeeded
      Cumulative -> do
        minC <- literal 65536
        minW <- literal 256
        c <- share (floorAt minC capacity)
        w <- share (floorAt minW wordsNeeded)
        base <- literal (fixed+9*65536)
        heap <- scale 49 c
        banks <- scale 52 w
        let space = add base (add heap banks)
        case schema of
          Standard -> pure (work :& space)
          Resources -> do
            gc <- scale 11 c
            pure (work :& space :& instructions :& freshCells :& capacity :& wordsNeeded
                  :& add (natE 8) gc))
