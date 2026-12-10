## In-memory Transport double (native tests only; never compiled to js).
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
    applied: bool
    oldVersion, newVersion: string
    injectFlashError: bool
    echoCountOverride: int     ## 0 = report the real count
    espActive: bool
    espBuf: seq[byte]
    writeCount*: int           ## test hook: number of write() calls

proc newFakeDevice*(oldVersion = "2.1.0"; newVersion = "2.2.0";
                    injectFlashError = false; echoCountOverride = 0): FakeDevice =
  FakeDevice(locked: true, state: stIdle, oldVersion: oldVersion,
             newVersion: newVersion, injectFlashError: injectFlashError,
             echoCountOverride: echoCountOverride, espBuf: @[])

proc done(): Future[void] =
  result = newFuture[void]("fake"); result.complete()

proc emit(d: FakeDevice; msg: string) =
  if d.notify != nil:
    var s = msg
    if not s.endsWith("*"): s.add("*")
    d.notify(toBytes(s))       # tier-1: single packet per message

proc target(d: FakeDevice): int =
  case d.state
  of stFw: Stm32AppSize
  of stAssay, stChip: Stm32ConfigSize
  else: high(int)

proc reset(d: FakeDevice) = d.state = stIdle; d.count = 0

proc complete(d: FakeDevice) =
  let kind = if d.state == stFw: "firmware" else: "config"
  let n = if d.echoCountOverride != 0: d.echoCountOverride else: d.count
  d.emit("Received " & kind & " file size " & $n & " bytes.")
  d.emit(if d.state == stFw: "Firmware updated successfully!" else: "Config updated successfully!")
  if d.state == stFw: d.emit("Boot info updated successfully!")
  d.applied = true
  d.reset()

proc startPhase(d: FakeDevice; s: State; prompt: string) =
  if d.locked: d.emit("Reader is locked"); return
  d.state = s; d.count = 0
  d.emit("Clean up old firmware")
  d.emit(prompt)

proc command(d: FakeDevice; cmd: string) =
  case cmd
  of "CMD98": d.locked = false; d.emit("Unlocked")
  of "CMD97": d.locked = true;  d.emit("Locked")
  of "CMD17":
    d.emit($(%*{"mcu_firmware_version": (if d.applied: d.newVersion else: d.oldVersion)}))
  of "BLE01": d.emit("v1.0.6")
  of "CMD03": d.startPhase(stFw, "Please send new firmware file...")
  of "CMD02": d.startPhase(stAssay, "Please send assay manager configuration file...")
  of "CMD01": d.startPhase(stChip, "Please send chip selection configuration file...")
  else: d.emit("Unknown command " & cmd)

method write(d: FakeDevice; uuid: cstring; data: seq[byte]; wr: bool): Future[void] =
  inc d.writeCount
  if uuid == Abf1:
    let isCmd = d.state == stIdle and data.len <= 8 and data.len > 0 and data[^1] == 0x2a'u8
    if isCmd:
      var s = asStr(data); s.removeSuffix("*"); d.command(s)
    elif d.state != stIdle:
      d.count += data.len
      if d.count > d.target:
        d.emit(if d.state == stFw: "Firmware file size exceeds 192KB" else: "Config exceeds 32KB")
        d.reset()
      elif d.injectFlashError and d.count > d.target div 2:
        d.emit(MatchFlashError); d.reset()
      elif d.count == d.target:
        d.complete()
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
