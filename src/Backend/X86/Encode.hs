-- | Direct x86-64 machine code encoder and Intel-syntax formatter.
module Backend.X86.Encode
  ( Reg(..), Mem(..), CC(..), Label(..), Inst(..)
  , Reloc(..), Encoded(..)
  , encode, formatInsts, formatScoped
  ) where

import Data.Bits
import qualified Data.ByteString as BS
import qualified Data.ByteString.Builder as B
import qualified Data.ByteString.Lazy as BL
import Data.Int (Int32)
import qualified Data.IntMap.Strict as IM
import Data.List (intercalate)
import Data.Word (Word8, Word32, Word64)

data Reg
  = RAX | RCX | RDX | RBX | RSP | RBP | RSI | RDI
  | R8  | R9  | R10 | R11 | R12 | R13 | R14 | R15
  deriving (Eq, Ord, Enum, Bounded, Show)

data Mem
  = MBase !Reg !Int32
  | MIndex !Reg !Reg !Word8 !Int32
  deriving (Eq, Ord, Show)

data CC
  = CCO | CCNO | CCB | CCAE | CCE | CCNE | CCBE | CCA
  | CCS | CCNS | CCL | CCGE | CCLE | CCG
  deriving (Eq, Ord, Show)

newtype Label = Label { labelId :: Int }
  deriving (Eq, Ord, Show)

data Inst
  = LabelDef !Label
  | Comment !String
  | Push !Reg
  | Pop !Reg
  | Ret
  | MovRR !Reg !Reg
  | MovImm64 !Reg !Word64
  | Load64 !Reg !Mem
  | Store64 !Mem !Reg
  | Load32Z !Reg !Mem
  | Load32S !Reg !Mem
  | Store32 !Mem !Reg
  | IncMem32 !Mem
  | Lea !Reg !Mem
  | AddRR !Reg !Reg
  | SubRR !Reg !Reg
  | AddRI !Reg !Int32
  | SubRI !Reg !Int32
  | IncR !Reg
  | DecR !Reg
  | OrRR !Reg !Reg
  | AndRR !Reg !Reg
  | XorRR !Reg !Reg
  | XorRR32 !Reg !Reg
  | ShrRI !Reg !Word8
  | ShlRI !Reg !Word8
  | BtRI !Reg !Word8
  | BtsRI !Reg !Word8
  | BtrRI !Reg !Word8
  | TestRR !Reg !Reg
  | TestRR32 !Reg !Reg
  | CmpRR !Reg !Reg
  | CmpRR32 !Reg !Reg
  | CmpRI !Reg !Int32
  | CmpRI32 !Reg !Int32
  | MulR !Reg
  | DivR !Reg
  | Cmov !CC !Reg !Reg
  | Cmov32 !CC !Reg !Reg
  | SetCCAl !CC
  | Jmp !Label
  | Jcc !CC !Label
  | CallExt !String
  deriving (Eq, Show)

data Reloc = Reloc
  { relOffset :: !Word64
  , relSymbol :: !String
  , relAddend :: !Int32
  } deriving (Eq, Show)

data Encoded = Encoded
  { encBytes  :: !BS.ByteString
  , encRelocs :: ![Reloc]
  } deriving (Eq, Show)

regCode :: Reg -> Word8
regCode = fromIntegral . fromEnum

regLo :: Reg -> Word8
regLo r = regCode r .&. 7

regHi :: Reg -> Bool
regHi r = regCode r >= 8

ccCode :: CC -> Word8
ccCode cc = case cc of
  CCO  -> 0x0
  CCNO -> 0x1
  CCB  -> 0x2
  CCAE -> 0x3
  CCE  -> 0x4
  CCNE -> 0x5
  CCBE -> 0x6
  CCA  -> 0x7
  CCS  -> 0x8
  CCNS -> 0x9
  CCL  -> 0xC
  CCGE -> 0xD
  CCLE -> 0xE
  CCG  -> 0xF

rexByte :: Bool -> Bool -> Bool -> Bool -> Word8
rexByte w r x b =
  0x40
  .|. (if w then 8 else 0)
  .|. (if r then 4 else 0)
  .|. (if x then 2 else 0)
  .|. (if b then 1 else 0)

optRex :: Bool -> Bool -> Bool -> Bool -> [Word8]
optRex w r x b
  | w || r || x || b = [rexByte w r x b]
  | otherwise        = []

modrm :: Word8 -> Word8 -> Word8 -> Word8
modrm m reg rm = (m `shiftL` 6) .|. ((reg .&. 7) `shiftL` 3) .|. (rm .&. 7)

