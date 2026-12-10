import std/[unittest, asyncdispatch, strutils, json, os, osproc]
import "../src/metrix/sequencers"
import "../src/metrix/protocol"
import "../src/metrix/spp"
import "../src/metrix/transport"
import "../src/metrix/fake_device"
import "../src/metrix/payloads"
import "../src/metrix/constants"

proc okConfirm(msg: string): Future[bool] =
  result = newFuture[bool]("e2e.confirm"); result.complete(true)

proc putU32LE(buf: var seq[byte]; off: int; v: uint32) =
  buf[off] = byte(v and 0xFF'u32)
  buf[off + 1] = byte((v shr 8) and 0xFF'u32)
  buf[off + 2] = byte((v shr 16) and 0xFF'u32)
  buf[off + 3] = byte((v shr 24) and 0xFF'u32)

proc putAscii(buf: var seq[byte]; off: int; s: string) =
  for i, ch in s:
    if off + i < buf.len:
      buf[off + i] = byte(ch)
  if off + s.len < buf.len:
    buf[off + s.len] = 0'u8

proc buildValidAppImage(): seq[byte] =
  result = newSeq[byte](Stm32AppSize)
  result.putU32LE(0, 0x2001_C000'u32)  # Initial MSP
  result.putU32LE(4, 0x0802_1D51'u32)  # Thumb Reset_Handler inside 0x08010000..0x0803FFFF
  let codeLen = 0x0002_A000'u32
  result.putU32LE(0x2FFFC, codeLen)
  let digest = sha256(result.toOpenArray(0, int(codeLen) - 1))
  for i in 0 ..< 32:
    result[int(codeLen) + i] = digest[i]

proc buildValidAssayConfig(ver = "v2.0.0-gen2.2"): seq[byte] =
  result = newSeq[byte](Stm32ConfigSize)
  let specs = [
    ("bs1-2heater_4stage", 4'u8),
    ("bs3-2heater_1stage", 1'u8),
    ("bs6-2heater_4stage", 4'u8),
    ("bs7-2heater_4stage", 4'u8)
  ]
  for i, item in specs:
    let off = i * 0x800
    result.putAscii(off, item[0])
    result[off + 0x40] = item[1]
    result.putAscii(off + 0x41, ver)

proc buildValidChipConfig(ver = "v2.0.0-gen2.2"): seq[byte] =
  result = newSeq[byte](Stm32ConfigSize)
  let slots = [
    (1, "COVID FLU",  "bs1-2heater_4stage"),
    (3, "DEMO",       "bs3-2heater_1stage"),
    (6, "COVID 510K", "bs6-2heater_4stage"),
    (7, "COVID",      "bs7-2heater_4stage")
  ]
  for item in slots:
    let base = item[0] * 0x400
    result[base] = 1'u8
    result.putAscii(base + 1, item[1])
    result.putAscii(base + 0x240, "hyperCT4")
    result.putAscii(base + 0x280, item[2])
    result[base + 0x2C0] = 3'u8
    result.putAscii(base + 0x300, ver)

proc buildValidEspImage(): seq[byte] =
  result = newSeq[byte](1024)
  result[0] = EspMagic
  result[1] = 5'u8

type RecordingTransport = ref object of Transport
  inner*: FakeDevice
  commands*: seq[string]

method connect(t: RecordingTransport): Future[void] = t.inner.connect()
method disconnect(t: RecordingTransport): Future[void] = t.inner.disconnect()
method startNotify(t: RecordingTransport; uuid: cstring; cb: NotifyCb): Future[void] =
  t.inner.startNotify(uuid, cb)
method onDisconnect(t: RecordingTransport; cb: DisconnectCb) = t.inner.onDisconnect(cb)
method supportsWriteResponse(t: RecordingTransport; uuid: cstring): bool =
  t.inner.supportsWriteResponse(uuid)
method isSerial(t: RecordingTransport): bool = t.inner.isSerial()
method cycleBaud(t: RecordingTransport): Future[void] = t.inner.cycleBaud()
method write(t: RecordingTransport; uuid: cstring; data: seq[byte]; wr: bool): Future[void] =
  if uuid == Abf1 and data.len <= 8 and data.len > 0 and data[^1] == 0x2A'u8:
    t.commands.add(asStr(data))
  t.inner.write(uuid, data, wr)

proc runFullUpdateSequence(dev: FakeDevice; rec: RecordingTransport;
                           chipBin, assayBin, appBin, espBin: seq[byte];
                           includeEsp: bool; relockAfter: bool) =
  discard validatePayload(pkStm32ChipConfig, chipBin)
  discard validatePayload(pkStm32AssayConfig, assayBin)
  discard validatePayload(pkStm32App, appBin)
  if includeEsp:
    discard validatePayload(pkEsp32App, espBin)

  let proto = newStm32Protocol(rec, initSppCodec())
  var ctx = UpdateContext(
    transport: rec,
    protocol: proto,
    payloadBytes: @[],
    chunkSize: Abf1ChunkDefault,
    pace256Ms: 0,
    confirm: okConfirm,
    log: proc(s: string) = discard,
    relock: false,
    cfgCmd: "",
    cfgPrompt: "",
    tPrompt: 1000,
    tSizeEcho: 1000,
    tSuccess: 1000,
    tVersionPoll: 1000,
    tVersionStep: 30
  )

  # Vendor execution order: CMD01 -> CMD02 -> CMD03/CMD04 -> ESP32 (ABF5/ABF6)
  ctx.payloadBytes = chipBin
  ctx.cfgCmd = CmdChip
  ctx.cfgPrompt = MatchPromptChip
  discard waitFor runConfig(ctx)

  ctx.payloadBytes = assayBin
  ctx.cfgCmd = CmdAssay
  ctx.cfgPrompt = MatchPromptAssay
  discard waitFor runConfig(ctx)

  ctx.payloadBytes = appBin
  ctx.relock = relockAfter
  let appRes = waitFor runApp(ctx)
  check appRes.newVersion == "v2.0.0"
  check appRes.relocked == relockAfter

  if includeEsp:
    ctx.payloadBytes = espBin
    waitFor runEsp32Ota(ctx)
    waitFor dev.connect()
    check (waitFor proto.espVersion(500)) == "v1.0.6"

proc assertAllCartridgeProfilesWork(dev: FakeDevice) =
  let expected = [
    (1, "COVID FLU",  "bs1-2heater_4stage", 4),
    (3, "DEMO",       "bs3-2heater_1stage", 1),
    (6, "COVID 510K", "bs6-2heater_4stage", 4),
    (7, "COVID",      "bs7-2heater_4stage", 4)
  ]
  for item in expected:
    let tr = dev.runCartridgeTest(item[0])
    check tr.ok
    check tr.chipName == item[1]
    check tr.assayName == item[2]
    check tr.stageCount == item[3]
    check tr.statusAfterInsert == 3
    check tr.statusAfterTest == 8
    check tr.statusAfterRemove == 4
    check dev.readerStatus == 4
    check dev.sensorId == 0

suite "E2E emulator flash, version verify, and post-update clinical tests":
  test "BLE full 4-target flash (CMD01->CMD02->CMD03/04->ESP32) verifies slots and runs all 4 clinical tests cleanly without MOD03*":
    let chipBin = buildValidChipConfig()
    let assayBin = buildValidAssayConfig()
    let appBin = buildValidAppImage()
    let espBin = buildValidEspImage()

    let dev = newFakeDevice(oldVersion = "v1.0.1", newVersion = "v2.0.0", bleMode = true)
    let rec = RecordingTransport(inner: dev, commands: @[])

    runFullUpdateSequence(dev, rec, chipBin, assayBin, appBin, espBin,
                          includeEsp = true, relockAfter = false)

    # MOD03* must NOT be sent on BLE transports
    check not rec.commands.contains("MOD03*")

    # Flash slot & flag verification
    check dev.chipSlot == chipBin
    check dev.assaySlot == assayBin
    check dev.activeSlot == appBin
    check dev.bootFlagPage31 == 0'u64
    check dev.espSlot == espBin
    check dev.readerStatus == 4

    # Post-update version verification (CMD17* & CMD10*)
    let proto = newStm32Protocol(dev, initSppCodec())
    waitFor proto.start()
    let v17 = waitFor proto.version(500)
    check v17["mcu_firmware_version"].getStr == "v2.0.0"
    check v17["chip_config_version"].getStr == "v2.0.0-gen2.2"
    check v17["assay_manager_version"].getStr == "v2.0.0-gen2.2"

    proto.clearBuffer()
    waitFor proto.sendCommand(CmdMetaReport)
    discard waitFor proto.expectReply(@[AckOk], 500)
    let v10 = parseVersionReport(proto.accum)
    check v10["mcu_firmware_version"].getStr == "v2.0.0"
    check v10["chip_config_version"].getStr == "v2.0.0-gen2.2"
    check v10["assay_manager_version"].getStr == "v2.0.0-gen2.2"

    # Clinical cartridge tests proceed cleanly and return to idle READY state (4)
    assertAllCartridgeProfilesWork(dev)

  test "USB-C serial upgrade from v1.0.1 sends MOD03*, verifies v2.0.0 slots, and runs all 4 clinical tests":
    let chipBin = buildValidChipConfig()
    let assayBin = buildValidAssayConfig()
    let appBin = buildValidAppImage()

    let dev = newFakeDevice(oldVersion = "v1.0.1", newVersion = "v2.0.0",
                            bleMode = false, v101Mode = true)
    let rec = RecordingTransport(inner: dev, commands: @[])

    runFullUpdateSequence(dev, rec, chipBin, assayBin, appBin, @[],
                          includeEsp = false, relockAfter = false)

    check rec.commands.contains("MOD03*")
    check dev.chipSlot == chipBin
    check dev.assaySlot == assayBin
    check dev.activeSlot == appBin
    check dev.bootFlagPage31 == 0'u64
    check dev.readerStatus == 4

    assertAllCartridgeProfilesWork(dev)

  test "relock (CMD97*) leaves status=11 blocking test until CMD98* unlocks":
    let chipBin = buildValidChipConfig()
    let assayBin = buildValidAssayConfig()
    let appBin = buildValidAppImage()

    let dev = newFakeDevice(oldVersion = "v1.0.1", newVersion = "v2.0.0", bleMode = true)
    let rec = RecordingTransport(inner: dev, commands: @[])
    runFullUpdateSequence(dev, rec, chipBin, assayBin, appBin, @[],
                          includeEsp = false, relockAfter = true)

    check dev.readerStatus == 11
    let blocked = dev.runCartridgeTest(1, removeAfter = false)
    check not blocked.ok
    check blocked.statusAfterInsert == 11
    check blocked.statusAfterTest == 11

    let proto = newStm32Protocol(dev, initSppCodec())
    waitFor proto.start()
    waitFor proto.unlock(500)
    check dev.readerStatus == 3

    let tr = dev.runCartridgeTest(1)
    check tr.ok
    check tr.statusAfterTest == 8
    check tr.statusAfterRemove == 4
    check dev.readerStatus == 4

  test "missing or corrupt config enters status=7 error state and clears cleanly":
    let dev = newFakeDevice(oldVersion = "v2.0.0", newVersion = "v2.0.0", bleMode = true)
    let proto = newStm32Protocol(dev, initSppCodec())
    waitFor proto.start()
    waitFor proto.unlock(500)

    let trMissing = dev.runCartridgeTest(1)
    check not trMissing.ok
    check trMissing.statusAfterTest == 7
    check trMissing.statusAfterRemove == 4

    # Flash chip config only, with missing matching assay config
    dev.chipSlot = buildValidChipConfig()
    dev.appliedChip = true
    dev.assaySlot = newSeq[byte](Stm32ConfigSize)  # stageCount == 0
    dev.appliedAssay = true
    let trBadAssay = dev.runCartridgeTest(1)
    check not trBadAssay.ok
    check trBadAssay.statusAfterTest == 7
    check trBadAssay.log.contains("assay manager")
    check trBadAssay.statusAfterRemove == 4

  test "Unicorn Cortex-M4F full vendor binary E2E harness (when IPA/payloads present)":
    let hasPayloads = fileExists("app.ipa") or fileExists("metrix.ipa") or dirExists("payloads")
    if hasPayloads and findExe("uv").len > 0 and fileExists("scripts/e2e_unicorn_harness.py"):
      let (output, exitCode) = execCmdEx("uv run --with unicorn python3 scripts/e2e_unicorn_harness.py")
      if exitCode != 0:
        echo output
      check exitCode == 0
      check output.contains("ALL UNICORN E2E FLASH + REBOOT + 4 CLINICAL CARTRIDGE TESTS PASSED")