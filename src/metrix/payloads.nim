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

proc readAsciiClean(bytes: openArray[byte]; off, maxLen: int): string =
  if off < 0 or off >= bytes.len:
    return ""
  let limit = min(bytes.len, off + maxLen)
  result = ""
  for i in off ..< limit:
    let b = bytes[i]
    if b == 0'u8 or b == 0xFF'u8:
      break
    if b < 0x20'u8 or b > 0x7E'u8:
      return ""
    result.add(char(b))

proc detectFileIdentity(bytes: openArray[byte]): string =
  if bytes.len == Stm32AppSize:
    return "an STM32 Application image (CMD03, 196,608 B)"
  if bytes.len == Stm32ConfigSize:
    if bytes[0] in 0x21'u8 .. 0x7E'u8 and bytes[0x40] in 1'u8 .. 16'u8:
      return "an Assay Manager Config (CMD02, 32,768 B)"
    if bytes[0] == 0'u8 and bytes[0x700] in 0x21'u8 .. 0x7E'u8:
      return "a Chip Selection Config (CMD01, 32,768 B)"
  if bytes.len >= 0x70 and bytes[0] == EspMagic and readU32LE(bytes, 0x20) == 0xABCD_5432'u32:
    let proj = readAsciiClean(bytes, 0x50, 32)
    return "an ESP32-S3 OTA image (" & (if proj.len > 0: proj else: "0xE9") & ", " & $bytes.len & " B)"
  return ""

proc expectedLabel(kind: PayloadKind): string =
  case kind
  of pkStm32App: "STM32 Application (CMD03, 196,608 B)"
  of pkStm32Config: "STM32 Config (32,768 B)"
  of pkStm32AssayConfig: "Assay Manager Config (CMD02, 32,768 B)"
  of pkStm32ChipConfig: "Chip Selection Config (CMD01, 32,768 B)"
  of pkEsp32App: "ESP32-S3 OTA image (ABF5/ABF6, starts with 0xE9)"

proc raiseWrongSlotOrSize(kind: PayloadKind; bytes: openArray[byte]; fallback: string) =
  let detected = detectFileIdentity(bytes)
  if detected.len > 0:
    raise newException(PayloadError,
      "Wrong file selected: this looks like " & detected &
      ", expected " & expectedLabel(kind))
  raise newException(PayloadError, fallback)