sib :: Word8 -> Word8 -> Word8 -> Word8
sib s idx base = (s `shiftL` 6) .|. ((idx .&. 7) `shiftL` 3) .|. (base .&. 7)

le32 :: Int32 -> [Word8]
le32 v =
  let w = fromIntegral v :: Word32
  in [ fromIntegral w
     , fromIntegral (w `shiftR` 8)
     , fromIntegral (w `shiftR` 16)
     , fromIntegral (w `shiftR` 24)
     ]

le32w :: Word32 -> [Word8]
le32w w =
  [ fromIntegral w
  , fromIntegral (w `shiftR` 8)
  , fromIntegral (w `shiftR` 16)
  , fromIntegral (w `shiftR` 24)
  ]

le64 :: Word64 -> [Word8]
le64 w =
  [ fromIntegral w
  , fromIntegral (w `shiftR` 8)
  , fromIntegral (w `shiftR` 16)
  , fromIntegral (w `shiftR` 24)
  , fromIntegral (w `shiftR` 32)
  , fromIntegral (w `shiftR` 40)
  , fromIntegral (w `shiftR` 48)
  , fromIntegral (w `shiftR` 56)
  ]

isImm8 :: Int32 -> Bool
isImm8 v = v >= -128 && v <= 127

scaleCode :: Word8 -> Word8
scaleCode 1 = 0
scaleCode 2 = 1
scaleCode 4 = 2
scaleCode 8 = 3
scaleCode s = error ("invalid x86-64 SIB scale: " ++ show s)

-- Returns (rexX, rexB, modrm+sib+disp bytes).
encodeMem :: Word8 -> Mem -> (Bool, Bool, [Word8])
encodeMem regField (MBase base disp) =
  let bLo = regLo base
      bHi = regHi base
      (m, dispBs)
        | disp == 0 && bLo /= 5 = (0, [])
        | isImm8 disp           = (1, [fromIntegral disp])
        | otherwise             = (2, le32 disp)
      bs = if bLo == 4
             then modrm m regField 4 : sib 0 4 4 : dispBs
             else modrm m regField bLo : dispBs
  in (False, bHi, bs)
encodeMem regField (MIndex base idx sc disp)
  | idx == RSP = error "RSP cannot be used as an x86-64 SIB index register"
  | otherwise =
      let bLo = regLo base
          bHi = regHi base
          iLo = regLo idx
          iHi = regHi idx
          (m, dispBs)
            | disp == 0 && bLo /= 5 = (0, [])
            | isImm8 disp           = (1, [fromIntegral disp])
            | otherwise             = (2, le32 disp)
          bs = modrm m regField 4 : sib (scaleCode sc) iLo bLo : dispBs
      in (iHi, bHi, bs)

encodeRegMem :: Bool -> [Word8] -> Reg -> Mem -> [Word8]
encodeRegMem is64 opcodes reg mem =
  let (xHi, bHi, tailBs) = encodeMem (regLo reg) mem
  in optRex is64 (regHi reg) xHi bHi ++ opcodes ++ tailBs

encodeOpMem :: Bool -> [Word8] -> Word8 -> Mem -> [Word8]
encodeOpMem is64 opcodes ext mem =
  let (xHi, bHi, tailBs) = encodeMem ext mem
  in optRex is64 False xHi bHi ++ opcodes ++ tailBs

encodeAluRI :: Bool -> Word8 -> Reg -> Int32 -> [Word8]
encodeAluRI is64 ext dst imm
  | isImm8 imm = optRex is64 False False (regHi dst) ++ [0x83, modrm 3 ext (regLo dst), fromIntegral imm]
  | otherwise  = optRex is64 False False (regHi dst) ++ [0x81, modrm 3 ext (regLo dst)] ++ le32 imm

-- Pass 1: emit bytes with placeholder rel32s, collect label positions, local fixups, external relocs.
data Fixup = Fixup !Int !Int !Label -- patchOffset, nextInstOffset, targetLabel

