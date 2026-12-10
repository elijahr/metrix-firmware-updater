## Pre-flight validation BEFORE any BLE or USB write (design §4.1).
## Verifies exact sizes, STM32 Cortex-M4F vector table + bootloader SHA-256
## trailer (0x2FFFC / 0x2A000), Assay vs Chip config slot layout, and 0xE9 magic.
import std/strutils
import "./errors"
import "./constants"

type
  PayloadKind* = enum
    pkStm32App, pkStm32Config, pkStm32AssayConfig, pkStm32ChipConfig, pkEsp32App
  Payload* = object
    kind*: PayloadKind
    bytes*: seq[byte]
    size*: int

const
  Sha256K: array[64, uint32] = [
    0x428a2f98'u32, 0x71374491'u32, 0xb5c0fbcf'u32, 0xe9b5dba5'u32,
    0x3956c25b'u32, 0x59f111f1'u32, 0x923f82a4'u32, 0xab1c5ed5'u32,
    0xd807aa98'u32, 0x12835b01'u32, 0x243185be'u32, 0x550c7dc3'u32,
    0x72be5d74'u32, 0x80deb1fe'u32, 0x9bdc06a7'u32, 0xc19bf174'u32,
    0xe49b69c1'u32, 0xefbe4786'u32, 0x0fc19dc6'u32, 0x240ca1cc'u32,
    0x2de92c6f'u32, 0x4a7484aa'u32, 0x5cb0a9dc'u32, 0x76f988da'u32,
    0x983e5152'u32, 0xa831c66d'u32, 0xb00327c8'u32, 0xbf597fc7'u32,
    0xc6e00bf3'u32, 0xd5a79147'u32, 0x06ca6351'u32, 0x14292967'u32,
    0x27b70a85'u32, 0x2e1b2138'u32, 0x4d2c6dfc'u32, 0x53380d13'u32,
    0x650a7354'u32, 0x766a0abb'u32, 0x81c2c92e'u32, 0x92722c85'u32,
    0xa2bfe8a1'u32, 0xa81a664b'u32, 0xc24b8b70'u32, 0xc76c51a3'u32,
    0xd192e819'u32, 0xd6990624'u32, 0xf40e3585'u32, 0x106aa070'u32,
    0x19a4c116'u32, 0x1e376c08'u32, 0x2748774c'u32, 0x34b0bcb5'u32,
    0x391c0cb3'u32, 0x4ed8aa4a'u32, 0x5b9cca4f'u32, 0x682e6ff3'u32,
    0x748f82ee'u32, 0x78a5636f'u32, 0x84c87814'u32, 0x8cc70208'u32,
    0x90befffa'u32, 0xa4506ceb'u32, 0xbef9a3f7'u32, 0xc67178f2'u32
  ]

proc rotr32(x: uint32; n: int): uint32 {.inline.} =
  ((x shr n) or (x shl (32 - n))) and 0xFFFF_FFFF'u32