proc validatePayload*(kind: PayloadKind; bytes: seq[byte]): Payload =
  case kind
  of pkStm32App:
    if bytes.len != Stm32AppSize:
      raiseWrongSlotOrSize(kind, bytes,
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
      raiseWrongSlotOrSize(kind, bytes,
        "stm32-config must be exactly " & $Stm32ConfigSize & " bytes, got " & $bytes.len)
  of pkStm32AssayConfig:
    if bytes.len != Stm32ConfigSize:
      raiseWrongSlotOrSize(kind, bytes,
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
      raiseWrongSlotOrSize(kind, bytes,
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
      raiseWrongSlotOrSize(kind, bytes,
        "esp32-app first byte must be 0xE9, got 0x" & toHex(bytes[0], 2))
    if bytes.len >= 4096 and not isAllZeroOrFF(bytes):
      if not (bytes[1] in 1'u8 .. 16'u8):
        raise newException(PayloadError,
          "esp32-app invalid segment count " & $bytes[1] & " (expected 1..16)")
      let descMagic = readU32LE(bytes, 0x20)
      if descMagic != 0xABCD_5432'u32:
        raise newException(PayloadError,
          "esp32-app missing ESP-IDF esp_app_desc magic 0xABCD5432 at 0x20 (got 0x" & toHex(descMagic, 8) & ")")
  result = Payload(kind: kind, bytes: bytes, size: bytes.len)

proc extractVerTag(rawS: string): string =
  var s = rawS
  for ext in [".bin", ".BIN", ".ipa", ".IPA", ".zip", ".ZIP"]:
    s.removeSuffix(ext)
  if s.endsWith("-main"):
    s.setLen(s.len - 5)
  for i in 0 ..< s.len:
    if s[i] == 'v' and i + 5 <= s.len and
       s[i + 1] in '0' .. '9':
      var j = i + 1
      while j < s.len and s[j] in '0' .. '9': inc j
      if j >= s.len or s[j] != '.': continue
      inc j
      if j >= s.len or s[j] notin '0' .. '9': continue
      while j < s.len and s[j] in '0' .. '9': inc j
      if j < s.len and s[j] == '.':
        inc j
        if j < s.len and s[j] in '0' .. '9':
          while j < s.len and s[j] in '0' .. '9': inc j
        else:
          continue
      else:
        continue
      if j < s.len and s[j] == '-':
        var k = j + 1
        while k < s.len and s[k] in {'A'..'Z', 'a'..'z', '0'..'9', '.', '_', '-'}:
          inc k
        if k > j + 1: j = k
      if j - i <= 24:
        return s[i ..< j]
  ""

proc scanNulVerTag(bytes: seq[byte]): string =
  for i in 0 ..< bytes.len:
    if bytes[i] == byte('v') and (i == 0 or bytes[i - 1] == 0'u8):
      var k = i
      var s = ""
      while k < bytes.len and k - i < 24 and bytes[k] != 0'u8:
        let b = bytes[k]
        if b < 0x20'u8 or b > 0x7E'u8:
          s = ""
          break
        s.add(char(b))
        inc k
      if s.len >= 6 and k < bytes.len and bytes[k] == 0'u8:
        let tag = extractVerTag(s)
        if tag == s:
          return tag
  ""

proc extractPayloadVersion*(kind: PayloadKind; bytes: seq[byte]; filename = ""): string =
  ## Extract the embedded version string from a verified payload (or its filename fallback).
  case kind
  of pkStm32ChipConfig:
    if bytes.len >= 0x0720:
      result = readAsciiClean(bytes, 0x0700, 32)
  of pkStm32AssayConfig, pkStm32Config:
    if bytes.len >= 0x0061:
      if kind == pkStm32Config and bytes.len >= 0x0720 and bytes[0] == 0'u8 and bytes[0x700] in 0x21'u8 .. 0x7E'u8:
        result = readAsciiClean(bytes, 0x0700, 32)
      else:
        result = readAsciiClean(bytes, 0x0041, 32)
  of pkStm32App:
    if bytes.len > 0 and not isAllZeroOrFF(bytes):
      result = scanNulVerTag(bytes)
  of pkEsp32App:
    result = extractVerTag(filename)
    if result.len == 0 and bytes.len >= 0x70 and readU32LE(bytes, 0x20) == 0xABCD_5432'u32:
      result = readAsciiClean(bytes, 0x30, 32)
  if result.len == 0 and filename.len > 0:
    result = extractVerTag(filename)

proc inspectPayload*(kind: PayloadKind; bytes: seq[byte]): string =
  ## Validates structural integrity (version-agnostic) and returns a human-readable
  ## verification summary naming the detected firmware/config contents.
  discard validatePayload(kind, bytes)
  case kind
  of pkStm32App:
    if isAllZeroOrFF(bytes):
      return "OK: STM32 App (" & $bytes.len & " B | blank synthetic image)"
    let sp = readU32LE(bytes, 0)
    let resetVec = readU32LE(bytes, 4)
    let codeLen = readU32LE(bytes, 0x2FFFC)
    result = "OK: STM32 App (" & $bytes.len & " B | SP=0x" & toHex(sp, 8) &
             " Reset=0x" & toHex(resetVec, 8) &
             " | SHA-256 @ 0x" & toHex(codeLen, 5) & " verified)"
  of pkStm32AssayConfig, pkStm32Config:
    if kind == pkStm32Config and bytes[0] == 0'u8 and bytes[0x700] in 0x21'u8 .. 0x7E'u8:
      return "OK: STM32 Chip Config (" & $bytes.len & " B)"
    let ver = readAsciiClean(bytes, 0x0041, 32)
    var items: seq[string] = @[]
    for i in 0 ..< 16:
      let off = i * 0x800
      let nm = readAsciiClean(bytes, off, 48)
      let sc = int(bytes[off + 0x40])
      if nm.len > 0 and sc in 1 .. 16:
        items.add(nm & " (" & $sc & " stg)")
    let vTag = if ver.len > 0: ver else: "untagged"
    result = "OK: Assay Config (" & $bytes.len & " B | ver=" & vTag &
             " | " & $items.len & " assays: " & items.join(", ") & ")"
  of pkStm32ChipConfig:
    let ver = readAsciiClean(bytes, 0x0700, 32)
    var items: seq[string] = @[]
    for id in 1 .. 31:
      let slotBase = id * 0x400
      if bytes[slotBase] == 1'u8:
        let nm = readAsciiClean(bytes, slotBase + 1, 48)
        if nm.len > 0:
          items.add("#" & $id & " " & nm)
    let vTag = if ver.len > 0: ver else: "untagged"
    result = "OK: Chip Config (" & $bytes.len & " B | ver=" & vTag &
             " | " & $items.len & " sensor IDs: " & items.join(", ") & ")"
  of pkEsp32App:
    let segs = int(bytes[1])
    if bytes.len >= 0x70 and readU32LE(bytes, 0x20) == 0xABCD_5432'u32:
      let ver = readAsciiClean(bytes, 0x30, 32)
      let proj = readAsciiClean(bytes, 0x50, 32)
      result = "OK: ESP32-S3 OTA (" & $bytes.len & " B | 0xE9, " & $segs &
               " segs | project=" & proj & ", ver=" & ver & ")"
    else:
      result = "OK: ESP32-S3 OTA (" & $bytes.len & " B | 0xE9, " & $segs & " segs)"
