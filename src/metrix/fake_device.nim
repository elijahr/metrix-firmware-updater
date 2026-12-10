## In-memory Transport double (native tests only; never compiled to js).
## Supports wired huart2 mode, STM32 v2.0.0 BLE huart6/USART1 ACK0x mode (`bleMode`),
## factory v1.0.1 mode (`v101Mode`), persistent internal flash slots (`activeSlot`,
## `stagingSlot`, `assaySlot`, `chipSlot`, Page 31 `bootFlagPage31`), and post-update
## clinical cartridge test simulation (`runCartridgeTest`).
import std/[strutils, json]
import "./asyncshim"
import "./transport"
import "./spp"
import "./constants"

type
  State = enum stIdle, stFw, stAssay, stChip
  CartridgeTestResult* = object
    ok*: bool
    sensorId*: int
    chipName*: string
    assayName*: string
    stageCount*: int
    statusAfterInsert*: int
    statusAfterTest*: int
    statusAfterRemove*: int
    log*: string

  FakeDevice* = ref object of Transport
    notify: NotifyCb
    disc: DisconnectCb
    locked: bool
    readerStatus*: int         ## 4=READY, 3=SENSOR_LOADED, 2=TESTING, 7=ERROR, 8=TEST_DONE, 11=LOCKED
    sensorId*: int             ## 0 when cartridge slot is empty
    state: State
    count: int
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
    injectFlashError: bool
    echoCountOverride: int     ## 0 = report the real count
    bleMode: bool              ## true = STM32 BLE ACK0x + ^...^ wire format
    v101Mode: bool             ## true = v1.0.1 command set (no CMD17/97/98/MOD03)
    espActive: bool
    espBuf: seq[byte]
    espSlot*: seq[byte]
    espVersionStr*: string
    writeCount*: int           ## test hook: number of write() calls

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
    espVersionStr: "v1.0.6"
  )

proc done(): Future[void] =
  result = newFuture[void]("fake"); result.complete()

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

proc currentMcuVer(d: FakeDevice): string =
  if d.applied: d.newVersion else: d.oldVersion

proc currentChipVer(d: FakeDevice): string =
  if d.appliedChip:
    let s = readFlashAscii(d.chipSlot, 0x0700, 32)
    return if s.len > 0: s else: d.newVersion
  return d.oldVersion

proc currentAssayVer(d: FakeDevice): string =
  if d.appliedAssay:
    let s = readFlashAscii(d.assaySlot, 0x0041, 32)
    return if s.len > 0: s else: d.newVersion
  return d.oldVersion

proc emit(d: FakeDevice; msg: string) =
  if d.notify != nil:
    var s = msg
    if not s.endsWith("*"): s.add("*")
    d.notify(toBytes(s))

proc emitRaw(d: FakeDevice; msg: string) =
  if d.notify != nil:
    d.notify(toBytes(msg))

proc target(d: FakeDevice): int =
  case d.state
  of stFw: Stm32AppSize
  of stAssay, stChip: Stm32ConfigSize
  else: high(int)

proc reset(d: FakeDevice) =
  d.state = stIdle
  d.count = 0
  d.rxBuf.setLen(0)

proc emitMetaReport(d: FakeDevice) =
  let ver = d.currentMcuVer()
  let chipV = d.currentChipVer()
  let assayV = d.currentAssayVer()
  let body =
    "PCBA - SN: B2021226001746\r\n" &
    "Reader - SN: R211123B001425\r\n" &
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
      d.emitRaw("^R211123B001425/" & ver & "/2.2.0/" & chipV & "/" & assayV & "/822-00011^...\r\n")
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
  elif uuid == Abf3:
    if asStr(data) == CmdEspVersion & "*":
      d.emit(d.espVersionStr)
  elif uuid == Abf5:
    if data.len == 1 and data[0] == EspOtaBegin:
      d.espActive = true; d.espBuf = @[]
    elif data.len == 1 and data[0] == EspOtaEnd:
      if d.espBuf.len > 0 and d.espBuf[0] == EspMagic:
        d.espSlot = d.espBuf
        d.espVersionStr = "v1.0.6"
      if d.disc != nil: d.disc()          # reboot on success AND failure (D7)
      d.espActive = false
  elif uuid == Abf6:
    if data.len > EspOtaHardMax:
      result = newFuture[void]("fake.abf6")
      result.fail(newException(ValueError, "ABF6 write " & $data.len & " > 255 (D1)"))
      return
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