proc add32(a, b: uint32): uint32 {.inline.} =
  ## Explicit 32-bit wrap-around addition safe on both C and JS backends.
  uint32((uint64(a) + uint64(b)) and 0xFFFF_FFFF'u64)

proc sha256*(data: openArray[byte]): array[32, byte] =
  ## Pure-Nim FIPS 180-4 SHA-256 (cross-compiles to C and JS).
  var h: array[8, uint32] = [
    0x6a09e667'u32, 0xbb67ae85'u32, 0x3c6ef372'u32, 0xa54ff53a'u32,
    0x510e527f'u32, 0x9b05688c'u32, 0x1f83d9ab'u32, 0x5be0cd19'u32
  ]
  let msgLen = data.len
  let bitLen = uint64(msgLen) * 8'u64
  let rem = (msgLen + 1) mod 64
  let padZeros = if rem <= 56: 56 - rem else: 64 + 56 - rem
  let totalLen = msgLen + 1 + padZeros + 8

  var w: array[64, uint32]
  var blockBuf: array[64, byte]
  var pos = 0
  while pos < totalLen:
    for i in 0 ..< 64:
      let idx = pos + i
      if idx < msgLen:
        blockBuf[i] = data[idx]
      elif idx == msgLen:
        blockBuf[i] = 0x80'u8
      elif idx >= totalLen - 8:
        let shift = (totalLen - 1 - idx) * 8
        blockBuf[i] = byte((bitLen shr shift) and 0xFF'u64)
      else:
        blockBuf[i] = 0'u8

    for i in 0 ..< 16:
      let j = i * 4
      w[i] = (uint32(blockBuf[j]) shl 24) or (uint32(blockBuf[j + 1]) shl 16) or
             (uint32(blockBuf[j + 2]) shl 8) or uint32(blockBuf[j + 3])
    for i in 16 ..< 64:
      let s0 = rotr32(w[i - 15], 7) xor rotr32(w[i - 15], 18) xor (w[i - 15] shr 3)
      let s1 = rotr32(w[i - 2], 17) xor rotr32(w[i - 2], 19) xor (w[i - 2] shr 10)
      w[i] = add32(add32(w[i - 16], s0), add32(w[i - 7], s1))

    var a = h[0]; var b = h[1]; var c = h[2]; var d = h[3]
    var e = h[4]; var f = h[5]; var g = h[6]; var hv = h[7]
    for i in 0 ..< 64:
      let s1 = rotr32(e, 6) xor rotr32(e, 11) xor rotr32(e, 25)
      let ch = (e and f) xor ((not e) and g)
      let temp1 = add32(add32(add32(hv, s1), add32(ch, Sha256K[i])), w[i])
      let s0 = rotr32(a, 2) xor rotr32(a, 13) xor rotr32(a, 22)
      let maj = (a and b) xor (a and c) xor (b and c)
      let temp2 = add32(s0, maj)
      hv = g; g = f; f = e; e = add32(d, temp1)
      d = c; c = b; b = a; a = add32(temp1, temp2)

    h[0] = add32(h[0], a); h[1] = add32(h[1], b)
    h[2] = add32(h[2], c); h[3] = add32(h[3], d)
    h[4] = add32(h[4], e); h[5] = add32(h[5], f)
    h[6] = add32(h[6], g); h[7] = add32(h[7], hv)
    pos += 64

  for i in 0 ..< 8:
    result[i * 4] = byte((h[i] shr 24) and 0xFF'u32)
    result[i * 4 + 1] = byte((h[i] shr 16) and 0xFF'u32)
    result[i * 4 + 2] = byte((h[i] shr 8) and 0xFF'u32)
    result[i * 4 + 3] = byte(h[i] and 0xFF'u32)

proc readU32LE*(bytes: openArray[byte]; offset: int): uint32 =
  uint32(bytes[offset]) or
    (uint32(bytes[offset + 1]) shl 8) or
    (uint32(bytes[offset + 2]) shl 16) or
    (uint32(bytes[offset + 3]) shl 24)

proc isAllZeroOrFF(bytes: openArray[byte]): bool =
  let headEnd = min(64, bytes.len)
  for i in 0 ..< headEnd:
    if bytes[i] != 0x00'u8 and bytes[i] != 0xFF'u8:
      return false
  let tailStart = max(0, bytes.len - 4)
  for i in tailStart ..< bytes.len:
    if bytes[i] != 0x00'u8 and bytes[i] != 0xFF'u8:
      return false
  return true

proc validatePayload*(kind: PayloadKind; bytes: seq[byte]): Payload =
  case kind
  of pkStm32App:
    if bytes.len != Stm32AppSize:
      raise newException(PayloadError,
        "stm32-app must be exactly " & $Stm32AppSize & " bytes, got " & $bytes.len)
    if not isAllZeroOrFF(bytes):
      let sp = readU32LE(bytes, 0)
      let resetVec = readU32LE(bytes, 4)
      if sp < 0x2000_0000'u32 or sp > 0x2004_0000'u32:
        raise newException(PayloadError,
          "stm32-app invalid initial stack pointer 0x" & toHex(sp, 8))
      if resetVec < 0x0801_0001'u32 or resetVec > 0x0803_FFFF'u32 or (resetVec and 1'u32) != 1'u32:
        raise newException(PayloadError,
          "stm32-app invalid Cortex-M4 Thumb Reset_Handler vector 0x" & toHex(resetVec, 8))
      let codeLen = readU32LE(bytes, 0x2FFFC)
      if codeLen < 0x1000'u32 or codeLen > 0x2FF00'u32 or (codeLen and 3'u32) != 0'u32:
        raise newException(PayloadError,
          "stm32-app invalid bootloader length trailer at 0x2FFFC: 0x" & toHex(codeLen, 8))
      let clen = int(codeLen)
      let digest = sha256(bytes.toOpenArray(0, clen - 1))
      for i in 0 ..< 32:
        if digest[i] != bytes[clen + i]:
          raise newException(PayloadError,
            "stm32-app SHA-256 trailer mismatch at offset 0x" & toHex(uint32(clen), 5))
  of pkStm32Config:
    if bytes.len != Stm32ConfigSize:
      raise newException(PayloadError,
        "stm32-config must be exactly " & $Stm32ConfigSize & " bytes, got " & $bytes.len)
  of pkStm32AssayConfig:
    if bytes.len != Stm32ConfigSize:
      raise newException(PayloadError,
        "stm32-assay-config must be exactly " & $Stm32ConfigSize & " bytes, got " & $bytes.len)
    if (bytes[0] != 0'u8 or bytes[0x700] != 0'u8) and
       not (bytes[0] == 0xFF'u8 and bytes[0x700] == 0xFF'u8):
      if bytes[0] == 0'u8 and bytes[0x700] in 0x21'u8 .. 0x7E'u8:
        raise newException(PayloadError,
          "Selected file is a Chip Selection Config (CMD01), not an Assay Manager Config (CMD02)")
      if not (bytes[0] in 0x21'u8 .. 0x7E'u8) or not (bytes[0x40] in 1'u8 .. 16'u8):
        raise newException(PayloadError,
          "Invalid Assay Manager Config structure (expected ASCII name at 0x00 and stage_cnt 1..16 at 0x40)")
  of pkStm32ChipConfig:
    if bytes.len != Stm32ConfigSize:
      raise newException(PayloadError,
        "stm32-chip-config must be exactly " & $Stm32ConfigSize & " bytes, got " & $bytes.len)
    if (bytes[0] != 0'u8 or bytes[0x700] != 0'u8) and
       not (bytes[0] == 0xFF'u8 and bytes[0x700] == 0xFF'u8):
      if bytes[0] in 0x21'u8 .. 0x7E'u8 and bytes[0x40] in 1'u8 .. 16'u8:
        raise newException(PayloadError,
          "Selected file is an Assay Manager Config (CMD02), not a Chip Selection Config (CMD01)")
      if bytes[0] != 0'u8 or not (bytes[0x700] in 0x21'u8 .. 0x7E'u8):
        raise newException(PayloadError,
          "Invalid Chip Selection Config structure (expected 0x00 at slot 0 and ASCII version at 0x700)")
  of pkEsp32App:
    if bytes.len == 0:
      raise newException(PayloadError, "esp32-app is empty")
    if bytes[0] != EspMagic:
      raise newException(PayloadError,
        "esp32-app first byte must be 0xE9, got 0x" & toHex(bytes[0], 2))
  result = Payload(kind: kind, bytes: bytes, size: bytes.len)
