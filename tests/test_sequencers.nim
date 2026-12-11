import std/[unittest, asyncdispatch, times, strutils]
import "../src/metrix/sequencers"
import "../src/metrix/protocol"
import "../src/metrix/spp"
import "../src/metrix/transport"
import "../src/metrix/fake_device"
import "../src/metrix/errors"
import "../src/metrix/constants"

proc okConfirm(msg: string): Future[bool] =
  result = newFuture[bool]("c"); result.complete(true)
proc noConfirm(msg: string): Future[bool] =
  result = newFuture[bool]("c"); result.complete(false)

proc ctxFor(dev: FakeDevice; payload: seq[byte];
            confirm: ConfirmCb = okConfirm; relock = true): UpdateContext =
  UpdateContext(transport: dev, protocol: newStm32Protocol(dev, initSppCodec()),
    payloadBytes: payload, chunkSize: Abf1ChunkDefault, pace256Ms: 0,
    confirm: confirm, log: proc(s: string) = discard, relock: relock,
    cfgCmd: CmdAssay, cfgPrompt: MatchPromptAssay,
    tPrompt: 500, tSizeEcho: 500, tSuccess: 500, tVersionPoll: 500, tVersionStep: 20)

# --- streamAbf1 (D-2 / M3) ---
type ThrowTransport = ref object of Transport
  attempts: seq[int]
  limit: int
method write(t: ThrowTransport; uuid: cstring; data: seq[byte]; wr: bool): Future[void] =
  t.attempts.add(data.len)
  result = newFuture[void]("t.write")
  if data.len > t.limit: result.fail(newException(ValueError, "ATT MTU too small"))
  else: result.complete()

suite "streamAbf1 (D-2 / M3)":
  test "halves 128->64->32->20 and 180->90->45->22->20 then raises TransportError at the floor":
    let t = ThrowTransport(attempts: @[], limit: 15)   # even 20 B floor is too big
    expect TransportError:
      waitFor streamAbf1(t, Abf1, newSeq[byte](1024), Abf1ChunkDefault, 0, false)
    check t.attempts == @[128, 64, 32, 20]

    let t2 = ThrowTransport(attempts: @[], limit: 15)
    expect TransportError:
      waitFor streamAbf1(t2, Abf1, newSeq[byte](1024), 180, 0, false)
    check t2.attempts == @[180, 90, 45, 22, 20]
  test "halves to a working chunk and streams every byte (pacing on)":
    let t = ThrowTransport(attempts: @[], limit: 50)   # 128/64 throw, 32 works
    waitFor streamAbf1(t, Abf1, newSeq[byte](100), Abf1ChunkDefault, 1, false)
    var ok = 0
    for n in t.attempts:
      if n <= 50: ok += n
    check ok == 100
  test "never crosses a 256-byte flash boundary when chunk size does not divide 256":
    let t = ThrowTransport(attempts: @[], limit: 30)   # 180->90->45->22 (non-divisor of 256)
    waitFor streamAbf1(t, Abf1, newSeq[byte](600), 180, 0, false)
    var off = 0
    for n in t.attempts:
      if n <= 30:
        check n > 0
        check (off div 256) == ((off + n - 1) div 256)
        off += n
    check off == 600

