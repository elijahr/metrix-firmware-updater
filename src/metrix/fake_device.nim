## In-memory Transport double & clinical reader simulator (native tests and browser GUI).
## Supports wired huart2 mode, STM32 v2.0.0 BLE huart6/USART1 ACK0x mode (`bleMode`),
## factory v1.0.1 mode (`v101Mode`), persistent internal flash slots (`activeSlot`,
## `stagingSlot`, `assaySlot`, `chipSlot`, Page 31 `bootFlagPage31`), 3-LED PWM state,
## 3-zone thermal telemetry, SWV/kinetics profiles, and clinical cartridge tests.
import std/[strutils, json, math]
import "./asyncshim"
import "./transport"
import "./spp"
import "./constants"
import "./payloads"

type
  State* = enum stIdle, stFw, stAssay, stChip

  ChannelTelemetry* = object
    channel*: int
    name*: string
    enabled*: bool
    times*: seq[float]
    peakCurrents*: seq[float]
    swvVoltages*: seq[float]
    swvCurrents*: seq[float]
    pr*: float
    ct*: float
    sd*: float
    positive*: bool

  CartridgeSimConfig* = object
    positiveChannels*: set[0..3]
    fluidicFillOk*: bool
    heaterOk*: bool
    peakInRange*: bool
    aducm355Ok*: bool
    removeAfter*: bool

  CartridgeTestResult* = object
    ok*: bool
    sensorId*: int
    chipName*: string
    assayName*: string
    stageCount*: int
    statusAfterInsert*: int
    statusAfterTest*: int
    statusAfterRemove*: int
    resultBitmask*: uint8
    icChannel*: int
    log*: string

  FakeDevice* = ref object of Transport
    notify: NotifyCb
    disc: DisconnectCb
    locked*: bool
    readerStatus*: int         ## 4=READY, 3=SENSOR_LOADED, 2=TESTING, 6=FAIL, 7=ERROR, 8=TEST_DONE, 9=OTA, 11=LOCKED
    sensorId*: int             ## 0 when cartridge slot is empty
    state*: State
    count*: int
    rxBuf: seq[byte]
    applied*: bool
    appliedChip*: bool
    appliedAssay*: bool
    staged*: bool
    bootFlagPage31*: uint64
    chipSlot*: seq[byte]       ## 32 KB @ 0x08078000..0x0807FFFF
    assaySlot*: seq[byte]      ## 32 KB @ 0x08070000..0x08077FFF
    stagingSlot*: seq[byte]    ## 192 KB @ 0x08040000..0x0806FFFF
    activeSlot*: seq[byte]     ## 192 KB @ 0x08010000..0x0803FFFF
    oldVersion, newVersion: string
    injectFlashError*: bool
    echoCountOverride: int     ## 0 = report the real count
    bleMode*: bool             ## true = STM32 BLE ACK0x + ^...^ wire format
    v101Mode*: bool            ## true = v1.0.1 command set (no CMD17/97/98/MOD03)
    espActive*: bool
    espBuf: seq[byte]
    espSlot*: seq[byte]
    espVersionStr*: string
    writeCount*: int           ## test hook: number of write() calls
    resultBitmask*: uint8
    icChannel*: int
    loadedChip*: string
    loadedAssay*: string
    currentStageName*: string
    heaterLeft*, heaterRight*, heaterTop*: float
    heaterLeftTarget*, heaterRightTarget*, heaterTopTarget*: float
    heatersOnTarget*: bool
    channels*: array[4, ChannelTelemetry]
    lastTestLog*: string
    simCfg*: CartridgeSimConfig
    onStateChange*: proc() {.closure.}

