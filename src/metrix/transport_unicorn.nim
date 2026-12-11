## Live HTTP bridge transport to the local ARM Cortex-M4F Unicorn emulator
## (`uv run --with unicorn python3 scripts/e2e_unicorn_harness.py --serve --port 8676`).
## Browser-only (`nim js`).
import std/[asyncjs, json, strutils, base64]
import "./transport"
import "./constants"
import "./spp"
import "./errors"

type
  UnicornBridgeTransport* = ref object of Transport
    baseUrl*: string
    notify: NotifyCb
    disc: DisconnectCb
    bleMode*: bool
    pendingCmd*: string
    rxBuf*: seq[byte]
    rxTarget*: int
    espActive*: bool
    espBuf*: seq[byte]
    lastState*: JsonNode
    onStateChange*: proc() {.closure.}
    onSerialLog*: proc(msg: string) {.closure.}

proc jsFetchJson(url, meth, body: cstring): Future[cstring] {.importjs: """
  (function(u, m, b) {
    var opts = { method: m, headers: {} };
    if (b && m !== 'GET') {
      opts.headers['Content-Type'] = 'application/json';
      opts.body = b;
    }
    return fetch(u, opts).then(function(r) {
      if (!r.ok) { throw new Error('HTTP ' + r.status + ' from ' + u); }
      return r.text();
    });
  })(#, #, #)
""".}

proc newUnicornBridgeTransport*(baseUrl = "http://127.0.0.1:8676"): UnicornBridgeTransport =
  UnicornBridgeTransport(
    baseUrl: baseUrl,
    bleMode: true,
    pendingCmd: "",
    rxBuf: @[],
    rxTarget: 0,
    espActive: false,
    espBuf: @[],
    lastState: newJNull()
  )

proc rxProgress*(t: UnicornBridgeTransport): tuple[stateName: string, got, total: int] =
  if t.pendingCmd.len > 0:
    return (t.pendingCmd, t.rxBuf.len, t.rxTarget)
  if t.espActive:
    return ("ESP32 OTA", t.espBuf.len, max(t.espBuf.len, 1024))
  ("idle", 0, 0)

proc notifyChanged(t: UnicornBridgeTransport) =
  if t.onStateChange != nil:
    t.onStateChange()

proc applyState(t: UnicornBridgeTransport; st: JsonNode) =
  if st.kind == JObject:
    t.lastState = st
    if st.hasKey("ble_mode"):
      t.bleMode = st["ble_mode"].getBool(t.bleMode)
    t.notifyChanged()

proc getJson(t: UnicornBridgeTransport; path: string): Future[JsonNode] {.async.} =
  let txt = await jsFetchJson((t.baseUrl & path).cstring, "GET".cstring, "".cstring)
  result = parseJson($txt)

proc postJson(t: UnicornBridgeTransport; path: string; body: JsonNode): Future[JsonNode] {.async.} =
  let txt = await jsFetchJson((t.baseUrl & path).cstring, "POST".cstring, ($body).cstring)
  result = parseJson($txt)

proc pollState*(t: UnicornBridgeTransport): Future[void] {.async.} =
  let st = await t.getJson("/api/state")
  t.applyState(st)

proc resetSim*(t: UnicornBridgeTransport; bleMode: bool; v101Mode = false): Future[void] {.async.} =
  t.pendingCmd = ""
  t.rxBuf.setLen(0)
  t.rxTarget = 0
  t.espActive = false
  t.espBuf.setLen(0)
  let st = await t.postJson("/api/reset", %*{
    "ble_mode": bleMode,
    "v101_mode": v101Mode
  })
  t.applyState(st)

proc sendBridgeCmd(t: UnicornBridgeTransport; cmd: string; payload: seq[byte] = @[]): Future[void] {.async.} =
  let flag = if t.bleMode: 1 else: 0
  let pB64 = if payload.len > 0: encode(asStr(payload)) else: ""
  let resp = await t.postJson("/api/cmd", %*{
    "cmd": cmd,
    "flag": flag,
    "payload_b64": pB64
  })
  if resp.hasKey("state"):
    t.applyState(resp["state"])
  if t.onSerialLog != nil:
    if resp.hasKey("usb_tx_b64"):
      let usbOut = decode(resp["usb_tx_b64"].getStr("")).strip()
      if usbOut.len > 0:
        t.onSerialLog(usbOut)
    if t.bleMode and resp.hasKey("ble_tx_b64"):
      let bleOut = decode(resp["ble_tx_b64"].getStr("")).strip()
      if bleOut.len > 0:
        t.onSerialLog("[BLE huart6] " & bleOut)
  let txField = if t.bleMode: "ble_tx_b64" else: "usb_tx_b64"
  if resp.hasKey(txField):
    var decoded = decode(resp[txField].getStr(""))
    if payload.len > 0 and t.bleMode and decoded.startsWith(AckPrompt):
      decoded = decoded[AckPrompt.len .. ^1]
    if decoded.len > 0 and t.notify != nil:
      t.notify(toBytes(decoded))

proc runCartridge*(t: UnicornBridgeTransport; sensorId: int; posChs: seq[int];
                   ffdOk, htrOk, peakOk, aduOk, removeAfter: bool): Future[string] {.async.} =
  var chArr = newJArray()
  for c in posChs:
    chArr.add(%c)
  let resp = await t.postJson("/api/cartridge", %*{
    "action": "run",
    "sensor_id": sensorId,
    "positive_channels": chArr,
    "fluidic_fill_ok": ffdOk,
    "heater_ok": htrOk,
    "peak_in_range": peakOk,
    "aducm355_ok": aduOk,
    "remove_after": removeAfter
  })
  if resp.hasKey("state"):
    t.applyState(resp["state"])
  let logOut = if resp.hasKey("log"): resp["log"].getStr("") else: ""
  if t.onSerialLog != nil and logOut.strip().len > 0:
    t.onSerialLog(logOut.strip())
  return logOut

