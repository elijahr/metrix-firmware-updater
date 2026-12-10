## Pre-flight validation BEFORE any BLE write (design §4.1). Port of
## recon/payload_check.py, tightened to exact-size rules.
import std/strutils
import "./errors"
import "./constants"

type
  PayloadKind* = enum pkStm32App, pkStm32Config, pkEsp32App
  Payload* = object
    kind*: PayloadKind
    bytes*: seq[byte]
    size*: int

proc validatePayload*(kind: PayloadKind; bytes: seq[byte]): Payload =
  case kind
  of pkStm32App:
    if bytes.len != Stm32AppSize:
      raise newException(PayloadError,
        "stm32-app must be exactly " & $Stm32AppSize & " bytes, got " & $bytes.len)
  of pkStm32Config:
    if bytes.len != Stm32ConfigSize:
      raise newException(PayloadError,
        "stm32-config must be exactly " & $Stm32ConfigSize & " bytes, got " & $bytes.len)
  of pkEsp32App:
    if bytes.len == 0:
      raise newException(PayloadError, "esp32-app is empty")
    if bytes[0] != EspMagic:
      raise newException(PayloadError,
        "esp32-app first byte must be 0xE9, got 0x" & toHex(bytes[0], 2))
  result = Payload(kind: kind, bytes: bytes, size: bytes.len)
