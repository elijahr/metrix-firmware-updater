import std/unittest
import "../src/metrix/payloads"
import "../src/metrix/errors"

proc z(n: int): seq[byte] = newSeq[byte](n)
proc esp(n: int): seq[byte] = (result = newSeq[byte](n); result[0] = 0xE9'u8)

suite "payloads":
  test "stm32-app accepts exactly 196608":
    check validatePayload(pkStm32App, z(196608)).size == 196608
  test "stm32-app rejects any other size":
    expect PayloadError: discard validatePayload(pkStm32App, z(196607))
    expect PayloadError: discard validatePayload(pkStm32App, z(196609))
  test "stm32-config exact 32768":
    check validatePayload(pkStm32Config, z(32768)).size == 32768
    expect PayloadError: discard validatePayload(pkStm32Config, z(32767))
  test "esp32-app requires first byte 0xE9":
    check validatePayload(pkEsp32App, esp(1024)).size == 1024
    expect PayloadError: discard validatePayload(pkEsp32App, z(1024))
    expect PayloadError: discard validatePayload(pkEsp32App, z(0))
