## In-memory Transport double (native tests only; never compiled to js).
## Supports default verbose huart2 mode, STM32 v2.0.0 BLE huart6 ACK0x mode
## (`bleMode`), and factory v1.0.1 mode (`v101Mode`).
import std/[strutils, json]
import "./asyncshim"
import "./transport"
import "./spp"
import "./constants"

type
  State = enum stIdle, stFw, stAssay, stChip
  FakeDevice* = ref object of Transport
    notify: NotifyCb
    disc: DisconnectCb
    locked: bool
    state: State
    count: int
    applied*: bool
    staged: bool
    oldVersion, newVersion: string
    injectFlashError: bool
    echoCountOverride: int     ## 0 = report the real count
    bleMode: bool              ## true = STM32 huart6 ACK0x + ^...^ wire format
    v101Mode: bool             ## true = v1.0.1 command set (no CMD17/97/98/MOD03)
    espActive: bool
    espBuf: seq[byte]
    writeCount*: int           ## test hook: number of write() calls

proc newFakeDevice*(oldVersion = "2.1.0"; newVersion = "2.2.0";
                    injectFlashError = false; echoCountOverride = 0;
                    bleMode = false; v101Mode = false): FakeDevice =
  FakeDevice(locked: (not v101Mode), state: stIdle, oldVersion: oldVersion,
             newVersion: newVersion, injectFlashError: injectFlashError,
             echoCountOverride: echoCountOverride, bleMode: bleMode,
             v101Mode: v101Mode, espBuf: @[])

proc done(): Future[void] =
  result = newFuture[void]("fake"); result.complete()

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

proc reset(d: FakeDevice) = d.state = stIdle; d.count = 0

proc emitMetaReport(d: FakeDevice) =
  let ver = if d.applied: d.newVersion else: d.oldVersion
  let body =
    "PCBA - SN: B2021226001746\r\n" &
    "Reader - SN: R211123B001425\r\n" &
    "Device Name: Metrix Reader\r\n" &
    "MCU Firmware Version: " & ver & "\r\n" &
    "355 Firmware Version: 2.2.0\r\n" &
    "Chip Config Version: " & ver & "\r\n" &
    "Assay Manager Version: " & ver & "\r\n"
  if d.bleMode:
    d.emitRaw(body)
    d.emitRaw(AckOk)
  else:
    d.emitRaw("Command received: CMD10\r\n" & body & "Device meta data report done!\r\n")

proc complete(d: FakeDevice) =
  let kind = if d.state == stFw: "firmware" else: "config"
  let n = if d.echoCountOverride != 0: d.echoCountOverride else: d.count
  if d.state == stFw:
    d.staged = true
    d.applied = true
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
  d.state = s; d.count = 0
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
    if d.bleMode: d.emitRaw(AckOk) else: d.emit("Unlocked")
  of CmdLock:
    d.locked = true
    if d.bleMode: d.emitRaw(AckOk) else: d.emit("Locked")
  of CmdAppVersion:
    let ver = if d.applied: d.newVersion else: d.oldVersion
    if d.bleMode:
      d.emitRaw("^R211123B001425/" & ver & "/2.2.0/" & ver & "/" & ver & "/822-00011^...\r\n")
      d.emitRaw(AckOk)
    else:
      d.emit($(%*{"mcu_firmware_version": ver}))
  of CmdMetaReport:
    d.emitMetaReport()
  of CmdFirmware: d.startPhase(stFw, MatchPromptFirmware & "...")
  of CmdAssay:    d.startPhase(stAssay, MatchPromptAssay & "...")
  of CmdChip:     d.startPhase(stChip, MatchPromptChip & "...")
  of CmdReboot:
    if d.staged:
      d.applied = true
      d.v101Mode = false
    if d.bleMode: d.emitRaw(AckOk)
    else: d.emitRaw("Command received: CMD04\r\nStarting Firmware Version 2\r\n")
  of CmdModeStandalone, CmdModeStation, CmdModeNormal, CmdModeDebug:
    if d.bleMode: d.emitRaw(AckOk)
    else: d.emit("Current Mode: debug. Mode switched successfully!")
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
      d.emit("v1.0.6")
  elif uuid == Abf5:
    if data.len == 1 and data[0] == EspOtaBegin:
      d.espActive = true; d.espBuf = @[]
    elif data.len == 1 and data[0] == EspOtaEnd:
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
method connect(d: FakeDevice): Future[void] = done()
method disconnect(d: FakeDevice): Future[void] = (if d.disc != nil: d.disc()); done()

proc finishStream*(d: FakeDevice): Future[void] =
  ## Test hook: device observes an incomplete transfer's end.
  if d.state != stIdle and d.count < d.target:
    d.emit("Firmware file is incomplete"); d.reset()
  return done()