emitOne :: Int -> Inst -> ([Word8], Maybe Fixup, Maybe Reloc)
emitOne pc inst = case inst of
  LabelDef _ -> ([], Nothing, Nothing)
  Comment _  -> ([], Nothing, Nothing)
  Push r -> (optRex False False False (regHi r) ++ [0x50 + regLo r], Nothing, Nothing)
  Pop r  -> (optRex False False False (regHi r) ++ [0x58 + regLo r], Nothing, Nothing)
  Ret    -> ([0xC3], Nothing, Nothing)
  MovRR dst src ->
    ([rexByte True (regHi src) False (regHi dst), 0x89, modrm 3 (regLo src) (regLo dst)], Nothing, Nothing)
  MovImm64 dst 0 ->
    (optRex False (regHi dst) False (regHi dst) ++ [0x31, modrm 3 (regLo dst) (regLo dst)], Nothing, Nothing)
  MovImm64 dst w
    | w <= 0xFFFFFFFF ->
        (optRex False False False (regHi dst) ++ [0xB8 + regLo dst] ++ le32w (fromIntegral w), Nothing, Nothing)
    | let i32 = fromIntegral w :: Int32
      in fromIntegral i32 == w ->
        ([rexByte True False False (regHi dst), 0xC7, modrm 3 0 (regLo dst)] ++ le32 (fromIntegral w), Nothing, Nothing)
    | otherwise ->
        ([rexByte True False False (regHi dst), 0xB8 + regLo dst] ++ le64 w, Nothing, Nothing)
  Load64 dst mem  -> (encodeRegMem True [0x8B] dst mem, Nothing, Nothing)
  Store64 mem src -> (encodeRegMem True [0x89] src mem, Nothing, Nothing)
  Load32Z dst mem -> (encodeRegMem False [0x8B] dst mem, Nothing, Nothing)
  Load32S dst mem -> (encodeRegMem True [0x63] dst mem, Nothing, Nothing)
  Store32 mem src -> (encodeRegMem False [0x89] src mem, Nothing, Nothing)
  IncMem32 mem    -> (encodeOpMem False [0xFF] 0 mem, Nothing, Nothing)
  Lea dst mem     -> (encodeRegMem True [0x8D] dst mem, Nothing, Nothing)
  AddRR dst src   -> ([rexByte True (regHi src) False (regHi dst), 0x01, modrm 3 (regLo src) (regLo dst)], Nothing, Nothing)
  SubRR dst src   -> ([rexByte True (regHi src) False (regHi dst), 0x29, modrm 3 (regLo src) (regLo dst)], Nothing, Nothing)
  AddRI dst imm   -> (encodeAluRI True 0 dst imm, Nothing, Nothing)
  SubRI dst imm   -> (encodeAluRI True 5 dst imm, Nothing, Nothing)
  IncR r          -> ([rexByte True False False (regHi r), 0xFF, modrm 3 0 (regLo r)], Nothing, Nothing)
  DecR r          -> ([rexByte True False False (regHi r), 0xFF, modrm 3 1 (regLo r)], Nothing, Nothing)
  OrRR dst src    -> ([rexByte True (regHi src) False (regHi dst), 0x09, modrm 3 (regLo src) (regLo dst)], Nothing, Nothing)
  AndRR dst src   -> ([rexByte True (regHi src) False (regHi dst), 0x21, modrm 3 (regLo src) (regLo dst)], Nothing, Nothing)
  XorRR dst src   -> ([rexByte True (regHi src) False (regHi dst), 0x31, modrm 3 (regLo src) (regLo dst)], Nothing, Nothing)
  XorRR32 dst src -> (optRex False (regHi src) False (regHi dst) ++ [0x31, modrm 3 (regLo src) (regLo dst)], Nothing, Nothing)
  ShrRI dst n     -> ([rexByte True False False (regHi dst), 0xC1, modrm 3 5 (regLo dst), n], Nothing, Nothing)
  ShlRI dst n     -> ([rexByte True False False (regHi dst), 0xC1, modrm 3 4 (regLo dst), n], Nothing, Nothing)
  BtRI r n        -> ([rexByte True False False (regHi r), 0x0F, 0xBA, modrm 3 4 (regLo r), n], Nothing, Nothing)
  BtsRI r n       -> ([rexByte True False False (regHi r), 0x0F, 0xBA, modrm 3 5 (regLo r), n], Nothing, Nothing)
  BtrRI r n       -> ([rexByte True False False (regHi r), 0x0F, 0xBA, modrm 3 6 (regLo r), n], Nothing, Nothing)
  TestRR a b      -> ([rexByte True (regHi b) False (regHi a), 0x85, modrm 3 (regLo b) (regLo a)], Nothing, Nothing)
  TestRR32 a b    -> (optRex False (regHi b) False (regHi a) ++ [0x85, modrm 3 (regLo b) (regLo a)], Nothing, Nothing)
  CmpRR a b       -> ([rexByte True (regHi b) False (regHi a), 0x39, modrm 3 (regLo b) (regLo a)], Nothing, Nothing)
  CmpRR32 a b     -> (optRex False (regHi b) False (regHi a) ++ [0x39, modrm 3 (regLo b) (regLo a)], Nothing, Nothing)
  CmpRI a imm     -> (encodeAluRI True 7 a imm, Nothing, Nothing)
  CmpRI32 a imm   -> (encodeAluRI False 7 a imm, Nothing, Nothing)
  MulR r          -> ([rexByte True False False (regHi r), 0xF7, modrm 3 4 (regLo r)], Nothing, Nothing)
  DivR r          -> ([rexByte True False False (regHi r), 0xF7, modrm 3 6 (regLo r)], Nothing, Nothing)
  Cmov cc dst src -> ([rexByte True (regHi dst) False (regHi src), 0x0F, 0x40 + ccCode cc, modrm 3 (regLo dst) (regLo src)], Nothing, Nothing)
  Cmov32 cc dst src ->
    (optRex False (regHi dst) False (regHi src) ++ [0x0F, 0x40 + ccCode cc, modrm 3 (regLo dst) (regLo src)], Nothing, Nothing)
  SetCCAl cc      -> ([0x0F, 0x90 + ccCode cc, 0xC0], Nothing, Nothing)
  Jmp lbl         -> ([0xE9, 0, 0, 0, 0], Just (Fixup (pc + 1) (pc + 5) lbl), Nothing)
  Jcc cc lbl      -> ([0x0F, 0x80 + ccCode cc, 0, 0, 0, 0], Just (Fixup (pc + 2) (pc + 6) lbl), Nothing)
  CallExt sym     -> ([0xE8, 0, 0, 0, 0], Nothing, Just (Reloc (fromIntegral (pc + 1)) sym (-4)))

