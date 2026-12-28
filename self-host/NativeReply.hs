-- Validate the envelope of a trusted compiler's x86-64 object. The compiler
-- supplies the actual instruction bytes, local displacements and call sites.
module NativeReply (decodeNative, decodeBuild) where

import Backend.X86.ELF (ElfInput(..))
import Backend.X86.ELF (Reloc(..))
import Control.Monad (unless)
import Runtime.Value
import Data.Bits (shiftR)
import qualified Data.ByteString as BS
import Data.Int (Int32)
import Data.List.NonEmpty (NonEmpty(..))
import Data.Word (Word8)

decodeBuild :: Val -> Either String (NonEmpty ElfInput,NonEmpty ElfInput)
decodeBuild reply = case fromListV reply of
  N 0 : header : rows
    | [N 0,N 0,N 14,N count] <- fromListV header
    , count > 0 && count < fromIntegral (length rows) ->
        let (code,cost) = splitAt (fromIntegral count) rows
            decode = decodeNative "nl_main" . listV . (zeroV :)
        in (,) <$> decode code <*> decode cost
  _ -> Left "expected paired native modules from BuildMain"

decodeNative :: String -> Val -> Either String (NonEmpty ElfInput)
decodeNative prefix reply = case fromListV reply of
  N 0 : header : rows
    | [N 0,N 0,N 10,N version,N count] <- fromListV header
    , version >= 1 && version <= 4
    , count > 0, fromIntegral (length rows) == min 3 (version + 1) * count -> do
        functions <- decodeFunctions version rows
        case functions of
          f:fs | sum (map (BS.length . elfText) functions) <= fromIntegral (maxBound :: Int32) ->
            Right (f :| fs)
          _ -> Left "invalid native module size"
  _ -> Left "expected a native x86-64 reply from BuildMain"
  where
    decodeFunctions _ [] = Right []
    decodeFunctions version (body:links:rest)
      | N 0:N 0:N 11:N slots:chunks <- fromListV body
      , N 0:N 0:N 12:fixups <- fromListV links
      , slots > 0, slots <= fromIntegral (maxBound :: Int32) = do
          text <- BS.pack . concat <$> traverse unpack chunks
          unless (fromIntegral (BS.length text) >= slots) (Left "invalid native frame size")
          let n = fromIntegral slots
          (sites,bitmap,more) <- case (version,rest) of
            (1,_) -> Right (n,prefixMaps n,rest)
            (_,row:rs) | N 0:N 0:N 13:masks <- fromListV row -> do
              let k = length masks
              unless (k <= length fixups `div` 2) (Left "too many native root maps")
              bits <- concat <$> traverse (rootMap n) masks
              Right (k,bits,rs)
            _ -> Left "invalid native root maps"
          relocs <- calls (version >= 4) text (if version >= 2 then Just sites else Nothing) 0 fixups
          let f = ElfInput prefix text relocs (fromIntegral n) (fromIntegral sites) bitmap
          (f:) <$> decodeFunctions version more
    decodeFunctions _ _ = Left "invalid native function rows"
    unpack (N n) | n < 2^(57::Int) = digits n
    unpack _ = Left "invalid machine code word"
    digits 1 = Right []
    digits n | n >= 256 = (fromIntegral n :) <$> digits (n `div` 256)
             | otherwise = Left "invalid machine code word"

-- Each bit names one physical slot. The C runtime reads low bytes first.
rootMap :: Int -> Val -> Either String [Word8]
rootMap slots (N mask)
  | shiftR mask slots == 0 =
      Right [fromIntegral (shiftR mask i) | i <- [0,8..slots-1]]
rootMap _ _ = Left "native root map outside frame"

-- Version 1 compilers used the prefix length as the site number.
prefixMaps :: Int -> [Word8]
prefixMaps n =
  [ fromIntegral (2 ^ max 0 (min 8 (d - 8*j)) - 1 :: Int)
  | d <- [0..n-1], j <- [0..(n-1) `div` 8] ]

-- Version 4 records forks inline and only calls to join a task. Older code
-- announces each fork. Its helpers decline them all, so it runs serially.
calls :: Bool -> BS.ByteString -> Maybe Int -> Int -> [Val] -> Either String [Reloc]
calls _ _ _ _ [] = Right []
calls inline text sites prev (N pos:N sym:rest)
  | pos > fromIntegral prev, pos + 4 <= fromIntegral (BS.length text)
  , let offset = fromIntegral pos
  , BS.take 5 (BS.drop (offset-1) text) == BS.pack [232,0,0,0,0] = do
      -- Versions 2 and up place MOV ESI,site immediately before CALL rel32.
      case sites of
        Nothing -> pure ()
        Just n -> do
          let site = BS.foldr (\b a -> fromIntegral b + 256*a) 0
                       (BS.take 4 (BS.drop (offset-5) text))
          unless (offset >= 6 && BS.index text (offset-6) == 190 && site < n)
            (Left "invalid native root map index")
      name <- case sym of
        0 -> Right "nl_x86_tail"
        1 -> Right "nl_x86_cons"
        2 -> Right "nl_x86_prim1"
        3 -> Right "nl_x86_call"
        4 -> Right "nl_x86_prim2"
        5 -> Right "nl_x86_nodes"
        6 | Just _ <- sites, not inline -> Right "nl_x86_offer"
        7 | Just _ <- sites -> Right (if inline then "nl_x86_claim" else "nl_x86_join")
        8 | Just _ <- sites -> Right "nl_x86_cells"
        9 | Just _ <- sites -> Right "nl_x86_state_cells"
        10 | Just _ <- sites -> Right "nl_x86_record_reserve"
        _ -> Left "invalid native helper"
      (Reloc (fromIntegral pos) name (-4) :) <$> calls inline text sites (offset+4) rest
calls _ _ _ _ _ = Left "invalid native call relocation"
