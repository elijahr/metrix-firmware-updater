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
  # Matches real STM32 firmware verified in Unicorn: DEMO (sid=3, 1 stage) takes 0 SWV scans -> status 6.
  let expected = [
    (1, "COVID FLU",  "bs1-2heater_4stage", 4, 8, true),
    (3, "DEMO",       "bs3-2heater_1stage", 1, 6, false),
    (6, "COVID 510K", "bs6-2heater_4stage", 4, 8, true),
    (7, "COVID",      "bs7-2heater_4stage", 4, 8, true)
  ]
  for item in expected:
    let tr = dev.runCartridgeTest(item[0])
    check tr.ok == item[5]
    check tr.chipName == item[1]
    check tr.assayName == item[2]
    check tr.stageCount == item[3]
    check tr.statusAfterInsert == 3
    check tr.statusAfterTest == item[4]
    check tr.statusAfterRemove == 4
    check dev.readerStatus == 4
    check dev.sensorId == 0

suite "E2E emulator flash, version verify, and post-update clinical tests":
  test "BLE full 4-target flash (CMD01->CMD02->CMD03/04->ESP32) verifies slots and runs all 4 clinical tests cleanly without MOD03*":
    let chipBin = buildSyntheticChipConfig()
    let assayBin = buildSyntheticAssayConfig()
    let appBin = buildSyntheticAppImage()
    let espBin = buildSyntheticEspImage()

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
    let chipBin = buildSyntheticChipConfig()
    let assayBin = buildSyntheticAssayConfig()
    let appBin = buildSyntheticAppImage()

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
    let chipBin = buildSyntheticChipConfig()
    let assayBin = buildSyntheticAssayConfig()
    let appBin = buildSyntheticAppImage()

    let dev = newFakeDevice(oldVersion = "v1.0.1", newVersion = "v2.0.0", bleMode = true)
    let rec = RecordingTransport(inner: dev, commands: @[])
    runFullUpdateSequence(dev, rec, chipBin, assayBin, appBin, @[],
                          includeEsp = false, relockAfter = true)

    check dev.readerStatus == 11
    check dev.computeLedsRgb(0) == [[0, 0, 0], [0, 0, 0], [0, 0, 0]]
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
    check dev.computeLedsRgb(0) == [[0, 0, 0], [200, 200, 150], [0, 0, 0]]

  test "clinical result bitmasks, SWV/kinetics waveforms, sensor fault injection, and PWM LEDs":
    let dev = newFakeDevice(oldVersion = "v2.0.0", newVersion = "v2.0.0", bleMode = true)
    dev.locked = false
    dev.readerStatus = 4
    dev.chipSlot = buildSyntheticChipConfig()
    dev.assaySlot = buildSyntheticAssayConfig()
    dev.appliedChip = true
    dev.appliedAssay = true

    let outcomes: array[5, (set[0..3], uint8, array[3, array[3, int]])] = [
      ({3},    0x08'u8, [[0, 1000, 0], [0, 0, 0], [0, 0, 0]]),
      ({0, 3}, 0x09'u8, [[0, 0, 0], [0, 0, 0], [1000, 0, 0]]),
      ({1, 3}, 0x0A'u8, [[0, 0, 0], [0, 0, 0], [0, 0, 750]]),
      ({2, 3}, 0x0C'u8, [[0, 0, 0], [0, 0, 0], [1000, 500, 0]]),
      ({},     0x00'u8, [[1000, 0, 750], [0, 0, 0], [1000, 0, 750]])
    ]
    for item in outcomes:
      var cfg = defaultCartridgeSimConfig()
      cfg.positiveChannels = item[0]
      cfg.removeAfter = false
      let tr = dev.runCartridgeTest(1, cfg)
      check tr.ok
      check tr.resultBitmask == item[1]
      check dev.readerStatus == 8
      check dev.computeLedsRgb(0) == item[2]
      check dev.channels[0].swvVoltages.len == 121
      check dev.channels[0].times.len == 52
      check dev.channels[0].positive == (0 in item[0])
      discard dev.removeCartridge()
      check dev.readerStatus == 4

    # Multi-positive {0, 1, 3} -> Red on tick 0, Blue on tick 25
    var coCfg = defaultCartridgeSimConfig()
    coCfg.positiveChannels = {0, 1, 3}
    let trCo = dev.runCartridgeTest(1, coCfg)
    check trCo.ok and trCo.resultBitmask == 0x0B'u8
    check dev.computeLedsRgb(0) == [[0, 0, 0], [0, 0, 0], [1000, 0, 0]]
    check dev.computeLedsRgb(25) == [[0, 0, 0], [0, 0, 0], [0, 0, 750]]
    discard dev.removeCartridge()

    # Fluidic fill fail -> status 6 -> LED 0+2 Red blink on tick 25
    var ffdCfg = defaultCartridgeSimConfig()
    ffdCfg.fluidicFillOk = false
    let trFfd = dev.runCartridgeTest(1, ffdCfg)
    check not trFfd.ok and trFfd.statusAfterTest == 6
    check dev.computeLedsRgb(25) == [[1000, 0, 0], [0, 0, 0], [1000, 0, 0]]
    discard dev.removeCartridge()

    # Heater fail -> status 6 -> heaters not on target
    var htrCfg = defaultCartridgeSimConfig()
    htrCfg.heaterOk = false
    let trHtr = dev.runCartridgeTest(1, htrCfg)
    check not trHtr.ok and trHtr.statusAfterTest == 6
    check not dev.heatersOnTarget
    discard dev.removeCartridge()

    # SWV peak > 140 uA -> status 7 -> LED 0 Red + LED 2 Magenta on tick 0
    var pkCfg = defaultCartridgeSimConfig()
    pkCfg.peakInRange = false
    let trPk = dev.runCartridgeTest(1, pkCfg)
    check not trPk.ok and trPk.statusAfterTest == 7
    check dev.channels[0].swvCurrents[60] > 140.0
    check dev.computeLedsRgb(0) == [[1000, 0, 0], [0, 0, 0], [1000, 0, 750]]
    discard dev.removeCartridge()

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
    dev.chipSlot = buildSyntheticChipConfig()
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