## Per-target update sequencers (design §3). Each raises an UpdaterError subtype
## on any failure; the UI halts on the raise.
import std/[json, strutils]
import "./asyncshim"
import "./transport"
import "./protocol"
import "./spp"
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
    onProgress*: proc(pct: int; msg: string) {.closure.}
    relock*: bool
    cfgCmd*: string            ## set by the caller for runConfig (CmdAssay / CmdChip)
    cfgPrompt*: string         ## MatchPromptAssay / MatchPromptChip
    expectedVersion*: string   ## target app version from selected binary (optional)
    tPrompt*, tSizeEcho*, tSuccess*, tVersionPoll*, tVersionStep*: int
  AppResult* = object
    newVersion*: string
    relocked*: bool

proc streamAbf1*(t: Transport; uuid: cstring; bytes: seq[byte];
                 chunkSize, pace256Ms: int; supportsResp: bool;
                 onChunk: proc(sent, total: int) {.closure.} = nil): Future[void] {.async.} =
  ## Conservative chunking, retry-smaller on a small-MTU throw (§2.3), paced to
  ## 256-byte STM32 internal flash programming boundaries. No per-chunk framing.
  var chunk = chunkSize
  var off = 0
  while off < bytes.len:
    let nextBlockEnd = ((off div 256) + 1) * 256
    let endp = min(min(off + chunk, nextBlockEnd), bytes.len)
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
      if onChunk != nil and ((off mod 4096) == 0 or off == bytes.len):
        onChunk(off, bytes.len)
      if pace256Ms > 0:
        var p = (slice.len * pace256Ms) div 256
        if (off mod 256) == 0 or off == bytes.len:
          p = max(if pace256Ms >= 30: 14 else: 10, p)
        if p > 0: await sleepMs(p)

proc pollVersion(ctx: UpdateContext; oldV: string): Future[string] {.async.} =
  let deadline = nowMs() + float(ctx.tVersionPoll)
  while nowMs() < deadline:
    var needCycle = false
    var needBleReconnect = false
    try:
      if ctx.transport.isSerial():
        await ctx.protocol.enableDebugMode(min(400, ctx.tVersionStep))
      let v = await ctx.protocol.version(ctx.tVersionStep)
      let s = v{"mcu_firmware_version"}.getStr
      if s.len > 0 and ((ctx.expectedVersion.len > 0 and s == ctx.expectedVersion) or
                        s != oldV or (ctx.expectedVersion.len == 0 and not oldV.startsWith("v1."))): return s
    except TransportError:
      if ctx.transport.isSerial():
        needCycle = true
      else:
        needBleReconnect = true
    except CatchableError:
      needCycle = true
    if needBleReconnect:
      await sleepMs(min(1500, ctx.tVersionStep))
      try:
        await ctx.transport.connect()
        await ctx.protocol.start()
      except CatchableError:
        discard
    elif needCycle:
      await ctx.transport.cycleBaud()
      await sleepMs(min(200, ctx.tVersionStep))
    else:
      await sleepMs(ctx.tVersionStep)
  ctx.log("WARN: version unchanged after poll window")
  return oldV

proc stm32FlashPhase(ctx: UpdateContext; cmd, prompt: string; expectedSize: int;
                     confirmMsg: string): Future[void] {.async.} =
  await ctx.protocol.flushRx()
  if ctx.transport.isSerial():
    await ctx.protocol.enableDebugMode(min(1000, ctx.tPrompt))
  try:
    await ctx.protocol.unlock(min(1500, ctx.tPrompt))
  except UnexpectedReply:
    # Real v2.0.0 firmware ignores CMD98* in status 6/7/8 (e.g. after running a test),
    # while CMD01*/CMD02*/CMD03*/CMD04* all work without unlocking first.
    ctx.log("[WARN] CMD98* silent (expected in status 6/7/8 or when unlocked); proceeding to " & cmd & "*")
  if not (await ctx.confirm(confirmMsg)):
    raise newException(UpdaterError, "aborted by operator")   # D-3
  ctx.protocol.clearBuffer()
  await ctx.protocol.sendCommand(cmd)
  discard await ctx.protocol.expectPrompt(@[prompt, AckPrompt], ctx.tPrompt)
  ctx.protocol.clearBuffer()
  let progCb: proc(sent, total: int) {.closure.} =
    if ctx.onProgress != nil:
      (proc(sent, total: int) =
        let pct = if total > 0: (sent * 100) div total else: 100
        ctx.onProgress(pct, $(sent div 1024) & " / " & $(total div 1024) & " KB"))
    else:
      nil
  await streamAbf1(ctx.transport, Abf1, ctx.payloadBytes, ctx.chunkSize,
                   ctx.pace256Ms, ctx.transport.supportsWriteResponse(Abf1), progCb)
  let first = asStr(await ctx.protocol.expectReply(@[MatchSizeEcho, MatchSuccess, AckOk], ctx.tSuccess))
  if first.contains(MatchSizeEcho) or ctx.protocol.accum.contains(MatchSizeEcho):
    let src = if first.contains(MatchSizeEcho): first else: ctx.protocol.accum
    let idx = src.find("size ")
    if idx >= 0:
      var j = idx + 5
      var digits = ""
      while j < src.len and src[j] in {'0'..'9'}: digits.add src[j]; inc j
      if digits.len > 0:
        let got = parseInt(digits)
        if got != expectedSize:
          raise newException(SizeMismatch, "device counted " & $got)
    if not first.contains(MatchSuccess) and not first.contains(AckOk) and
       not ctx.protocol.accum.contains(MatchSuccess) and not ctx.protocol.accum.contains(AckOk):
      discard await ctx.protocol.expectReply(@[MatchSuccess, AckOk], ctx.tSuccess)