proc removeCartridge*(t: UnicornBridgeTransport): Future[string] {.async.} =
  let resp = await t.postJson("/api/cartridge", %*{"action": "remove"})
  if resp.hasKey("state"):
    t.applyState(resp["state"])
  let logOut = if resp.hasKey("log"): resp["log"].getStr("") else: ""
  if t.onSerialLog != nil and logOut.strip().len > 0:
    t.onSerialLog(logOut.strip())
  return logOut

proc promptForCmd(cmd: string): string =
  case cmd
  of CmdChip: MatchPromptChip
  of CmdAssay: MatchPromptAssay
  of CmdFirmware: MatchPromptFirmware
  else: ""

proc targetForCmd(cmd: string): int =
  case cmd
  of CmdChip, CmdAssay: Stm32ConfigSize
  of CmdFirmware: Stm32AppSize
  else: 0

proc doConnect(t: UnicornBridgeTransport): Future[void] {.async.} =
  try:
    await t.pollState()
  except:
    raise newException(TransportError,
      "Could not connect to emulator at " & t.baseUrl &
      ". Start the emulator with: uv run --with unicorn python3 scripts/e2e_unicorn_harness.py --serve --port 8676")

proc doWrite(t: UnicornBridgeTransport; uuid: cstring; data: seq[byte]): Future[void] {.async.} =
  if uuid == Abf1:
    let isCmd = t.pendingCmd.len == 0 and data.len <= 8 and data.len > 0 and data[^1] == 0x2A'u8
    if isCmd:
      if data.len == 1:
        return
      var cmd = asStr(data)
      cmd.removeSuffix("*")
      if cmd in [CmdChip, CmdAssay, CmdFirmware]:
        let isLocked = t.lastState.kind == JObject and t.lastState{"locked"}.getBool(false) and
                       t.lastState{"versions"}{"mcu"}.getStr("") != "v1.0.1"
        if isLocked:
          await t.sendBridgeCmd(cmd)
        else:
          t.pendingCmd = cmd
          t.rxTarget = targetForCmd(cmd)
          t.rxBuf.setLen(0)
          t.notifyChanged()
          if t.notify != nil:
            if t.bleMode:
              t.notify(toBytes(AckPrompt))
            else:
              t.notify(toBytes("Clean up old firmware*\r\n" & promptForCmd(cmd) & "*"))
      else:
        await t.sendBridgeCmd(cmd)
    elif t.pendingCmd.len > 0:
      t.rxBuf.add(data)
      if t.rxBuf.len >= t.rxTarget:
        let cmd = t.pendingCmd
        let buf = t.rxBuf
        t.pendingCmd = ""
        t.rxBuf.setLen(0)
        t.rxTarget = 0
        await t.sendBridgeCmd(cmd, buf)
      elif (t.rxBuf.len and 16383) < data.len:
        t.notifyChanged()
  elif uuid == Abf3:
    if asStr(data) == CmdEspVersion & "*":
      var espV = "v1.0.6"
      if t.lastState.kind == JObject and t.lastState.hasKey("versions"):
        espV = t.lastState["versions"]{"esp32"}.getStr("v1.0.6")
      if t.notify != nil:
        t.notify(toBytes(espV & "*"))
  elif uuid == Abf5:
    if data.len == 1 and data[0] == EspOtaBegin:
      t.espActive = true
      t.espBuf.setLen(0)
      t.notifyChanged()
    elif data.len == 1 and data[0] == EspOtaEnd:
      let pB64 = if t.espBuf.len > 0: encode(asStr(t.espBuf)) else: ""
      t.espActive = false
      t.espBuf.setLen(0)
      let resp = await t.postJson("/api/cmd", %*{
        "cmd": "ESP_OTA",
        "flag": (if t.bleMode: 1 else: 0),
        "payload_b64": pB64
      })
      if resp.hasKey("state"):
        t.applyState(resp["state"])
      if t.disc != nil:
        t.disc()
  elif uuid == Abf6:
    if data.len > EspOtaHardMax:
      raise newException(TransportError, "ABF6 write " & $data.len & " > 255 (D1)")
    t.espBuf.add(data)

proc doDone(): Future[void] {.async.} =
  discard

method requestDevice*(t: UnicornBridgeTransport): Future[void] = doConnect(t)
method connect*(t: UnicornBridgeTransport): Future[void] = doConnect(t)
method disconnect*(t: UnicornBridgeTransport): Future[void] = doDone()
method write*(t: UnicornBridgeTransport; uuid: cstring; data: seq[byte]; withResponse: bool): Future[void] =
  doWrite(t, uuid, data)
method startNotify*(t: UnicornBridgeTransport; uuid: cstring; cb: NotifyCb): Future[void] =
  if uuid == Abf2:
    t.notify = cb
  doDone()
method onDisconnect*(t: UnicornBridgeTransport; cb: DisconnectCb) = t.disc = cb
method supportsWriteResponse*(t: UnicornBridgeTransport; uuid: cstring): bool = false
method isSerial*(t: UnicornBridgeTransport): bool = not t.bleMode
method cycleBaud*(t: UnicornBridgeTransport): Future[void] = doDone()