suite "Stm32 app sequencer":
  test "happy path flashes, reads back new version, re-locks":
    let dev = newFakeDevice(oldVersion = "2.1.0", newVersion = "2.2.0")
    let res = waitFor runApp(ctxFor(dev, newSeq[byte](Stm32AppSize)))
    check res.newVersion == "2.2.0"
    check res.relocked
  test "BLE huart6 mode (ACK05/ACK01, ^...^ CMD17*, CMD04* reboot) flashes cleanly":
    let dev = newFakeDevice(oldVersion = "v1.0.1", newVersion = "v2.0.0", bleMode = true)
    let res = waitFor runApp(ctxFor(dev, newSeq[byte](Stm32AppSize)))
    check res.newVersion == "v2.0.0"
    check res.relocked
  test "re-flashing v2.0.0 onto v2.0.0 returns immediately after CMD04* reboot without polling timeout":
    let dev = newFakeDevice(oldVersion = "v2.0.0", newVersion = "v2.0.0", bleMode = true)
    var ctx = ctxFor(dev, newSeq[byte](Stm32AppSize))
    ctx.tVersionPoll = 2000
    ctx.tVersionStep = 20
    let t0 = epochTime()
    let res = waitFor runApp(ctx)
    check res.newVersion == "v2.0.0"
    check res.relocked
    check (epochTime() - t0) < 0.8
  test "v1.0.1 mode falls back CMD17*->CMD10*, flashes CMD03*->CMD04*, reads v2.0.0":
    let dev = newFakeDevice(oldVersion = "v1.0.1", newVersion = "v2.0.0", v101Mode = true)
    let res = waitFor runApp(ctxFor(dev, newSeq[byte](Stm32AppSize)))
    check res.newVersion == "v2.0.0"
    check res.relocked
  test "wrong-size payload aborts BEFORE any BLE write (pre-flight)":
    let dev = newFakeDevice()
    expect PayloadError:
      discard waitFor runApp(ctxFor(dev, newSeq[byte](Stm32AppSize - 1)))
    check dev.writeCount == 0
  test "confirm=false stops before streaming":
    let dev = newFakeDevice()
    expect UpdaterError:
      discard waitFor runApp(ctxFor(dev, newSeq[byte](Stm32AppSize), confirm = noConfirm))
  test "mid-stream flash error aborts, never applies":
    let dev = newFakeDevice(injectFlashError = true)
    expect FlashError:
      discard waitFor runApp(ctxFor(dev, newSeq[byte](Stm32AppSize)))
    let devBle = newFakeDevice(injectFlashError = true, bleMode = true)
    expect FlashError:
      discard waitFor runApp(ctxFor(devBle, newSeq[byte](Stm32AppSize)))
  test "short device byte-count -> SizeMismatch, no apply":
    let dev = newFakeDevice(echoCountOverride = 196352)
    expect SizeMismatch:
      discard waitFor runApp(ctxFor(dev, newSeq[byte](Stm32AppSize)))

type PostRebootGateTransport = ref object of Transport
  inner: FakeDevice
  baud*: int
  rebooted*: bool
  debugGateOpen*: bool
  cycleCount*: int
  sawPostRebootMod03*: bool

method connect(t: PostRebootGateTransport): Future[void] = t.inner.connect()
method disconnect(t: PostRebootGateTransport): Future[void] = t.inner.disconnect()
method startNotify(t: PostRebootGateTransport; uuid: cstring; cb: NotifyCb): Future[void] =
  t.inner.startNotify(uuid, cb)
method onDisconnect(t: PostRebootGateTransport; cb: DisconnectCb) =
  t.inner.onDisconnect(cb)
method supportsWriteResponse(t: PostRebootGateTransport; uuid: cstring): bool =
  t.inner.supportsWriteResponse(uuid)
method isSerial(t: PostRebootGateTransport): bool =
  t.inner.isSerial()

method cycleBaud(t: PostRebootGateTransport): Future[void] =
  inc t.cycleCount
  t.baud = if t.baud == UsbBaudPrimary: UsbBaudFallback else: UsbBaudPrimary
  result = newFuture[void]("postreboot.cycleBaud")
  result.complete()

method write(t: PostRebootGateTransport; uuid: cstring; data: seq[byte]; wr: bool): Future[void] =
  if t.rebooted:
    if t.baud != UsbBaudFallback:
      # Host still polling at 460800 after v2.0.0 switched USART2 to 115200: bytes misframed/lost.
      result = newFuture[void]("postreboot.dropBaud"); result.complete(); return
    let s = asStr(data)
    if s == CmdModeDebug & "*":
      t.debugGateOpen = true
      t.sawPostRebootMod03 = true
      return t.inner.write(uuid, data, wr)
    elif not t.debugGateOpen:
      # v2.0.0 huart2 gate ([0x200005b4]==0 at 0x0801e116) drops non-MOD commands silently.
      result = newFuture[void]("postreboot.dropGate"); result.complete(); return
    return t.inner.write(uuid, data, wr)
  if uuid == Abf1 and asStr(data) == CmdReboot & "*":
    result = t.inner.write(uuid, data, wr)
    t.rebooted = true
    t.debugGateOpen = false
    return
  return t.inner.write(uuid, data, wr)

