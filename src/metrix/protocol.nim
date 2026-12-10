## STM32 ASCII command/ACK state machine (design §2.4). Matches reply strings as
## SUBSTRINGS of the reassembled ABF2 message. `expect*` polls the delivered
## buffer (cross-backend). Any known error reply raises its mapped exception.
import std/[strutils, json]
import "./asyncshim"
import "./transport"
import "./spp"
import "./errors"
import "./constants"

type
  Stm32Protocol* = ref object
    transport: Transport
    codec: SppCodec
    buf: seq[seq[byte]]
    started: bool
    log*: proc(line: string) {.closure.}

proc newStm32Protocol*(t: Transport; c: SppCodec): Stm32Protocol =
  Stm32Protocol(transport: t, codec: c, buf: @[], started: false,
                log: proc(line: string) = discard)

proc deliver(p: Stm32Protocol; msg: seq[byte]) =
  p.log("<= " & asStr(msg))
  p.buf.add(msg)

proc start*(p: Stm32Protocol): Future[void] {.async.} =
  if p.started: return
  let cap = p
  await p.transport.startNotify(Abf2, proc(bytes: seq[byte]) =
    for m in cap.codec.feed(bytes): cap.deliver(m))
  p.started = true

proc classifyError(msg: string) =
  ## Raise the mapped exception for a known error reply (design §2.5).
  if msg.contains(MatchIncomplete) or msg.contains(MatchOversizeFw) or msg.contains(MatchOversizeCfg):
    raise newException(SizeMismatch, msg)
  elif msg.contains(MatchFlashError):
    raise newException(FlashError, msg)
  elif msg.contains("Reader is locked") or msg.contains("Unknown OTA request") or msg.contains("Command too long"):
    raise newException(UnexpectedReply, msg)

proc sendCommand*(p: Stm32Protocol; cmd: string): Future[void] {.async.} =
  p.log("=> " & cmd & "*")
  await p.transport.write(Abf1, toBytes(cmd & "*"), p.transport.supportsWriteResponse(Abf1))

proc expectReply*(p: Stm32Protocol; substrings: seq[string]; timeoutMs: int): Future[seq[byte]] {.async.} =
  let deadline = nowMs() + float(timeoutMs)
  while nowMs() < deadline:
    var i = 0
    while i < p.buf.len:
      let s = asStr(p.buf[i])
      classifyError(s)                       # raises on a known error reply
      for sub in substrings:
        if s.contains(sub):
          let matched = p.buf[i]
          p.buf.delete(i)
          return matched
      inc i
    await sleepMs(5)
  raise newException(TimeoutError, "timeout waiting for " & $substrings)

proc expectPrompt*(p: Stm32Protocol; substrings: seq[string]; timeoutMs: int): Future[seq[byte]] {.async.} =
  return await p.expectReply(substrings, timeoutMs)

proc version*(p: Stm32Protocol; timeoutMs = 15000): Future[JsonNode] {.async.} =
  await p.sendCommand(CmdAppVersion)         # CMD17
  let msg = await p.expectReply(@["mcu_firmware_version"], timeoutMs)
  var s = asStr(msg)
  s.removeSuffix("*")
  return parseJson(s)

proc unlock*(p: Stm32Protocol; timeoutMs = 15000): Future[void] {.async.} =
  await p.sendCommand(CmdUnlock)             # CMD98 — acknowledge-or-abort (§3.1 step 2)
  try:
    discard await p.expectReply(@["Unlocked", "nlock"], timeoutMs)
  except TimeoutError:
    raise newException(UnexpectedReply, "CMD98 not acknowledged")

proc lock*(p: Stm32Protocol): Future[void] {.async.} =
  await p.sendCommand(CmdLock)

proc readReceivedSize*(p: Stm32Protocol; timeoutMs = 10000): Future[int] {.async.} =
  let msg = await p.expectReply(@[MatchSizeEcho], timeoutMs)
  let s = asStr(msg)
  let idx = s.find("size ")
  if idx < 0: raise newException(UnexpectedReply, "unparseable size echo: " & s)
  var j = idx + 5
  var digits = ""
  while j < s.len and s[j] in {'0'..'9'}: digits.add s[j]; inc j
  if digits.len == 0: raise newException(UnexpectedReply, "no digits in size echo: " & s)
  return parseInt(digits)