proc putU16LE(buf: var seq[byte]; off: int; v: uint16) =
  buf[off] = byte(v and 0xFF'u16)
  buf[off + 1] = byte((v shr 8) and 0xFF'u16)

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

proc buildSyntheticAppImage*(): seq[byte] =
  ## Builds a valid 192 KB STM32 application image passing validatePayload + bootloader SHA-256.
  result = newSeq[byte](Stm32AppSize)
  result.putU32LE(0, 0x2001_C000'u32)  # Initial MSP
  result.putU32LE(4, 0x0802_1D51'u32)  # Thumb Reset_Handler inside 0x08010000..0x0803FFFF
  let codeLen = 0x0002_A000'u32
  result.putU32LE(0x2FFFC, codeLen)
  let digest = sha256(result.toOpenArray(0, int(codeLen) - 1))
  for i in 0 ..< 32:
    result[int(codeLen) + i] = digest[i]

proc putSwvProfile(buf: var seq[byte]; sb: int; swvName: string;
                   startVBits, stopVBits, stepVBits, ampMvU32, freqHz, postU32: uint32) =
  buf.putAscii(sb + 0x60, swvName)
  buf.putU32LE(sb + 0x7C, 0x42C8_0000'u32)  # 100.0
  buf.putU32LE(sb + 0x80, 0x42C8_0000'u32)  # 100.0
  buf.putU32LE(sb + 0x84, 0x42C8_0000'u32)  # 100.0
  buf.putU32LE(sb + 0x88, startVBits)
  buf.putU32LE(sb + 0x8C, stopVBits)
  buf.putU32LE(sb + 0x90, stepVBits)
  buf.putU32LE(sb + 0x94, ampMvU32)
  buf.putU32LE(sb + 0x98, freqHz)
  buf.putU32LE(sb + 0x9C, postU32)

proc putAssayStage(buf: var seq[byte]; recOff, stIdx: int; name: string;
                   durBits, topBits, lrBits: uint32;
                   waitLock, recFlag: byte;
                   ivlBits, slopeBits, endBits: uint32;
                   chMask, methByte, swvMode, swvEndEn: byte;
                   swvName: string;
                   startVBits, stopVBits, stepVBits, ampMvU32, freqHz, postU32: uint32) =
  let sb = recOff + 0x80 + stIdx * 0xA0
  buf.putAscii(sb, name)
  buf.putU32LE(sb + 0x20, durBits)
  buf.putU32LE(sb + 0x24, topBits)
  buf.putU32LE(sb + 0x28, lrBits)
  buf.putU32LE(sb + 0x2C, lrBits)
  buf[sb + 0x30] = waitLock
  buf[sb + 0x31] = recFlag
  buf.putU16LE(sb + 0x32, uint16(ivlBits and 0xFFFF'u32))
  buf.putU16LE(sb + 0x34, uint16((ivlBits shr 16) and 0xFFFF'u32))
  buf.putU16LE(sb + 0x36, uint16(slopeBits and 0xFFFF'u32))
  buf.putU16LE(sb + 0x38, uint16((slopeBits shr 16) and 0xFFFF'u32))
  buf.putU16LE(sb + 0x3A, uint16(endBits and 0xFFFF'u32))
  buf.putU16LE(sb + 0x3C, uint16((endBits shr 16) and 0xFFFF'u32))
  buf[sb + 0x3E] = chMask
  buf[sb + 0x3F] = methByte
  buf[sb + 0x40] = swvMode
  buf[sb + 0x41] = swvEndEn
  buf.putSwvProfile(sb, swvName, startVBits, stopVBits, stepVBits, ampMvU32, freqHz, postU32)

proc buildSyntheticAssayConfig*(ver = "v2.0.0-gen2.2"): seq[byte] =
  ## Builds a valid 32 KB assay manager table with full runnable stage descriptors
  ## compatible with both FakeDevice and real STM32 ARM firmware in Unicorn.
  result = newSeq[byte](Stm32ConfigSize)
  const
    DfltBits = 0x746C_6664'u32  # "dflt"
    SwvStartFF = 0xC416_0000'u32  # -600.0
    SwvStartScan = 0xC3FA_0000'u32 # -500.0
    SwvStopScan = 0x42C8_0000'u32  # 100.0
  let specs = [
    ("bs1-2heater_4stage", 4'u8, 0x0F'u8),
    ("bs3-2heater_1stage", 1'u8, 0x00'u8),
    ("bs6-2heater_4stage", 4'u8, 0x09'u8),
    ("bs7-2heater_4stage", 4'u8, 0x09'u8)
  ]
  for i, item in specs:
    let off = i * 0x800
    let mask = item[2]
    result.putAscii(off, item[0])
    result[off + 0x40] = item[1]
    result.putAscii(off + 0x41, ver)
    if item[1] == 1'u8:
      result.putAssayStage(off, 0, "stage1-FF", 0x4270_0000'u32, DfltBits, DfltBits,
        0, 0, 0x40A0_0000'u32, 0x3D0F_5C29'u32, 0'u32,
        0x00'u8, 2'u8, 2'u8, 0'u8, "fluidfill_swv_v2",
        SwvStartFF, 0'u32, 0x4248_0000'u32, 0xFFFF_FDA8'u32, 1'u32, 0'u32)
    else:
      result.putAssayStage(off, 0, "stage1-FF", 0x4120_0000'u32, DfltBits, DfltBits,
        1, 1, 0x40A0_0000'u32, 0x3D0F_5C29'u32, 0'u32,
        mask, 2'u8, 2'u8, 0'u8, "fluidfill_swv_v2",
        SwvStartFF, 0'u32, 0x4248_0000'u32, 0xFFFF_FDA8'u32, 1'u32, 0'u32)
      result.putAssayStage(off, 1, "stage2-preheat", 0x42B4_0000'u32, DfltBits, 0x4266_0000'u32,
        1, 1, 0x40A0_0000'u32, 0x3D0F_5C29'u32, 0'u32,
        0x00'u8, 2'u8, 2'u8, 0'u8, "fluidfill_swv_v2",
        SwvStartFF, 0'u32, 0x4248_0000'u32, 0xFFFF_FDA8'u32, 1'u32, 0'u32)
      result.putAssayStage(off, 2, "stage3-prescan", 0x4334_0000'u32, DfltBits, 0x4266_0000'u32,
        0, 0, 0x4140_0000'u32, 0x4000_0000'u32, 0x430C_0000'u32,
        mask, 1'u8, 1'u8, 0'u8, "prescan_swv_v2",
        SwvStartScan, SwvStopScan, 0x40A0_0000'u32, 0xFFFF_FE0C'u32, 200'u32, 0x0100_0000'u32)
      result.putAssayStage(off, 3, "stage4-main", 0x447F_0000'u32, DfltBits, 0x4287_0000'u32,
        0, 0, 0x41A0_0000'u32, 0x4000_0000'u32, 0x430C_0000'u32,
        mask, 1'u8, 1'u8, 1'u8, "normal_swv_v2",
        SwvStartScan, SwvStopScan, 0x40A0_0000'u32, 0xFFFF_FE0C'u32, 200'u32, 0x0100_0000'u32)

proc putChipChannel(buf: var seq[byte]; base, ch: int; name: string;
                    dropThreshBits, minIdxBits, sdThreshBits, minPeakBits: uint32) =
  let chOff = base + 0x40 + ch * 0x40
  buf[chOff] = 1'u8
  buf.putAscii(chOff + 1, name)
  buf.putU32LE(chOff + 0x20, dropThreshBits)
  buf.putU32LE(chOff + 0x24, minIdxBits)
  buf.putU16LE(chOff + 0x2A, uint16(sdThreshBits and 0xFFFF'u32))
  buf.putU16LE(chOff + 0x2C, uint16((sdThreshBits shr 16) and 0xFFFF'u32))
  buf.putU16LE(chOff + 0x2E, 0x0000'u16)
  buf.putU16LE(chOff + 0x30, 0x40E0'u16)   # 7.0
  buf.putU32LE(chOff + 0x34, minPeakBits)  # 2.0
  buf.putU32LE(chOff + 0x38, 0x4188_0000'u32) # 17.0
  buf.putU16LE(chOff + 0x3C, 7'u16)
  buf.putU16LE(chOff + 0x3E, 220'u16)

proc buildSyntheticChipConfig*(ver = "v2.0.0-gen2.2"): seq[byte] =
  ## Builds a valid 32 KB chip selection table mapping IDs 1, 3, 6, 7 and CH0..CH3 thresholds.
  result = newSeq[byte](Stm32ConfigSize)
  let slots = [
    (1, "COVID FLU",  "bs1-2heater_4stage", @[(0, "tc2", 0x3EB3_3333'u32, 0x4130_0000'u32, 0x3DB8_51EC'u32),
                                              (1, "flua", 0x3EB3_3333'u32, 0x4130_0000'u32, 0x3DCC_CCCD'u32),
                                              (2, "flub", 0x3EB3_3333'u32, 0x4130_0000'u32, 0x3DCC_CCCD'u32),
                                              (3, "ms2", 0'u32, 0x41A0_0000'u32, 0x3DCC_CCCD'u32)]),
    (3, "DEMO",       "bs3-2heater_1stage", @[(0, "tc2", 0x3EB3_3333'u32, 0x4130_0000'u32, 0x3DB8_51EC'u32),
                                              (3, "ms2", 0'u32, 0x41A0_0000'u32, 0x3DCC_CCCD'u32)]),
    (6, "COVID 510K", "bs6-2heater_4stage", @[(0, "tc2", 0x3EB3_3333'u32, 0x4130_0000'u32, 0x3DB8_51EC'u32),
                                              (3, "ms2", 0'u32, 0x41A0_0000'u32, 0x3DCC_CCCD'u32)]),
    (7, "COVID",      "bs7-2heater_4stage", @[(0, "n6+o4", 0x3E19_999A'u32, 0x41A0_0000'u32, 0x3DCC_CCCD'u32),
                                              (3, "r18s", 0x3E4C_CCCD'u32, 0x41C8_0000'u32, 0x3DCC_CCCD'u32)])
  ]
  for item in slots:
    let base = item[0] * 0x400
    result[base] = 1'u8
    result.putAscii(base + 1, item[1])
    for chSpec in item[3]:
      result.putChipChannel(base, chSpec[0], chSpec[1], chSpec[2], chSpec[3], chSpec[4], 0x4000_0000'u32)
    result.putAscii(base + 0x240, "hyperCT4")
    result.putAscii(base + 0x280, item[2])
    result[base + 0x2C0] = 3'u8
    result.putAscii(base + 0x300, ver)

proc buildSyntheticEspImage*(): seq[byte] =
  ## Builds a minimal valid ESP32 app image (0xE9 magic).
  result = newSeq[byte](1024)
  result[0] = EspMagic
  result[1] = 5'u8

proc defaultCartridgeSimConfig*(): CartridgeSimConfig =
  CartridgeSimConfig(
    positiveChannels: {0, 3},
    fluidicFillOk: true,
    heaterOk: true,
    peakInRange: true,
    aducm355Ok: true,
    removeAfter: false
  )

proc defaultChannels(): array[4, ChannelTelemetry] =
  let chNames = ["tc2", "flua", "flub", "ms2"]
  for i in 0 ..< 4:
    result[i] = ChannelTelemetry(
      channel: i,
      name: chNames[i],
      enabled: true,
      times: @[],
      peakCurrents: @[],
      swvVoltages: @[],
      swvCurrents: @[]
    )

proc newFakeDevice*(oldVersion = "2.1.0"; newVersion = "2.2.0";
                    injectFlashError = false; echoCountOverride = 0;
                    bleMode = false; v101Mode = false): FakeDevice =
  let initLocked = not v101Mode
  FakeDevice(
    locked: initLocked,
    readerStatus: (if initLocked: 11 else: 4),
    sensorId: 0,
    state: stIdle,
    rxBuf: @[],
    chipSlot: newSeq[byte](0),
    assaySlot: newSeq[byte](0),
    stagingSlot: newSeq[byte](0),
    activeSlot: newSeq[byte](0),
    oldVersion: oldVersion,
    newVersion: newVersion,
    injectFlashError: injectFlashError,
    echoCountOverride: echoCountOverride,
    bleMode: bleMode,
    v101Mode: v101Mode,
    espBuf: @[],
    espSlot: @[],
    espVersionStr: "v1.0.6",
    icChannel: 3,
    heaterLeft: 25.0,
    heaterRight: 25.0,
    heaterTop: 25.0,
    heaterLeftTarget: 25.0,
    heaterRightTarget: 25.0,
    heaterTopTarget: 25.0,
    channels: defaultChannels(),
    simCfg: defaultCartridgeSimConfig()
  )

proc notifyChanged(d: FakeDevice) =
  if d.onStateChange != nil:
    d.onStateChange()

proc done(): Future[void] {.async.} =
  discard

{.push warning[UnreachableCode]: off.}
proc failFuture(msg: string): Future[void] {.async.} =
  raise newException(ValueError, msg)
{.pop.}

proc readFlashAscii(buf: seq[byte]; off, maxLen: int): string =
  if off < 0 or off >= buf.len:
    return ""
  let limit = min(buf.len, off + maxLen)
  result = ""
  for i in off ..< limit:
    let b = buf[i]
    if b == 0'u8 or b == 0xFF'u8:
      break
    if b < 0x20'u8 or b > 0x7E'u8:
      return ""
    result.add(char(b))

proc currentMcuVer*(d: FakeDevice): string =
  if d.applied: d.newVersion else: d.oldVersion

proc currentChipVer*(d: FakeDevice): string =
  if d.appliedChip:
    let s = readFlashAscii(d.chipSlot, 0x0700, 32)
    return if s.len > 0: s else: d.newVersion
  return d.oldVersion

proc currentAssayVer*(d: FakeDevice): string =
  if d.appliedAssay:
    let s = readFlashAscii(d.assaySlot, 0x0041, 32)
    return if s.len > 0: s else: d.newVersion
  return d.oldVersion

proc bootFlag*(d: FakeDevice): uint64 =
  d.bootFlagPage31

proc target*(d: FakeDevice): int =
  case d.state
  of stFw: Stm32AppSize
  of stAssay, stChip: Stm32ConfigSize
  else: high(int)

proc rxProgress*(d: FakeDevice): tuple[stateName: string, got, total: int] =
  let name = case d.state
    of stIdle: "idle"
    of stFw: "CMD03 (STM32 App)"
    of stAssay: "CMD02 (Assay Mgr)"
    of stChip: "CMD01 (Chip Cfg)"
  let tot = if d.state == stIdle: 0 else: d.target()
  (name, d.count, tot)

proc emit(d: FakeDevice; msg: string) =
  if d.notify != nil:
    var s = msg
    if not s.endsWith("*"): s.add("*")
    d.notify(toBytes(s))

proc emitRaw(d: FakeDevice; msg: string) =
  if d.notify != nil:
    d.notify(toBytes(msg))

proc reset(d: FakeDevice) =
  let wasTransfer = d.state != stIdle
  d.state = stIdle
  d.count = 0
  d.rxBuf.setLen(0)
  if wasTransfer:
    d.readerStatus = (if d.locked: 11 else: (if d.sensorId != 0: 3 else: 4))
  d.notifyChanged()

proc resetDevice*(d: FakeDevice; bleMode = d.bleMode; v101Mode = d.v101Mode) =
  ## Cold-resets volatile RAM, heaters, channels, and LED/status state while keeping flash slots.
  d.bleMode = bleMode
  d.v101Mode = v101Mode
  d.locked = not v101Mode
  d.readerStatus = (if d.locked: 11 else: 4)
  d.sensorId = 0
  d.state = stIdle
  d.count = 0
  d.rxBuf.setLen(0)
  d.espActive = false
  d.espBuf.setLen(0)
  d.resultBitmask = 0'u8
  d.loadedChip = ""
  d.loadedAssay = ""
  d.currentStageName = ""
  d.heaterLeft = 25.0
  d.heaterRight = 25.0
  d.heaterTop = 25.0
  d.heaterLeftTarget = 25.0
  d.heaterRightTarget = 25.0
  d.heaterTopTarget = 25.0
  d.heatersOnTarget = false
  d.channels = defaultChannels()
  d.lastTestLog = ""
  d.notifyChanged()

proc emitMetaReport(d: FakeDevice) =
  let ver = d.currentMcuVer()
  let chipV = d.currentChipVer()
  let assayV = d.currentAssayVer()
  let body =
    "PCBA - SN: B0000000001234\r\n" &
    "Reader - SN: R000000B001234\r\n" &
    "Device Name: Metrix Reader\r\n" &
    "MCU Firmware Version: " & ver & "\r\n" &
    "355 Firmware Version: 2.2.0\r\n" &
    "Chip Config Version: " & chipV & "\r\n" &
    "Assay Manager Version: " & assayV & "\r\n"
  if d.bleMode:
    d.emitRaw(body)
    d.emitRaw(AckOk)
  else:
    d.emitRaw("Command received: CMD10\r\n" & body & "Device meta data report done!\r\n")

proc complete(d: FakeDevice) =
  let kind = if d.state == stFw: "firmware" else: "config"
  let n = if d.echoCountOverride != 0: d.echoCountOverride else: d.count
  case d.state
  of stFw:
    d.stagingSlot = d.rxBuf
    d.staged = true
    d.bootFlagPage31 = 1'u64
  of stAssay:
    d.assaySlot = d.rxBuf
    d.appliedAssay = true
  of stChip:
    d.chipSlot = d.rxBuf
    d.appliedChip = true
  of stIdle:
    discard
  if d.bleMode:
    if d.echoCountOverride != 0 and d.echoCountOverride != d.target:
      d.emitRaw(if d.state == stFw: MatchOversizeFw else: MatchOversizeCfg)
    else:
      d.emitRaw(AckOk)
  else:
    d.emit("Received " & kind & " file size " & $n & " bytes.")
    d.emit(if d.state == stFw: "Firmware updated successfully!" else: "Config updated successfully!")
    if d.state == stFw: d.emit("Boot info updated successfully!")
  d.reset()

proc startPhase(d: FakeDevice; s: State; prompt: string) =
  if d.locked and not d.v101Mode:
    d.emit("Reader is locked")
    return
  d.state = s; d.count = 0; d.rxBuf.setLen(0)
  d.readerStatus = 9
  d.notifyChanged()
  if d.bleMode:
    d.emitRaw(AckPrompt)
  else:
    d.emit("Clean up old firmware")
    d.emit(prompt)

proc command(d: FakeDevice; cmd: string) =
  if d.v101Mode and cmd in [CmdUnlock, CmdLock, CmdAppVersion,
                            CmdModeStandalone, CmdModeStation, CmdModeNormal, CmdModeDebug]:
    if d.bleMode:
      d.emitRaw(AckUnknown)
    else:
      d.emitRaw("Command received: " & cmd & "\r\nUnknown OTA request\r\n")
    return

  case cmd
  of CmdUnlock:
    d.locked = false
    d.readerStatus = (if d.sensorId != 0: 3 else: 4)
    if d.bleMode: d.emitRaw(AckOk) else: d.emit("Unlocked")
  of CmdLock:
    d.locked = true
    d.readerStatus = 11
    if d.bleMode: d.emitRaw(AckOk) else: d.emit("Locked")
  of CmdAppVersion:
    let ver = d.currentMcuVer()
    let chipV = d.currentChipVer()
    let assayV = d.currentAssayVer()
    if d.bleMode:
      d.emitRaw("^R000000B001234/" & ver & "/2.2.0/" & chipV & "/" & assayV & "/822-00011^...\r\n")
      d.emitRaw(AckOk)
    else:
      d.emit($(%*{
        "mcu_firmware_version": ver,
        "chip_config_version": chipV,
        "assay_manager_version": assayV
      }))
  of CmdMetaReport:
    d.emitMetaReport()
  of CmdFirmware: d.startPhase(stFw, MatchPromptFirmware & "...")
  of CmdAssay:    d.startPhase(stAssay, MatchPromptAssay & "...")
  of CmdChip:     d.startPhase(stChip, MatchPromptChip & "...")
  of CmdReboot:
    if d.staged and d.bootFlagPage31 == 1'u64:
      d.activeSlot = d.stagingSlot
      d.applied = true
      d.bootFlagPage31 = 0'u64
      d.v101Mode = false
    d.locked = false
    d.readerStatus = 4
    d.sensorId = 0
    d.resultBitmask = 0'u8
    if d.bleMode: d.emitRaw(AckOk)
    else: d.emitRaw("Command received: CMD04\r\nStarting Firmware Version 2\r\n")
  of CmdModeStandalone, CmdModeStation, CmdModeNormal, CmdModeDebug:
    let reqStatus =
      if cmd == CmdModeStation: 11
      elif cmd == CmdModeNormal: 3
      else: 4
    if d.readerStatus != reqStatus:
      if d.bleMode:
        d.emitRaw(AckFlashErr)
      else:
        d.emitRaw("Cannot switch mode now. Current status: " & $d.readerStatus &
                  ", required status: " & $reqStatus & "\r\n")
    else:
      d.locked = (reqStatus == 11)
      if not d.bleMode:
        d.emit("Current Mode: debug. Mode switched successfully!")
  else:
    if d.bleMode: d.emitRaw(AckUnknown) else: d.emit("Unknown OTA request: " & cmd)
  d.notifyChanged()

method write(d: FakeDevice; uuid: cstring; data: seq[byte]; wr: bool): Future[void] =
  inc d.writeCount
  if uuid == Abf1:
    let isCmd = d.state == stIdle and data.len <= 8 and data.len > 0 and data[^1] == 0x2a'u8
    if isCmd:
      if data.len == 1:
        return done() # RX flush '*'
      var s = asStr(data); s.removeSuffix("*"); d.command(s)
    elif d.state != stIdle:
      d.count += data.len
      d.rxBuf.add(data)
      if d.count > d.target:
        d.emit(if d.state == stFw: "Firmware file size exceeds 192KB" else: "Config exceeds 32KB")
        d.reset()
      elif d.injectFlashError and d.count > d.target div 2:
        if d.bleMode: d.emitRaw(AckFlashErr) else: d.emit(MatchFlashError)
        d.reset()
      elif d.count == d.target:
        d.complete()
      elif (d.count and 8191) < data.len:
        d.notifyChanged()
  elif uuid == Abf3:
    if asStr(data) == CmdEspVersion & "*":
      d.emit(d.espVersionStr)
  elif uuid == Abf5:
    if data.len == 1 and data[0] == EspOtaBegin:
      d.espActive = true; d.espBuf = @[]
      d.notifyChanged()
    elif data.len == 1 and data[0] == EspOtaEnd:
      if d.espBuf.len > 0 and d.espBuf[0] == EspMagic:
        d.espSlot = d.espBuf
        d.espVersionStr = "v1.0.6"
      if d.disc != nil: d.disc()          # reboot on success AND failure (D7)
      d.espActive = false
      d.notifyChanged()
  elif uuid == Abf6:
    if data.len > EspOtaHardMax:
      return failFuture("ABF6 write " & $data.len & " > 255 (D1)")
    d.espBuf.add(data)
  return done()

method startNotify(d: FakeDevice; uuid: cstring; cb: NotifyCb): Future[void] =
  if uuid == Abf2: d.notify = cb
  return done()
method onDisconnect(d: FakeDevice; cb: DisconnectCb) = d.disc = cb
method supportsWriteResponse(d: FakeDevice; uuid: cstring): bool = false
method isSerial*(d: FakeDevice): bool = not d.bleMode
method connect(d: FakeDevice): Future[void] = done()
method disconnect(d: FakeDevice): Future[void] = (if d.disc != nil: d.disc()); done()

proc finishStream*(d: FakeDevice): Future[void] =
  ## Test hook: device observes an incomplete transfer's end.
  if d.state != stIdle and d.count < d.target:
    d.emit("Firmware file is incomplete"); d.reset()
  return done()

proc computeLedsRgb*(d: FakeDevice; tick: int): array[3, array[3, int]] =
  ## Returns hardware PWM CCR values (0..1000, 0.75 blue scale) matching STM32 `0x0801C32C`.
  let phase50 = tick mod 50
  if d.state != stIdle or d.espActive or d.readerStatus == 9:
    if phase50 >= 25:
      return [[0, 0, 0], [1000, 0, 750], [0, 0, 0]]
    return [[0, 0, 0], [0, 0, 0], [0, 0, 0]]

  case d.readerStatus
  of 4: # STANDBY -> dim steady white on Center LED 1
    result = [[0, 0, 0], [200, 200, 150], [0, 0, 0]]
  of 2, 3: # TESTING / INSERTED -> 3-LED chase wave
    let maxVal = if d.readerStatus == 2: 1000.0 else: 450.0
    let phase = float(phase50) * (2.0 * PI / 50.0)
    for i in 0 ..< 3:
      let w = 0.5 * (1.0 + sin(phase - float(i) * 0.9))
      let v = int(round(maxVal * w * w))
      result[i] = [v, v, (v * 3) div 4]
  of 6: # TEST_FAILED -> LED 0 + LED 2 blink Red
    if phase50 >= 25:
      result = [[1000, 0, 0], [0, 0, 0], [1000, 0, 0]]
  of 7: # ERROR -> LED 0 Red + LED 2 Magenta blink
    if phase50 < 25:
      result = [[1000, 0, 0], [0, 0, 0], [1000, 0, 750]]
  of 11: # STATION_LOCKED -> dark until unlocked/status change
    discard
  of 8: # TEST_FINISHED -> decode _result_bitmask
    if d.resultBitmask == 0'u8:
      return [[1000, 0, 750], [0, 0, 0], [1000, 0, 750]]
    var targetColors: seq[array[3, int]] = @[]
    for ch in 0 ..< 4:
      if ch != d.icChannel and (d.resultBitmask and (1'u8 shl ch)) != 0'u8:
        case ch
        of 0: targetColors.add([1000, 0, 0])     # Red (COVID)
        of 1: targetColors.add([0, 0, 750])      # Blue (Flu A)
        of 2: targetColors.add([1000, 500, 0])   # Orange (Flu B)
        else: targetColors.add([0, 1000, 0])     # Green
    if targetColors.len == 0:
      if (d.resultBitmask and (1'u8 shl d.icChannel)) != 0'u8:
        result = [[0, 1000, 0], [0, 0, 0], [0, 0, 0]] # Negative -> Green on LED 0
      else:
        result = [[1000, 0, 750], [0, 0, 0], [1000, 0, 750]]
    else:
      let idx = (tick div 25) mod targetColors.len
      result = [[0, 0, 0], [0, 0, 0], targetColors[idx]]
  else:
    discard

proc insertCartridge*(d: FakeDevice; sensorId: int): int =
  ## Simulates 0x08011ecc debounce when inserting a cartridge (`sensorId` 1..31).
  ## When station-locked (`readerStatus == 11`), cartridge detection is suppressed.
  d.sensorId = sensorId
  if sensorId != 0 and d.readerStatus == 4:
    d.readerStatus = 3
  d.notifyChanged()
  return d.readerStatus

proc removeCartridge*(d: FakeDevice): int =
  ## Simulates 0x08011ecc debounce when removing a cartridge.
  d.sensorId = 0
  if d.readerStatus in [2, 3, 6, 7, 8, 9]:
    d.readerStatus = 4
    d.resultBitmask = 0'u8
    d.currentStageName = ""
    d.heaterLeft = 25.0
    d.heaterRight = 25.0
    d.heaterTop = 25.0
    d.heaterLeftTarget = 25.0
    d.heaterRightTarget = 25.0
    d.heaterTopTarget = 25.0
    d.heatersOnTarget = false
  d.notifyChanged()
  return d.readerStatus

proc populateChannelWaveforms(d: FakeDevice; slotBase: int; cfg: CartridgeSimConfig) =
  let defaultNames = ["tc2", "flua", "flub", "ms2"]
  for ch in 0 ..< 4:
    let chOff = slotBase + 0x40 + ch * 0x40
    var chName = ""
    if chOff + 32 <= d.chipSlot.len and d.chipSlot[chOff] != 0'u8:
      chName = readFlashAscii(d.chipSlot, chOff + 1, 30)
    if chName.len == 0:
      chName = defaultNames[ch]

    let isPos = ch in cfg.positiveChannels
    var swvV = newSeq[float](121)
    var swvI = newSeq[float](121)
    let peakH =
      if (not cfg.peakInRange) and ch == 0: 180.0
      elif isPos: 18.0
      else: 48.0
    for i in 0 ..< 121:
      swvV[i] = -500.0 + 5.0 * float(i)
      let x = (float(i) - 60.0) / 10.0
      swvI[i] = 2.0 + 0.01 * float(i) + peakH * exp(-(x * x))

    var tPts = newSeq[float](52)
    var pPts = newSeq[float](52)
    let dropIdx = 20.0 + float(ch) * 2.0
    for k in 0 ..< 52:
      tPts[k] = 6.0 * float(k)
      if isPos:
        pPts[k] = 15.0 + 35.0 / (1.0 + exp((float(k) - dropIdx) / 2.5))
      else:
        pPts[k] = 48.0 + 1.5 * sin(float(k) * 0.25)

    let prVal = if not cfg.peakInRange and ch == 0: 180.0 elif isPos: 0.72 else: 0.05
    let ctVal = if isPos: 120.0 + float(ch) * 12.0 else: 0.0
    let sdVal = if isPos: 0.06 else: 0.01

    d.channels[ch] = ChannelTelemetry(
      channel: ch,
      name: chName,
      enabled: true,
      times: tPts,
      peakCurrents: pPts,
      swvVoltages: swvV,
      swvCurrents: swvI,
      pr: prVal,
      ct: ctVal,
      sd: sdVal,
      positive: isPos and cfg.peakInRange
    )

proc runCartridgeTest*(d: FakeDevice; sensorId: int; cfg: CartridgeSimConfig): CartridgeTestResult =
  ## Simulates STM32 main loop + runTest (0x0801e160 / 0x0801e470) using the
  ## currently flashed `chipSlot` (0x08078000) and `assaySlot` (0x08070000).
  d.simCfg = cfg
  result.sensorId = sensorId
  let stInsert = d.insertCartridge(sensorId)
  result.statusAfterInsert = stInsert
  if stInsert == 11:
    result.statusAfterTest = 11
    result.statusAfterRemove = d.readerStatus
    result.log = "Blocked by station lock (status=11)"
    d.lastTestLog = result.log
    d.notifyChanged()
    return
  if stInsert != 3:
    result.statusAfterTest = d.readerStatus
    result.statusAfterRemove = d.readerStatus
    result.log = "Cannot start test in status " & $stInsert
    d.lastTestLog = result.log
    d.notifyChanged()
    return

  if d.chipSlot.len != Stm32ConfigSize:
    d.readerStatus = 7
    result.statusAfterTest = 7
    result.statusAfterRemove = (if cfg.removeAfter: d.removeCartridge() else: 7)
    result.log = "Error: Failed to load sensor configuration..."
    d.lastTestLog = result.log
    d.notifyChanged()
    return

  let slotBase = sensorId * 0x400
  if slotBase + 0x340 > d.chipSlot.len or d.chipSlot[slotBase] != 1'u8:
    d.readerStatus = 7
    result.statusAfterTest = 7
    result.statusAfterRemove = (if cfg.removeAfter: d.removeCartridge() else: 7)
    result.log = "Error: Sensor is not recognized..."
    d.lastTestLog = result.log
    d.notifyChanged()
    return

  let chipName = readFlashAscii(d.chipSlot, slotBase + 1, 63)
  let assayName = readFlashAscii(d.chipSlot, slotBase + 0x280, 64)
  let chipVer = readFlashAscii(d.chipSlot, slotBase + 0x300, 64)
  let icCh = int(d.chipSlot[slotBase + 0x2C0])
  d.icChannel = (if icCh in 0..3: icCh else: 3)
  result.chipName = chipName
  result.icChannel = d.icChannel

  if chipName.len == 0 or assayName.len == 0 or chipVer.len == 0:
    d.readerStatus = 7
    result.statusAfterTest = 7
    result.statusAfterRemove = (if cfg.removeAfter: d.removeCartridge() else: 7)
    result.log = "Error: Failed to load sensor configuration..."
    d.lastTestLog = result.log
    d.notifyChanged()
    return

  if d.assaySlot.len != Stm32ConfigSize:
    d.readerStatus = 7
    result.statusAfterTest = 7
    result.statusAfterRemove = (if cfg.removeAfter: d.removeCartridge() else: 7)
    result.log = "Error: Failed to load assay manager..."
    d.lastTestLog = result.log
    d.notifyChanged()
    return

  var stageCount = 0
  var foundAssay = false
  for i in 0 ..< 16:
    let off = i * 0x800
    let recName = readFlashAscii(d.assaySlot, off, 64)
    if recName == assayName:
      let sc = int(d.assaySlot[off + 0x40])
      if sc >= 1 and sc <= 12:
        stageCount = sc
        foundAssay = true
      break

  if not foundAssay:
    d.readerStatus = 7
    result.statusAfterTest = 7
    result.statusAfterRemove = (if cfg.removeAfter: d.removeCartridge() else: 7)
    result.log = "Error: Failed to load assay manager..."
    d.lastTestLog = result.log
    d.notifyChanged()
    return

  d.loadedChip = chipName
  d.loadedAssay = assayName
  result.assayName = assayName
  result.stageCount = stageCount
  d.readerStatus = 2

  if not cfg.fluidicFillOk:
    d.currentStageName = "stage1-FF"
    d.heatersOnTarget = false
    d.readerStatus = 6
    d.resultBitmask = 0'u8
    result.ok = false
    result.statusAfterTest = 6
    result.statusAfterRemove = (if cfg.removeAfter: d.removeCartridge() else: 6)
    result.log = "Sensor configuration and assay manager successfully loaded -> " &
                 chipName & " / " & assayName & " -> Fluidic fill detection failed (status=6)"
    d.lastTestLog = result.log
    d.notifyChanged()
    return

  if not cfg.heaterOk:
    d.currentStageName = "stage2-preheat"
    d.heaterLeftTarget = 57.5
    d.heaterRightTarget = 57.5
    d.heaterTopTarget = 55.0
    d.heaterLeft = 25.0
    d.heaterRight = 25.0
    d.heaterTop = 25.0
    d.heatersOnTarget = false
    d.readerStatus = 6
    d.resultBitmask = 0'u8
    result.ok = false
    result.statusAfterTest = 6
    result.statusAfterRemove = (if cfg.removeAfter: d.removeCartridge() else: 6)
    result.log = "Sensor configuration and assay manager successfully loaded -> " &
                 chipName & " / " & assayName & " -> Heater failed to reach target (status=6)"
    d.lastTestLog = result.log
    d.notifyChanged()
    return

  if stageCount == 1:
    # Matches real STM32 DEMO assay (`bs3-2heater_1stage`, ch_mask=0x00, 0 SWV scans -> status=6)
    d.currentStageName = "stage1-FF"
    d.heaterLeftTarget = 25.0
    d.heaterRightTarget = 25.0
    d.heaterTopTarget = 25.0
    d.heaterLeft = 25.0
    d.heaterRight = 25.0
    d.heaterTop = 25.0
    d.heatersOnTarget = true
    d.channels = defaultChannels()
    d.readerStatus = 6
    d.resultBitmask = 0'u8
    result.ok = false
    result.statusAfterTest = 6
    result.statusAfterRemove = (if cfg.removeAfter: d.removeCartridge() else: 6)
    result.log = "Sensor configuration and assay manager successfully loaded -> " &
                 chipName & " / " & assayName & " (1 stages) -> Ch " & $d.icChannel &
                 " does not have enough measure data -> Testing finished"
    d.lastTestLog = result.log
    d.notifyChanged()
    return

  d.currentStageName = "stage4-main"
  d.heaterLeftTarget = 67.5
  d.heaterRightTarget = 67.5
  d.heaterTopTarget = 65.0
  d.heaterLeft = 67.5
  d.heaterRight = 67.5
  d.heaterTop = 65.0
  d.heatersOnTarget = true

  if not cfg.aducm355Ok:
    d.readerStatus = 7
    d.resultBitmask = 0'u8
    result.ok = false
    result.statusAfterTest = 7
    result.statusAfterRemove = (if cfg.removeAfter: d.removeCartridge() else: 7)
    result.log = "Error: ADuCM355 failed during SWV scan (status=7)"
    d.lastTestLog = result.log
    d.notifyChanged()
    return

  d.populateChannelWaveforms(slotBase, cfg)
  if not cfg.peakInRange:
    d.readerStatus = 7
    d.resultBitmask = 0'u8
    result.ok = false
    result.statusAfterTest = 7
    result.statusAfterRemove = (if cfg.removeAfter: d.removeCartridge() else: 7)
    result.log = "Sensor configuration and assay manager successfully loaded -> " &
                 chipName & " / " & assayName & " -> Error: SWV peak 180.0 uA out of range (status=7)"
    d.lastTestLog = result.log
    d.notifyChanged()
    return

  var mask = 0'u8
  var chLines: seq[string] = @[]
  for ch in 0 ..< 4:
    if ch in cfg.positiveChannels:
      mask = mask or (1'u8 shl ch)
    let c = d.channels[ch]
    let posTag = if c.positive: " is positive" else: ""
    chLines.add("Channel " & $ch & " data: PR: " & $c.pr & ", CT: " & $c.ct & ", SD: " & $c.sd & posTag)

  d.resultBitmask = mask
  d.readerStatus = 8
  result.ok = true
  result.resultBitmask = mask
  result.statusAfterTest = 8
  result.statusAfterRemove = (if cfg.removeAfter: d.removeCartridge() else: 8)
  result.log = "Sensor configuration and assay manager successfully loaded -> " &
               chipName & " / " & assayName & " (" & $stageCount & " stages)\n" &
               chLines.join("\n") &
               "\nResult calling finished (mask=0x" & toHex(int(mask), 2) & ") -> Testing finished"
  d.lastTestLog = result.log
  d.notifyChanged()

proc runCartridgeTest*(d: FakeDevice; sensorId: int; removeAfter = true): CartridgeTestResult =
  var cfg = d.simCfg
  cfg.removeAfter = removeAfter
  d.runCartridgeTest(sensorId, cfg)