suite "Post-reboot USB-C gate & baud switch":
  test "runApp cycles baud on timeout and sends MOD03* before CMD17* after CMD04* reboot":
    let dev = newFakeDevice(oldVersion = "v1.0.1", newVersion = "v2.0.0", v101Mode = true)
    let t = PostRebootGateTransport(inner: dev, baud: UsbBaudPrimary, debugGateOpen: true)
    var ctx = UpdateContext(
      transport: t,
      protocol: newStm32Protocol(t, initSppCodec()),
      payloadBytes: newSeq[byte](Stm32AppSize),
      chunkSize: Abf1ChunkDefault,
      pace256Ms: 0,
      confirm: okConfirm,
      log: proc(s: string) = discard,
      relock: true,
      cfgCmd: CmdAssay,
      cfgPrompt: MatchPromptAssay,
      tPrompt: 500,
      tSizeEcho: 500,
      tSuccess: 500,
      tVersionPoll: 1000,
      tVersionStep: 30
    )
    let res = waitFor runApp(ctx)
    check res.newVersion == "v2.0.0"
    check res.relocked
    check t.baud == UsbBaudFallback
    check t.cycleCount == 1
    check t.sawPostRebootMod03

type SilentUnlockTransport = ref object of Transport
  inner: FakeDevice

proc newSilentUnlock(d: FakeDevice): SilentUnlockTransport =
  SilentUnlockTransport(inner: d)

method connect(t: SilentUnlockTransport): Future[void] = t.inner.connect()
method disconnect(t: SilentUnlockTransport): Future[void] = t.inner.disconnect()
method startNotify(t: SilentUnlockTransport; uuid: cstring; cb: NotifyCb): Future[void] =
  t.inner.startNotify(uuid, cb)
method onDisconnect(t: SilentUnlockTransport; cb: DisconnectCb) = t.inner.onDisconnect(cb)
method supportsWriteResponse(t: SilentUnlockTransport; uuid: cstring): bool =
  t.inner.supportsWriteResponse(uuid)
method isSerial(t: SilentUnlockTransport): bool = t.inner.isSerial()
method write(t: SilentUnlockTransport; uuid: cstring; data: seq[byte]; wr: bool): Future[void] =
  if uuid == Abf1 and asStr(data) == CmdUnlock & "*":
    result = newFuture[void]("silent.cmd98"); result.complete(); return
  t.inner.write(uuid, data, wr)

suite "Stm32 config sequencer":
  test "assay config (CMD02) flashes 32768 bytes and re-locks":
    let dev = newFakeDevice()
    var ctx = ctxFor(dev, newSeq[byte](Stm32ConfigSize))
    ctx.cfgCmd = CmdAssay
    ctx.cfgPrompt = MatchPromptAssay
    let res = waitFor runConfig(ctx)
    check res.relocked
    let devBle = newFakeDevice(bleMode = true)
    var ctxBle = ctxFor(devBle, newSeq[byte](Stm32ConfigSize))
    ctxBle.cfgCmd = CmdAssay
    ctxBle.cfgPrompt = MatchPromptAssay
    check (waitFor runConfig(ctxBle)).relocked
  test "chip config (CMD01) flashes 32768 bytes and re-locks":
    let dev = newFakeDevice()
    var ctx = ctxFor(dev, newSeq[byte](Stm32ConfigSize))
    ctx.cfgCmd = CmdChip
    ctx.cfgPrompt = MatchPromptChip
    let res = waitFor runConfig(ctx)
    check res.relocked
    let devBle = newFakeDevice(bleMode = true)
    var ctxBle = ctxFor(devBle, newSeq[byte](Stm32ConfigSize))
    ctxBle.cfgCmd = CmdChip
    ctxBle.cfgPrompt = MatchPromptChip
    check (waitFor runConfig(ctxBle)).relocked
  test "wrong-size config (32767 B) raises PayloadError pre-flight with 0 writes":
    let dev = newFakeDevice()
    var ctx = ctxFor(dev, newSeq[byte](Stm32ConfigSize - 1))
    expect PayloadError:
      discard waitFor runConfig(ctx)
    check dev.writeCount == 0
  test "proceeds to CMD01* when CMD98* is silent (status 6/7/8 after clinical test)":
    let dev = newFakeDevice(bleMode = true)
    dev.locked = false
    let wrap = newSilentUnlock(dev)
    var logs: seq[string] = @[]
    var ctx = UpdateContext(
      transport: wrap, protocol: newStm32Protocol(wrap, initSppCodec()),
      payloadBytes: newSeq[byte](Stm32ConfigSize), chunkSize: Abf1ChunkDefault, pace256Ms: 0,
      confirm: okConfirm, log: proc(s: string) = logs.add(s), relock: false,
      cfgCmd: CmdChip, cfgPrompt: MatchPromptChip,
      tPrompt: 120, tSizeEcho: 500, tSuccess: 500, tVersionPoll: 500, tVersionStep: 20)
    let res = waitFor runConfig(ctx)
    check not res.relocked
    check dev.chipSlot == ctx.payloadBytes
    var sawWarn = false
    for l in logs:
      if l.contains("CMD98* silent"): sawWarn = true
    check sawWarn