proc insertCartridge*(d: FakeDevice; sensorId: int): int =
  ## Simulates 0x08011ecc debounce when inserting a cartridge (`sensorId` 1..31).
  ## When station-locked (`readerStatus == 11`), cartridge detection is suppressed.
  d.sensorId = sensorId
  if sensorId != 0 and d.readerStatus == 4:
    d.readerStatus = 3
  return d.readerStatus

proc removeCartridge*(d: FakeDevice): int =
  ## Simulates 0x08011ecc debounce when removing a cartridge.
  d.sensorId = 0
  if d.readerStatus in [2, 3, 6, 7, 8, 9]:
    d.readerStatus = 4
  return d.readerStatus

proc runCartridgeTest*(d: FakeDevice; sensorId: int; removeAfter = true): CartridgeTestResult =
  ## Simulates STM32 main loop + runTest (0x0801e160 / 0x0801e470) using the
  ## currently flashed `chipSlot` (0x08078000) and `assaySlot` (0x08070000).
  result.sensorId = sensorId
  let stInsert = d.insertCartridge(sensorId)
  result.statusAfterInsert = stInsert
  if stInsert == 11:
    result.statusAfterTest = 11
    result.statusAfterRemove = d.readerStatus
    result.log = "Blocked by station lock (status=11)"
    return
  if stInsert != 3:
    result.statusAfterTest = d.readerStatus
    result.statusAfterRemove = d.readerStatus
    result.log = "Cannot start test in status " & $stInsert
    return

  if d.chipSlot.len != Stm32ConfigSize:
    d.readerStatus = 7
    result.statusAfterTest = 7
    result.statusAfterRemove = (if removeAfter: d.removeCartridge() else: 7)
    result.log = "Error: Failed to load sensor configuration..."
    return

  let slotBase = sensorId * 0x400
  if slotBase + 0x340 > d.chipSlot.len or d.chipSlot[slotBase] != 1'u8:
    d.readerStatus = 7
    result.statusAfterTest = 7
    result.statusAfterRemove = (if removeAfter: d.removeCartridge() else: 7)
    result.log = "Error: Sensor is not recognized..."
    return

  let chipName = readFlashAscii(d.chipSlot, slotBase + 1, 63)
  let assayName = readFlashAscii(d.chipSlot, slotBase + 0x280, 64)
  let chipVer = readFlashAscii(d.chipSlot, slotBase + 0x300, 64)
  result.chipName = chipName

  if chipName.len == 0 or assayName.len == 0 or chipVer.len == 0:
    d.readerStatus = 7
    result.statusAfterTest = 7
    result.statusAfterRemove = (if removeAfter: d.removeCartridge() else: 7)
    result.log = "Error: Failed to load sensor configuration..."
    return

  if d.assaySlot.len != Stm32ConfigSize:
    d.readerStatus = 7
    result.statusAfterTest = 7
    result.statusAfterRemove = (if removeAfter: d.removeCartridge() else: 7)
    result.log = "Error: Failed to load assay manager..."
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
    result.statusAfterRemove = (if removeAfter: d.removeCartridge() else: 7)
    result.log = "Error: Failed to load assay manager..."
    return

  result.assayName = assayName
  result.stageCount = stageCount
  d.readerStatus = 2
  d.readerStatus = 8
  result.ok = true
  result.statusAfterTest = 8
  result.statusAfterRemove = (if removeAfter: d.removeCartridge() else: 8)
  result.log = "Sensor configuration and assay manager successfully loaded -> " &
               chipName & " / " & assayName & " (" & $stageCount &
               " stages) -> Testing finished"
