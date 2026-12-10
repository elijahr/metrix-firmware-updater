import std/[unittest, asyncdispatch, times]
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
