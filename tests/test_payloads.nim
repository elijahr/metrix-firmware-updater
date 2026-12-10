import std/[unittest, strutils]
import "../src/metrix/payloads"
import "../src/metrix/errors"
import "../src/metrix/spp"

proc z(n: int): seq[byte] = newSeq[byte](n)
proc esp(n: int): seq[byte] = (result = newSeq[byte](n); result[0] = 0xE9'u8)

proc writeU32LE(b: var seq[byte]; off: int; v: uint32) =
  b[off] = byte(v and 0xFF'u32)
  b[off + 1] = byte((v shr 8) and 0xFF'u32)
  b[off + 2] = byte((v shr 16) and 0xFF'u32)
  b[off + 3] = byte((v shr 24) and 0xFF'u32)

proc makeSignedApp(codeLen = 0x2A000'u32): seq[byte] =
  result = newSeq[byte](196608)
  writeU32LE(result, 0, 0x20018000'u32)
  writeU32LE(result, 4, 0x08021D51'u32)
  writeU32LE(result, 0x2FFFC, codeLen)
  let d = sha256(result.toOpenArray(0, int(codeLen) - 1))
  for i in 0 ..< 32:
    result[int(codeLen) + i] = d[i]

proc makeAssay(): seq[byte] =
  result = newSeq[byte](32768)
  let name = "bs1-2heater_4stage"
  for i, c in name: result[i] = byte(c)
  result[0x40] = 4'u8

proc makeChip(): seq[byte] =
  result = newSeq[byte](32768)
  let ver = "v2.0.0-gen2.2"
  for i, c in ver: result[0x700 + i] = byte(c)

suite "payloads":
  test "pure-Nim sha256 matches NIST vector for 'abc'":
    let digest = sha256(toBytes("abc"))
    var hexStr = ""
    for b in digest: hexStr.add toHex(b, 2).toLowerAscii
    check hexStr == "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"

  test "stm32-app accepts synthetic all-zero or valid signed image":
    check validatePayload(pkStm32App, z(196608)).size == 196608
    check validatePayload(pkStm32App, makeSignedApp()).size == 196608

  test "stm32-app rejects corrupt SHA-256 trailer or non-Thumb Reset_Handler":
    var badHash = makeSignedApp()
    badHash[0x1234] = badHash[0x1234] xor 0xFF'u8
    expect PayloadError: discard validatePayload(pkStm32App, badHash)

    var badVec = makeSignedApp()
    writeU32LE(badVec, 4, 0x08021D50'u32) # missing Thumb bit
    expect PayloadError: discard validatePayload(pkStm32App, badVec)

  test "stm32-app rejects any other size":
    expect PayloadError: discard validatePayload(pkStm32App, z(196607))
    expect PayloadError: discard validatePayload(pkStm32App, z(196609))

  test "stm32-config exact 32768":
    check validatePayload(pkStm32Config, z(32768)).size == 32768
    expect PayloadError: discard validatePayload(pkStm32Config, z(32767))

  test "assay vs chip config detection catches swapped files":
    check validatePayload(pkStm32AssayConfig, makeAssay()).size == 32768
    check validatePayload(pkStm32ChipConfig, makeChip()).size == 32768
    expect PayloadError: discard validatePayload(pkStm32AssayConfig, makeChip())
    expect PayloadError: discard validatePayload(pkStm32ChipConfig, makeAssay())

  test "esp32-app requires first byte 0xE9":
    check validatePayload(pkEsp32App, esp(1024)).size == 1024
    expect PayloadError: discard validatePayload(pkEsp32App, z(1024))
    expect PayloadError: discard validatePayload(pkEsp32App, z(0))