proc runApp*(ctx: UpdateContext): Future[AppResult] {.async.} =
  discard validatePayload(pkStm32App, ctx.payloadBytes)      # §4.1, before any BLE/USB write
  await ctx.protocol.start()
  await ctx.protocol.flushRx()
  if ctx.transport.isSerial():
    await ctx.protocol.enableDebugMode(min(1000, ctx.tPrompt))
  let before = await ctx.protocol.version(ctx.tPrompt)
  await stm32FlashPhase(ctx, CmdFirmware, MatchPromptFirmware, Stm32AppSize,
    "About to flash the STM32 application (staging slot 0x08040000). Proceed?")
  if not ctx.protocol.accum.contains(MatchBootInfo) and not ctx.protocol.accum.contains(AckOk):
    discard await ctx.protocol.expectReply(@[MatchBootInfo, AckOk], ctx.tSuccess)
  await ctx.protocol.reboot()                                 # CMD04* triggers __NVIC_SystemReset()
  let newV = await pollVersion(ctx, before{"mcu_firmware_version"}.getStr)  # §3.1 step 9
  if ctx.relock: await ctx.protocol.lock()                    # D-7
  return AppResult(newVersion: newV, relocked: ctx.relock)

proc runConfig*(ctx: UpdateContext): Future[AppResult] {.async.} =
  let cfgKind =
    if ctx.cfgCmd == CmdChip: pkStm32ChipConfig
    elif ctx.cfgCmd == CmdAssay: pkStm32AssayConfig
    else: pkStm32Config
  discard validatePayload(cfgKind, ctx.payloadBytes)
  await ctx.protocol.start()
  await stm32FlashPhase(ctx, ctx.cfgCmd, ctx.cfgPrompt, Stm32ConfigSize,
    "About to flash a STM32 config. Proceed?")
  if ctx.relock: await ctx.protocol.lock()
  return AppResult(newVersion: "", relocked: ctx.relock)

proc runEsp32Ota*(ctx: UpdateContext): Future[void] {.async.} =
  discard validatePayload(pkEsp32App, ctx.payloadBytes)        # first byte 0xE9, §4.1
  if not (await ctx.confirm("About to flash the ESP32 bridge; the link will drop. Proceed?")):
    raise newException(UpdaterError, "aborted by operator")
  await ctx.transport.write(Abf5, @[EspOtaBegin], false)
  if ctx.pace256Ms > 0:
    ctx.log("[ESP32] Starting paced ABF6 transfer (~2.8 min; 25 ms/chunk + 80 ms/4KB sector erase)...")
    if ctx.onProgress != nil: ctx.onProgress(3, "Starting Bluetooth firmware transfer...")
    await sleepMs(500)
  var off = 0
  while off < ctx.payloadBytes.len:
    let chunkStart = off
    let endp = min(off + EspOtaChunk, ctx.payloadBytes.len)
    let slice = ctx.payloadBytes[off ..< endp]
    if slice.len > EspOtaHardMax: raise newException(UpdaterError, "ABF6 chunk > 255 (D1)")
    await ctx.transport.write(Abf6, slice, false)
    off = endp
    if ctx.pace256Ms > 0:
      if (chunkStart mod 4096) == 0:
        await sleepMs(80)
      else:
        await sleepMs(25)
    if ctx.onProgress != nil and ((off mod 4096) == 0 or off == ctx.payloadBytes.len):
      let pct = 5 + (off * 85) div ctx.payloadBytes.len
      ctx.onProgress(pct, "Uploading Bluetooth firmware (" & $(off div 1024) & " / " & $(ctx.payloadBytes.len div 1024) & " KB)...")
    if ctx.pace256Ms > 0 and ((off mod 65536) == 0 or off == ctx.payloadBytes.len):
      ctx.log("[ESP32] Uploaded " & $(off div 1024) & " / " & $(ctx.payloadBytes.len div 1024) & " KB")
  if ctx.pace256Ms > 0:
    if ctx.onProgress != nil: ctx.onProgress(94, "Draining Bluetooth buffer before reboot...")
    await sleepMs(2000)
  var rebooted = false
  ctx.transport.onDisconnect(proc() = rebooted = true)
  let retryWindowMs = max(150, min(3000, ctx.tPrompt * 6))
  for attempt in 1 .. 3:
    if attempt > 1:
      ctx.log("WARN: ESP32 still connected after 0x03 (ABF5); resending 0x03 (attempt " & $attempt & ")...")
    await ctx.transport.write(Abf5, @[EspOtaEnd], false)
    let deadline = nowMs() + float(retryWindowMs)
    while not rebooted and nowMs() < deadline:
      await sleepMs(25)
    if rebooted:
      break
  if not rebooted:
    ctx.log("WARN: ESP32 disconnect not observed after ABF5 end")
  # Success == NEW version after reconnect (§3.3 step 5); done by ui/webble (T11/T12).
