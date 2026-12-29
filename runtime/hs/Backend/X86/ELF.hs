-- | Pure Haskell ELF64 relocatable object (.o) emitter for x86-64 Linux.
module Backend.X86.ELF
  ( Reloc(..), ElfInput(..), buildElfObject, buildElfModule
  ) where

import Data.Bits
import qualified Data.ByteString as BS
import qualified Data.ByteString.Builder as B
import qualified Data.ByteString.Char8 as BS8
import qualified Data.ByteString.Lazy as BL
import Data.Int (Int32, Int64)
import Data.List (mapAccumL, nub)
import qualified Data.Map.Strict as M
import Data.Maybe (fromMaybe, isJust)
import qualified Data.Set as S
import Data.Word (Word8, Word16, Word32, Word64)

data Reloc = Reloc
  { relOffset :: !Word64
  , relSymbol :: !String
  , relAddend :: !Int32
  } deriving (Eq, Show)

data ElfInput = ElfInput
  { elfPrefix    :: !String
  , elfText      :: !BS.ByteString
  , elfRelocs    :: ![Reloc]
  , elfSlots     :: !Int32
  , elfSites     :: !Int32
  , elfBitmap    :: ![Word8]
    -- The number of its first site in the module, for code that enters
    -- through nl_x64_dispatch.
  , elfFirstSite :: !(Maybe Int32)
  } deriving (Eq, Show)

data SymEntry = SymEntry
  { symName  :: !Word32
  , symBind  :: !Word8
  , symType  :: !Word8
  , symShndx :: !Word16
  , symValue :: !Word64
  , symSize  :: !Word64
  }

data RelaEntry = RelaEntry
  { relaOffset :: !Word64
  , relaSym    :: !Word32
  , relaType   :: !Word32
  , relaAddend :: !Int64
  }

data Shdr = Shdr
  { shName      :: !Word32
  , shType      :: !Word32
  , shFlags     :: !Word64
  , shOffset    :: !Word64
  , shSize      :: !Word64
  , shLink      :: !Word32
  , shInfo      :: !Word32
  , shAddralign :: !Word64
  , shEntsize   :: !Word64
  }

-- Build a null-terminated ELF string table and lookup map.
buildStrTab :: [String] -> (BS.ByteString, M.Map String Word32)
buildStrTab names =
  let go !_ acc m [] = (BL.toStrict (B.toLazyByteString (mconcat (reverse acc))), m)
      go !off acc m (s:ss)
        | M.member s m = go off acc m ss
        | otherwise =
            let bs = BS8.pack s
                chunk = B.byteString bs <> B.word8 0
                nextOff = off + fromIntegral (BS.length bs) + 1
            in go nextOff (chunk : acc) (M.insert s off m) ss
  in go 1 [B.word8 0] (M.singleton "" 0) names

alignUp :: Int -> Int -> Int
alignUp a n
  | a <= 1    = n
  | otherwise = ((n + a - 1) `div` a) * a

padTo :: Int -> Int -> B.Builder
padTo cur target
  | target <= cur = mempty
  | otherwise     = B.byteString (BS.replicate (target - cur) 0)

putSym :: SymEntry -> B.Builder
putSym s =
  B.word32LE (symName s)
  <> B.word8 ((symBind s `shiftL` 4) .|. (symType s .&. 0xF))
  <> B.word8 0
  <> B.word16LE (symShndx s)
  <> B.word64LE (symValue s)
  <> B.word64LE (symSize s)

putRela :: RelaEntry -> B.Builder
putRela r =
  B.word64LE (relaOffset r)
  <> B.word64LE ((fromIntegral (relaSym r) `shiftL` 32) .|. fromIntegral (relaType r))
  <> B.int64LE (relaAddend r)

putShdr :: Shdr -> B.Builder
putShdr s =
  B.word32LE (shName s)
  <> B.word32LE (shType s)
  <> B.word64LE (shFlags s)
  <> B.word64LE 0 -- sh_addr
  <> B.word64LE (shOffset s)
  <> B.word64LE (shSize s)
  <> B.word32LE (shLink s)
  <> B.word32LE (shInfo s)
  <> B.word64LE (shAddralign s)
  <> B.word64LE (shEntsize s)

buildElfObject :: ElfInput -> BS.ByteString
buildElfObject inp = buildElfModule inp []

