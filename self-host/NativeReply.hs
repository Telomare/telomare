-- Validate the envelope of a trusted compiler's x86-64 object. The compiler
-- supplies the actual instruction bytes, local displacements and call sites.
module NativeReply (decodeNative) where

import Backend.X86.ELF (ElfInput(..))
import Backend.X86.Encode (Reloc(..))
import Control.Monad (unless)
import Core.Value
import qualified Data.ByteString as BS
import Data.Int (Int32)
import Data.List.NonEmpty (NonEmpty(..))
import Data.Word (Word8)

decodeNative :: String -> Val -> Either String (NonEmpty ElfInput)
decodeNative prefix reply = case fromListV reply of
  N 0 : header : rows
    | [N 0,N 0,N 10,N 1,N count] <- fromListV header
    , count > 0, fromIntegral (length rows) == 2 * count -> do
        functions <- decodeFunctions rows
        case functions of
          f:fs | sum (map (BS.length . elfText) functions) <= fromIntegral (maxBound :: Int32) ->
            Right (f :| fs)
          _ -> Left "invalid native module size"
  _ -> Left "expected a native x86-64 reply from BuildMain"
  where
    decodeFunctions [] = Right []
    decodeFunctions (body:links:rest)
      | N 0:N 0:N 11:N slots:chunks <- fromListV body
      , N 0:N 0:N 12:fixups <- fromListV links
      , slots > 0, slots <= fromIntegral (maxBound :: Int32) = do
          text <- BS.pack . concat <$> traverse unpack chunks
          unless (fromIntegral (BS.length text) >= slots) (Left "invalid native frame size")
          relocs <- calls text 0 fixups
          let n = fromIntegral slots
              f = ElfInput prefix text relocs n n 0 (prefixMaps (fromIntegral n)) Nothing
          (f:) <$> decodeFunctions rest
    decodeFunctions _ = Left "invalid native function rows"
    unpack (N n) | n < 2^(57::Int) = digits n
    unpack _ = Left "invalid machine code word"
    digits 1 = Right []
    digits n | n >= 256 = (fromIntegral n :) <$> digits (n `div` 256)
             | otherwise = Left "invalid machine code word"

-- Site d spills the d live values below the accumulator. Fuel is an
-- ordinary value on this stack, so the separate fuel register count is zero.
prefixMaps :: Int -> [Word8]
prefixMaps n =
  [ fromIntegral (2 ^ max 0 (min 8 (d - 8*j)) - 1 :: Int)
  | d <- [0..n-1], j <- [0..(n-1) `div` 8] ]

calls :: BS.ByteString -> Int -> [Val] -> Either String [Reloc]
calls _ _ [] = Right []
calls text prev (N pos:N sym:rest)
  | pos > fromIntegral prev, pos + 4 <= fromIntegral (BS.length text)
  , let offset = fromIntegral pos
  , BS.take 5 (BS.drop (offset-1) text) == BS.pack [232,0,0,0,0] = do
      name <- case sym of
        0 -> Right "nl_x86_tail"
        1 -> Right "nl_x86_cons"
        2 -> Right "nl_x86_prim1"
        3 -> Right "nl_x86_call"
        4 -> Right "nl_x86_prim2"
        5 -> Right "nl_x86_nodes"
        _ -> Left "invalid native helper"
      (Reloc (fromIntegral pos) name (-4) :) <$> calls text (offset+4) rest
calls _ _ _ = Left "invalid native call relocation"
