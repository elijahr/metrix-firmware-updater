## Per-target update sequencers (design §3). Each raises an UpdaterError subtype
## on any failure; the UI halts on the raise.
import std/json
import "./asyncshim"
import "./transport"
import "./protocol"
import "./payloads"
import "./errors"
import "./constants"

type
  ConfirmCb* = proc(msg: string): Future[bool] {.closure.}
  UpdateContext* = object
    transport*: Transport
    protocol*: Stm32Protocol
    payloadBytes*: seq[byte]
    chunkSize*: int
    pace256Ms*: int
    confirm*: ConfirmCb
    log*: proc(line: string) {.closure.}
    relock*: bool
    cfgCmd*: string            ## set by the caller for runConfig (CmdAssay / CmdChip)
    cfgPrompt*: string         ## MatchPromptAssay / MatchPromptChip
    tPrompt*, tSizeEcho*, tSuccess*, tVersionPoll*, tVersionStep*: int
  AppResult* = object
    newVersion*: string
    relocked*: bool

proc streamAbf1*(t: Transport; uuid: cstring; bytes: seq[byte];
                 chunkSize, pace256Ms: int; supportsResp: bool): Future[void] {.async.} =
  ## Conservative chunking, retry-smaller on a small-MTU throw (§2.3), paced to
  ## UART wire speed (M3). No per-chunk framing. Exported for the D-2 unit test.
  var chunk = chunkSize
  var off = 0
  while off < bytes.len:
    let endp = min(off + chunk, bytes.len)
    let slice = bytes[off ..< endp]
    var failed = false
    try:
      await t.write(uuid, slice, supportsResp)
    except CatchableError:
      failed = true
    if failed:
      if chunk > ChunkFloor:
        chunk = max(ChunkFloor, chunk div 2)
      else:
        raise newException(TransportError, "write failed at offset " & $off)
    else:
      off = endp
      let p = (slice.len * pace256Ms) div 256
      if p > 0: await sleepMs(p)

proc pollVersion(ctx: UpdateContext; oldV: string): Future[string] {.async.} =
  let deadline = nowMs() + float(ctx.tVersionPoll)
  while nowMs() < deadline:
    try:
      let v = await ctx.protocol.version(ctx.tVersionStep)
      let s = v{"mcu_firmware_version"}.getStr
      if s.len > 0 and s != oldV: return s
    except CatchableError: discard
    await sleepMs(ctx.tVersionStep)
  ctx.log("WARN: version unchanged after poll window")
  return oldV

proc stm32FlashPhase(ctx: UpdateContext; cmd, prompt: string; expectedSize: int;
                     confirmMsg: string): Future[void] {.async.} =
  await ctx.protocol.unlock(ctx.tPrompt)
  if not (await ctx.confirm(confirmMsg)):
    raise newException(UpdaterError, "aborted by operator")   # D-3
  await ctx.protocol.sendCommand(cmd)
  discard await ctx.protocol.expectPrompt(@[prompt], ctx.tPrompt)
  await streamAbf1(ctx.transport, Abf1, ctx.payloadBytes, ctx.chunkSize,
                   ctx.pace256Ms, ctx.transport.supportsWriteResponse(Abf1))
  let got = await ctx.protocol.readReceivedSize(ctx.tSizeEcho)
  if got != expectedSize: raise newException(SizeMismatch, "device counted " & $got)
  discard await ctx.protocol.expectReply(@[MatchSuccess], ctx.tSuccess)

proc runApp*(ctx: UpdateContext): Future[AppResult] {.async.} =
  discard validatePayload(pkStm32App, ctx.payloadBytes)      # §4.1, before any BLE
  await ctx.protocol.start()
  let before = await ctx.protocol.version(ctx.tPrompt)
  await stm32FlashPhase(ctx, CmdFirmware, MatchPromptFirmware, Stm32AppSize,
    "About to flash the STM32 application (irreversible). Proceed?")
  discard await ctx.protocol.expectReply(@[MatchBootInfo], ctx.tSuccess)
  let newV = await pollVersion(ctx, before{"mcu_firmware_version"}.getStr)  # §3.1 step 9
  if ctx.relock: await ctx.protocol.lock()                    # D-7
  result = AppResult(newVersion: newV, relocked: ctx.relock)

proc runConfig*(ctx: UpdateContext): Future[AppResult] {.async.} =
  discard validatePayload(pkStm32Config, ctx.payloadBytes)
  await ctx.protocol.start()
  await stm32FlashPhase(ctx, ctx.cfgCmd, ctx.cfgPrompt, Stm32ConfigSize,
    "About to flash a STM32 config. Proceed?")
  if ctx.relock: await ctx.protocol.lock()
  result = AppResult(newVersion: "", relocked: ctx.relock)

proc runEsp32Ota*(ctx: UpdateContext): Future[void] {.async.} =
  discard validatePayload(pkEsp32App, ctx.payloadBytes)        # first byte 0xE9, §4.1
  if not (await ctx.confirm("About to flash the ESP32 bridge; the link will drop. Proceed?")):
    raise newException(UpdaterError, "aborted by operator")
  await ctx.transport.write(Abf5, @[EspOtaBegin], false)
  var off = 0
  while off < ctx.payloadBytes.len:
    let endp = min(off + EspOtaChunk, ctx.payloadBytes.len)
    let slice = ctx.payloadBytes[off ..< endp]
    if slice.len > EspOtaHardMax: raise newException(UpdaterError, "ABF6 chunk > 255 (D1)")
    await ctx.transport.write(Abf6, slice, false)
    off = endp
  var rebooted = false
  ctx.transport.onDisconnect(proc() = rebooted = true)
  await ctx.transport.write(Abf5, @[EspOtaEnd], false)
  let deadline = nowMs() + float(8000)
  while not rebooted and nowMs() < deadline: await sleepMs(50)
  if not rebooted:
    ctx.log("WARN: ESP32 disconnect not observed after ABF5 end")
  # Success == NEW version after reconnect (§3.3 step 5); done by ui/webble (T11/T12).