-- One object, one exported entry, one contiguous array of descriptors.
-- Body-local branches are already resolved. Rebase only the calls and the
-- pointers in each descriptor. A call can name another body.
buildElfModule :: ElfInput -> [ElfInput] -> BS.ByteString
buildElfModule inp bodies =
  let pfx = elfPrefix inp
      dispatchSym = pfx ++ "_dispatch"
      progSym = pfx ++ "_native_prog"
      bodyNames = [pfx ++ "_body_" ++ show j | j <- [1..length bodies]]
      textSize = fromIntegral . BS.length . elfText
      starts = scanl (+) (textSize inp) (map textSize bodies)
      layout (!pc,!ro) (i,f) =
        let bitmap = if null (elfBitmap f) then BS.singleton 0 else BS.pack (elfBitmap f)
            end = ro + BS.length bitmap
            table = B.byteString bitmap
            descriptor = B.int32LE (elfSlots f) <> B.int32LE (elfSites f)
                      <> B.int32LE (fromMaybe 0 (elfFirstSite f))
                      <> B.int32LE (if i == 0 then fromIntegral (length bodies) else 0)
                      <> B.word64LE 0 <> B.word64LE 0 <> B.word64LE 0
            ptr :: Word64 -> Word32 -> Int -> RelaEntry
            ptr off sym add = RelaEntry (40*i + off) sym 1 (fromIntegral add)
            pointers = ptr 16 2 ro : case elfFirstSite f of
              Nothing -> [ptr 32 1 pc]
              Just _ -> [ptr 24 1 pc, ptr 32 (symIdx M.! trampoline) 0]
            calls = [r { relOffset = relOffset r + fromIntegral pc } | r <- elfRelocs f]
        in ((pc + BS.length (elfText f), end), (table,descriptor,pointers,calls))
      functions = inp : bodies
      (_, parts) = mapAccumL layout (0,0) (zip [0..] functions)
      textBs = BS.concat (map elfText functions)
      rodataBs = BL.toStrict (B.toLazyByteString (foldMap (\(r,_,_,_) -> r) parts))
      dataRelRoBs = BL.toStrict (B.toLazyByteString (foldMap (\(_,d,_,_) -> d) parts))
      relocs = concat [rs | (_,_,_,rs) <- parts]
      trampoline = "nl_x64_dispatch"
      local = S.fromList bodyNames
      extSyms = nub ([trampoline | any (isJust . elfFirstSite) functions] ++ filter (`S.notMember` local) (map relSymbol relocs))

      -- String tables.
      (strtabBs, strOff) = buildStrTab (dispatchSym : progSym : extSyms ++ bodyNames)
      secNames =
        [ ".text", ".rela.text", ".rodata", ".data.rel.ro"
        , ".rela.data.rel.ro", ".note.GNU-stack", ".symtab", ".strtab", ".shstrtab"
        ]
      (shstrtabBs, shOff) = buildStrTab secNames

      -- Section indices:
      -- 0: NULL, 1: .text, 2: .rela.text, 3: .rodata, 4: .data.rel.ro,
      -- 5: .rela.data.rel.ro, 6: .note.GNU-stack, 7: .symtab, 8: .strtab, 9: .shstrtab
      -- The four fixed local symbols and private functions precede globals.
      firstGlobal = 4 + fromIntegral (length bodies)
      symIdx = M.fromList (zip bodyNames [4 ..] ++ zip extSyms [firstGlobal + 2 ..])
      syms =
        [ SymEntry 0 0 0 0 0 0
        , SymEntry 0 0 3 1 0 0 -- STT_SECTION .text
        , SymEntry 0 0 3 3 0 0 -- STT_SECTION .rodata
        , SymEntry 0 0 3 4 0 0 -- STT_SECTION .data.rel.ro
        ] ++
        [ SymEntry (strOff M.! name) 0 2 1 off (textSize f)
        | (name,off,f) <- zip3 bodyNames starts bodies
        ] ++
        [ SymEntry (strOff M.! dispatchSym) 1 2 1 0 (textSize inp)
        , SymEntry (strOff M.! progSym)     1 1 4 0 (fromIntegral (BS.length dataRelRoBs))
        ] ++
        [ SymEntry (strOff M.! nm) 1 0 0 0 0 | nm <- extSyms ]
      symtabBs = BL.toStrict (B.toLazyByteString (foldMap putSym syms))

      -- .rela.text: R_X86_64_PLT32 (4)
      relaText =
        [ RelaEntry (relOffset r) (symIdx M.! relSymbol r) 4 (fromIntegral (relAddend r))
        | r <- relocs
        ]
      relaTextBs = BL.toStrict (B.toLazyByteString (foldMap putRela relaText))

      -- .rela.data.rel.ro: R_X86_64_64 (1)
      relaData = concat [ps | (_,_,ps,_) <- parts]
      relaDataBs = BL.toStrict (B.toLazyByteString (foldMap putRela relaData))

      -- Layout sections sequentially after 64-byte ELF header.
      textOff      = alignUp 16 64
      relaTextOff  = alignUp 8 (textOff + BS.length textBs)
      rodataOff    = alignUp 8 (relaTextOff + BS.length relaTextBs)
      dataOff      = alignUp 8 (rodataOff + BS.length rodataBs)
      relaDataOff  = alignUp 8 (dataOff + BS.length dataRelRoBs)
      noteOff      = relaDataOff + BS.length relaDataBs
      symtabOff    = alignUp 8 noteOff
      strtabOff    = symtabOff + BS.length symtabBs
      shstrtabOff  = strtabOff + BS.length strtabBs
      shTableOff   = alignUp 8 (shstrtabOff + BS.length shstrtabBs)

      shdrs =
        [ Shdr 0 0 0 0 0 0 0 0 0
        , Shdr (shOff M.! ".text") 1 6 (fromIntegral textOff) (fromIntegral (BS.length textBs)) 0 0 16 0
        , Shdr (shOff M.! ".rela.text") 4 0x40 (fromIntegral relaTextOff) (fromIntegral (BS.length relaTextBs)) 7 1 8 24
        , Shdr (shOff M.! ".rodata") 1 2 (fromIntegral rodataOff) (fromIntegral (BS.length rodataBs)) 0 0 8 0
        , Shdr (shOff M.! ".data.rel.ro") 1 3 (fromIntegral dataOff) (fromIntegral (BS.length dataRelRoBs)) 0 0 8 0
        , Shdr (shOff M.! ".rela.data.rel.ro") 4 0x40 (fromIntegral relaDataOff) (fromIntegral (BS.length relaDataBs)) 7 4 8 24
        , Shdr (shOff M.! ".note.GNU-stack") 1 0 (fromIntegral noteOff) 0 0 0 1 0
        , Shdr (shOff M.! ".symtab") 2 0 (fromIntegral symtabOff) (fromIntegral (BS.length symtabBs)) 8 firstGlobal 8 24
        , Shdr (shOff M.! ".strtab") 3 0 (fromIntegral strtabOff) (fromIntegral (BS.length strtabBs)) 0 0 1 0
        , Shdr (shOff M.! ".shstrtab") 3 0 (fromIntegral shstrtabOff) (fromIntegral (BS.length shstrtabBs)) 0 0 1 0
        ]

      ehdr =
        B.byteString (BS.pack [0x7F, 0x45, 0x4C, 0x46, 2, 1, 1, 0, 0, 0, 0, 0, 0, 0, 0, 0])
        <> B.word16LE 1  -- ET_REL
        <> B.word16LE 62 -- EM_X86_64
        <> B.word32LE 1  -- EV_CURRENT
        <> B.word64LE 0  -- e_entry
        <> B.word64LE 0  -- e_phoff
        <> B.word64LE (fromIntegral shTableOff) -- e_shoff
        <> B.word32LE 0  -- e_flags
        <> B.word16LE 64 -- e_ehsize
        <> B.word16LE 0  -- e_phentsize
        <> B.word16LE 0  -- e_phnum
        <> B.word16LE 64 -- e_shentsize
        <> B.word16LE (fromIntegral (length shdrs)) -- e_shnum
        <> B.word16LE 9  -- e_shstrndx (.shstrtab)

      body =
        ehdr
        <> padTo 64 textOff <> B.byteString textBs
        <> padTo (textOff + BS.length textBs) relaTextOff <> B.byteString relaTextBs
        <> padTo (relaTextOff + BS.length relaTextBs) rodataOff <> B.byteString rodataBs
        <> padTo (rodataOff + BS.length rodataBs) dataOff <> B.byteString dataRelRoBs
        <> padTo (dataOff + BS.length dataRelRoBs) relaDataOff <> B.byteString relaDataBs
        <> padTo (relaDataOff + BS.length relaDataBs) noteOff
        <> padTo noteOff symtabOff <> B.byteString symtabBs
        <> B.byteString strtabBs
        <> B.byteString shstrtabBs
        <> padTo (shstrtabOff + BS.length shstrtabBs) shTableOff
        <> foldMap putShdr shdrs
  in BL.toStrict (B.toLazyByteString body)
