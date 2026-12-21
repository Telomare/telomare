-- Validate the table and distinguish step code from a digits report.
module CoreReply (decodeStep, decodeDigits, decodeBuild) where

import Control.Monad (foldM)
import qualified Data.Map.Strict as M
import Numeric.Natural (Natural)
import Core.Term
import Core.Value

decodeStep, decodeDigits :: Val -> Either String Term
decodeStep = decodeTable 7
decodeDigits = decodeTable 8

decodeBuild :: Val -> Either String (Term,Term)
decodeBuild output = case fromListV output of
  N 0 : header : rows -> case fromListV header of
    [N 1,N 1,N 9,N program,N clock] -> do
      root <- decodeRows rows
      (,) <$> root program <*> root clock
    _ -> Left "invalid bundle header"
  _ -> Left "missing bundle header"

decodeTable :: Natural -> Val -> Either String Term
decodeTable expected output = case fromListV output of
  N 0 : header : rows -> case fromListV header of
    [N l,N c,N tag,N root] | tag == expected && l > 0 && c > 0 -> decodeRows rows >>= ($ root)
    _ -> Left "invalid Core header"
  N status : _ | status /= 0 -> Left ("compiler returned " ++ showVal output)
  _ -> Left "missing Core header"

decodeRows :: [Val] -> Either String (Natural -> Either String Term)
decodeRows rows = reference <$> foldM insert M.empty (zip [0..] rows)
  where
    reference table index = case M.lookup index table of
      Just t -> Right t
      Nothing -> Left ("invalid Core reference " ++ show index)
    insert table (i,row) = do
      let child = reference table
      term <- case fromListV row of
        [N 0,N 0,N 0] -> Right Id
        [N 0,N 0,N 1] -> Right Zero
        [N 0,N 0,N 2] -> Right Fst
        [N 0,N 0,N 3] -> Right Snd
        [N 0,N 0,N 4,N a,N b] -> Comp <$> child a <*> child b
        [N 0,N 0,N 5,N a,N b] -> Pair <$> child a <*> child b
        [N 0,N 0,N 6,N a] -> Iter <$> child a
        _ -> Left ("invalid Core row " ++ show i)
      pure (M.insert i term table)