type DropFirstEndTransport = ref object of Transport
  endWrites: int
  discCb: DisconnectCb

method write(t: DropFirstEndTransport; uuid: cstring; data: seq[byte]; wr: bool): Future[void] =
  if uuid == Abf5 and data.len == 1 and data[0] == EspOtaEnd:
    inc t.endWrites
    if t.endWrites >= 2 and t.discCb != nil:
      t.discCb()
  result = newFuture[void]("drop.end.write"); result.complete()

method onDisconnect(t: DropFirstEndTransport; cb: DisconnectCb) = t.discCb = cb
method supportsWriteResponse(t: DropFirstEndTransport; uuid: cstring): bool = false

suite "Esp32 OTA sequencer":
  test "0x00 first byte raises PayloadError pre-flight before any BLE write":
    let dev = newFakeDevice()
    var bad = newSeq[byte](1024)
    bad[0] = 0x00'u8
    expect PayloadError:
      waitFor runEsp32Ota(ctxFor(dev, bad))
    check dev.writeCount == 0
  test "confirm=false raises UpdaterError before streaming or ending":
    let dev = newFakeDevice()
    var img = newSeq[byte](512)
    img[0] = EspMagic
    expect UpdaterError:
      waitFor runEsp32Ota(ctxFor(dev, img, confirm = noConfirm))
    check dev.writeCount == 0
  test "valid 0xE9 image streams in <=255 B chunks and observes disconnect on end":
    let dev = newFakeDevice()
    var img = newSeq[byte](300)
    img[0] = EspMagic
    let t0 = epochTime()
    waitFor runEsp32Ota(ctxFor(dev, img))
    check dev.writeCount == 5  # 1 begin + 3 data chunks (128+128+44) + 1 end
    check (epochTime() - t0) < 2.0
  test "retries ABF5 0x03 (EspOtaEnd) if first write drops without disconnect":
    let t = DropFirstEndTransport()
    var logs: seq[string] = @[]
    var img = newSeq[byte](256)
    img[0] = EspMagic
    var ctx = UpdateContext(
      transport: t, protocol: newStm32Protocol(t, initSppCodec()),
      payloadBytes: img, chunkSize: Abf1ChunkDefault, pace256Ms: 0,
      confirm: okConfirm, log: proc(s: string) = logs.add(s), relock: false,
      tPrompt: 40, tSizeEcho: 500, tSuccess: 500, tVersionPoll: 500, tVersionStep: 20)
    let t0 = epochTime()
    waitFor runEsp32Ota(ctx)
    check t.endWrites == 2
    check (epochTime() - t0) < 2.0
    var sawRetry = false
    for l in logs:
      if l.contains("attempt 2"): sawRetry = true
    check sawRetry
  test "runEsp32Ota invokes onProgress callbacks cleanly with pace256Ms = 0":
    let dev = newFakeDevice()
    var img = newSeq[byte](5000)
    img[0] = EspMagic
    img[1] = 1'u8
    img[0x20] = 0x32'u8; img[0x21] = 0x54'u8; img[0x22] = 0xCD'u8; img[0x23] = 0xAB'u8
    var ctx = ctxFor(dev, img)
    var progs: seq[int] = @[]
    ctx.onProgress = proc(pct: int; msg: string) = progs.add(pct)
    waitFor runEsp32Ota(ctx)
    check progs.len >= 2
    check progs[^1] == 90
  test "same-version re-flash works for arbitrary expectedVersion (not hardcoded to v2.0.0)":
    let dev = newFakeDevice(oldVersion = "v2.5.0", newVersion = "v2.5.0", bleMode = true)
    var ctx = ctxFor(dev, newSeq[byte](Stm32AppSize))
    ctx.expectedVersion = "v2.5.0"
    ctx.tVersionPoll = 1000
    ctx.tVersionStep = 20
    let res = waitFor runApp(ctx)
    check res.newVersion == "v2.5.0"