encode :: [Inst] -> Encoded
encode insts =
  let step (!pc, !labels, !fixups, !relocs, !chunks) inst = case inst of
        LabelDef (Label lid) -> (pc, IM.insert lid pc labels, fixups, relocs, chunks)
        _ ->
          let (bs, mFix, mRel) = emitOne pc inst
              pc' = pc + length bs
              fixups' = maybe fixups (: fixups) mFix
              relocs' = maybe relocs (: relocs) mRel
          in (pc', labels, fixups', relocs', B.byteString (BS.pack bs) : chunks)
      (totalLen, labels, fixupsRev, relocsRev, chunksRev) =
        foldl' step (0, IM.empty, [], [], []) insts
      raw = BL.toStrict (B.toLazyByteString (mconcat (reverse chunksRev)))
      patchMap = IM.fromList
        [ (patchOff, le32 (fromIntegral (target - nextPc)))
        | Fixup patchOff nextPc (Label lid) <- fixupsRev
        , let target = case IM.lookup lid labels of
                Just t -> t
                Nothing -> error ("undefined x86-64 label: .L" ++ show lid)
        ]
      patched = BS.pack (go 0)
      go !i
        | i >= totalLen = []
        | Just bs <- IM.lookup i patchMap = bs ++ go (i + 4)
        | otherwise = BS.index raw i : go (i + 1)
  in Encoded patched (reverse relocsRev)

-- Intel-syntax formatter for debugging and --emit asm.
showReg64 :: Reg -> String
showReg64 r = case r of
  RAX -> "rax"; RCX -> "rcx"; RDX -> "rdx"; RBX -> "rbx"
  RSP -> "rsp"; RBP -> "rbp"; RSI -> "rsi"; RDI -> "rdi"
  R8  -> "r8";  R9  -> "r9";  R10 -> "r10"; R11 -> "r11"
  R12 -> "r12"; R13 -> "r13"; R14 -> "r14"; R15 -> "r15"

showReg32 :: Reg -> String
showReg32 r = case r of
  RAX -> "eax"; RCX -> "ecx"; RDX -> "edx"; RBX -> "ebx"
  RSP -> "esp"; RBP -> "ebp"; RSI -> "esi"; RDI -> "edi"
  R8  -> "r8d"; R9  -> "r9d"; R10 -> "r10d"; R11 -> "r11d"
  R12 -> "r12d"; R13 -> "r13d"; R14 -> "r14d"; R15 -> "r15d"

showMem :: Mem -> String
showMem (MBase b 0) = "[" ++ showReg64 b ++ "]"
showMem (MBase b d)
  | d > 0     = "[" ++ showReg64 b ++ " + " ++ show d ++ "]"
  | otherwise = "[" ++ showReg64 b ++ " - " ++ show (negate (fromIntegral d :: Int)) ++ "]"
showMem (MIndex b i s d) =
  let base = showReg64 b ++ " + " ++ showReg64 i ++ if s == 1 then "" else "*" ++ show s
      off  | d == 0    = ""
           | d > 0     = " + " ++ show d
           | otherwise = " - " ++ show (negate (fromIntegral d :: Int))
  in "[" ++ base ++ off ++ "]"

showCC :: CC -> String
showCC cc = case cc of
  CCO -> "o"; CCNO -> "no"; CCB -> "b"; CCAE -> "ae"
  CCE -> "e"; CCNE -> "ne"; CCBE -> "be"; CCA -> "a"
  CCS -> "s"; CCNS -> "ns"; CCL -> "l"; CCGE -> "ge"
  CCLE -> "le"; CCG -> "g"

formatInst :: (Label -> String) -> Inst -> String
formatInst showLbl inst = case inst of
  LabelDef l       -> showLbl l ++ ":"
  Comment s        -> "  ; " ++ s
  Push r           -> "  push " ++ showReg64 r
  Pop r            -> "  pop " ++ showReg64 r
  Ret              -> "  ret"
  MovRR d s        -> "  mov " ++ showReg64 d ++ ", " ++ showReg64 s
  MovImm64 d w     -> "  mov " ++ showReg64 d ++ ", " ++ show w
  Load64 d m       -> "  mov " ++ showReg64 d ++ ", qword ptr " ++ showMem m
  Store64 m s      -> "  mov qword ptr " ++ showMem m ++ ", " ++ showReg64 s
  Load32Z d m      -> "  mov " ++ showReg32 d ++ ", dword ptr " ++ showMem m
  Load32S d m      -> "  movsxd " ++ showReg64 d ++ ", dword ptr " ++ showMem m
  Store32 m s      -> "  mov dword ptr " ++ showMem m ++ ", " ++ showReg32 s
  IncMem32 m       -> "  inc dword ptr " ++ showMem m
  Lea d m          -> "  lea " ++ showReg64 d ++ ", " ++ showMem m
  AddRR d s        -> "  add " ++ showReg64 d ++ ", " ++ showReg64 s
  SubRR d s        -> "  sub " ++ showReg64 d ++ ", " ++ showReg64 s
  AddRI d k        -> "  add " ++ showReg64 d ++ ", " ++ show k
  SubRI d k        -> "  sub " ++ showReg64 d ++ ", " ++ show k
  IncR r           -> "  inc " ++ showReg64 r
  DecR r           -> "  dec " ++ showReg64 r
  OrRR d s         -> "  or " ++ showReg64 d ++ ", " ++ showReg64 s
  AndRR d s        -> "  and " ++ showReg64 d ++ ", " ++ showReg64 s
  XorRR d s        -> "  xor " ++ showReg64 d ++ ", " ++ showReg64 s
  XorRR32 d s      -> "  xor " ++ showReg32 d ++ ", " ++ showReg32 s
  ShrRI d n        -> "  shr " ++ showReg64 d ++ ", " ++ show n
  ShlRI d n        -> "  shl " ++ showReg64 d ++ ", " ++ show n
  BtRI r n         -> "  bt " ++ showReg64 r ++ ", " ++ show n
  BtsRI r n        -> "  bts " ++ showReg64 r ++ ", " ++ show n
  BtrRI r n        -> "  btr " ++ showReg64 r ++ ", " ++ show n
  TestRR a b       -> "  test " ++ showReg64 a ++ ", " ++ showReg64 b
  TestRR32 a b     -> "  test " ++ showReg32 a ++ ", " ++ showReg32 b
  CmpRR a b        -> "  cmp " ++ showReg64 a ++ ", " ++ showReg64 b
  CmpRR32 a b      -> "  cmp " ++ showReg32 a ++ ", " ++ showReg32 b
  CmpRI a k        -> "  cmp " ++ showReg64 a ++ ", " ++ show k
  CmpRI32 a k      -> "  cmp " ++ showReg32 a ++ ", " ++ show k
  MulR r           -> "  mul " ++ showReg64 r
  DivR r           -> "  div " ++ showReg64 r
  Cmov cc d s      -> "  cmov" ++ showCC cc ++ " " ++ showReg64 d ++ ", " ++ showReg64 s
  Cmov32 cc d s    -> "  cmov" ++ showCC cc ++ " " ++ showReg32 d ++ ", " ++ showReg32 s
  SetCCAl cc       -> "  set" ++ showCC cc ++ " al"
  Jmp l            -> "  jmp " ++ showLbl l
  Jcc cc l         -> "  j" ++ showCC cc ++ " " ++ showLbl l
  CallExt sym      -> "  call " ++ sym

formatInsts :: [Inst] -> String
formatInsts = formatScoped ""

formatScoped :: String -> [Inst] -> String
formatScoped scope = intercalate "\n" . map (formatInst label)
  where label (Label n) = ".L" ++ scope ++ show n
