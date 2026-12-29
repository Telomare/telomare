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
import Numeric.Natural (Natural)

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
    , version >= 1 && version <= 5
    , count > 0, fromIntegral (length rows) == min 3 (version + 1) * count -> do
        functions <- decodeFunctions version (fromIntegral count) 0 0 rows
        case functions of
          f:fs | sum (map (BS.length . elfText) functions) <= fromIntegral (maxBound :: Int32) ->
            Right (f :| fs)
          _ -> Left "invalid native module size"
  _ -> Left "expected a native x86-64 reply from BuildMain"
  where
    decodeFunctions :: Natural -> Int -> Int -> Int -> [Val] -> Either String [ElfInput]
    decodeFunctions _ _ _ _ [] = Right []
    decodeFunctions version count index base (body:links:rest)
      | N 0:N 0:N 11:N slots:chunks <- fromListV body
      , N 0:N 0:N 12:fixups <- fromListV links
      , slots > 0, slots <= fromIntegral (maxBound :: Int32) = do
          text <- BS.pack . concat <$> traverse unpack chunks
          unless (fromIntegral (BS.length text) >= slots) (Left "invalid native frame size")
          let n = fromIntegral slots
              -- Calls only go to later routines, which bounds the native stack.
              target i | i > index && i < count = Right (prefix ++ "_body_" ++ show i)
              target _ = Left "invalid native call target"
          (sites,bitmap,more) <- case (version,rest) of
            (1,_) -> Right (n,prefixMaps n,rest)
            (_,row:rs) | N 0:N 0:N 13:masks <- fromListV row -> do
              let k = length masks
              unless (k <= length fixups `div` 2) (Left "too many native root maps")
              bits <- concat <$> traverse (rootMap n) masks
              Right (k,bits,rs)
            _ -> Left "invalid native root maps"
          unless (base + sites <= fromIntegral (maxBound :: Int32)) (Left "too many native call sites")
          (code,relocs,first) <- if version >= 5
            then do
              (pieces,relocs) <- stubs target text base sites 0 fixups
              Right (BS.concat pieces,relocs,Just (fromIntegral base))
            else do
              relocs <- calls (version >= 4) text (if version >= 2 then Just sites else Nothing) 0 fixups
              Right (text,relocs,Nothing)
          let f = ElfInput prefix code relocs (fromIntegral n) (fromIntegral sites) bitmap first
          (f:) <$> decodeFunctions version count (index+1) (base + sites) more
    decodeFunctions _ _ _ _ _ = Left "invalid native function rows"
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

-- Version 5 calls stubs that return a value in RAX, and other routines
-- directly. Either way the site is an immediate just before CALL rel32, in
-- MOV ESI or in the PUSH that completes a call record. Renumber it for the
-- whole module. Only the meter and the refusal have no site.
stubs :: (Int -> Either String String) -> BS.ByteString -> Int -> Int -> Int -> [Val]
      -> Either String ([BS.ByteString],[Reloc])
stubs _ text _ _ from [] = Right ([BS.drop from text],[])
stubs target text base sites from (N pos:N sym:rest)
  | pos > fromIntegral from, pos + 4 <= fromIntegral (BS.length text)
  , let offset = fromIntegral pos
  , BS.take 5 (BS.drop (offset-1) text) == BS.pack [232,0,0,0,0] = do
      name <- if sym > 16 then target (fromIntegral (sym-16)) else maybe (Left "invalid native helper") Right (lookup sym names)
      (keep,site) <- if sym >= 12 && sym < 16 then Right (offset,BS.empty) else do
        let site = BS.foldr (\b a -> fromIntegral b + 256*a) 0 (BS.take 4 (BS.drop (offset-5) text))
            opcode = if sym > 16 then 104 else 190
        unless (offset-6 >= from && BS.index text (offset-6) == opcode && site < sites)
          (Left "invalid native root map index")
        Right (offset-5,BS.pack [fromIntegral (shiftR (base+site) i) | i <- [0,8,16,24]])
      (pieces,relocs) <- stubs target text base sites (if BS.null site then offset else offset-1) rest
      Right (BS.take (keep-from) (BS.drop from text) : site : pieces
            ,Reloc (fromIntegral pos) name (-4) : relocs)
  where names = [ (i,"nl_x64_" ++ n) | (i,n) <-
          [ (0,"tail"),(1,"cons"),(2,"prim1"),(4,"prim2"),(5,"nodes"),(7,"claim"),(8,"cells")
          , (9,"state_cells"),(10,"record_reserve"),(12,"meter"),(13,"exhausted") ] ]
stubs _ _ _ _ _ _ = Left "invalid native call relocation"
