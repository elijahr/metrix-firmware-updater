## Thin browser UI (std/dom + std/jsffi). Drives the pure-Nim sequencers over
## either Web Bluetooth (ABF0..ABF6) or USB-C Web Serial (STM32 USART2).
import std/[dom, jsffi, asyncjs, json]
import "./asyncshim"
import "./transport"
import "./transport_webble"
import "./transport_webserial"
import "./protocol"
import "./spp"
import "./payloads"
import "./sequencers"
import "./errors"
import "./constants"

const
  DefaultPace256Ms = 22
  DefaultPromptMs = 15000
  DefaultSizeEchoMs = 10000
  DefaultSuccessMs = 15000
  DefaultVersionPollMs = 30000
  DefaultVersionStepMs = 1500
  DefaultRebootGraceMs = 4000

type
  UiApp = ref object
    ble: WebBleTransport
    usb: WebSerialTransport
    active: Transport
    isConnected: bool
    isUsbMode: bool

proc jsHasFile(el: Element): bool {.importjs: "Boolean((function(e){ return e && e.files && e.files.length > 0; })(#))".}
proc jsReadFileUint8(el: Element): Future[JsObject] {.importjs: "#.files[0].arrayBuffer().then(function(b){ return new Uint8Array(b); })".}
proc jsUint8Len(arr: JsObject): int {.importjs: "#.length".}
proc jsUint8Get(arr: JsObject; idx: int): byte {.importjs: "#[#]".}
proc jsIsChecked(el: Element): bool {.importjs: "Boolean((function(e){ return e && e.checked; })(#))".}
proc jsSetDisabled(el: Element; v: bool) {.importjs: "(function(e, d){ if (e) e.disabled = d; })(#, #)".}
proc jsScrollBottom(el: Element) {.importjs: "(function(e){ if (e) e.scrollTop = e.scrollHeight; })(#)".}
proc jsShowConfirm(modalEl, msgEl, yesBtn, noBtn: Element; text: cstring): Future[bool] {.importjs: """
  (function(m, t, y, n, txt){
    return new Promise(function(resolve){
      t.textContent = txt;
      m.style.display = 'flex';
      function cleanup(ans){
        m.style.display = 'none';
        y.removeEventListener('click', onYes);
        n.removeEventListener('click', onNo);
        resolve(ans);
      }
      function onYes(){ cleanup(true); }
      function onNo(){ cleanup(false); }
      y.addEventListener('click', onYes);
      n.addEventListener('click', onNo);
    });
  })(#, #, #, #, #)
""".}

proc byId(id: string): Element = document.getElementById(id.cstring)

proc appendLog(line: string) =
  let el = byId("log")
  if el != nil:
    el.textContent = ($el.textContent & line & "\n").cstring
    jsScrollBottom(el)

proc setText(id, txt: string) =
  let el = byId(id)
  if el != nil: el.textContent = txt.cstring

proc readInputBytes(id: string): Future[seq[byte]] {.async.} =
  let el = byId(id)
  if el == nil or not jsHasFile(el):
    return newSeq[byte](0)
  var arr: JsObject
  try:
    arr = await jsReadFileUint8(el)
  except:
    raise newException(PayloadError, "Failed to read file from #" & id & ": " & getCurrentExceptionMsg())
  let n = jsUint8Len(arr)
  var buf = newSeq[byte](n)
  for i in 0 ..< n:
    buf[i] = jsUint8Get(arr, i)
  return buf

proc validateInputIfPresent(id: string; kind: PayloadKind): Future[tuple[present: bool, bytes: seq[byte]]] {.async.} =
  let el = byId(id)
  if el == nil or not jsHasFile(el):
    return (false, newSeq[byte](0))
  let bytes = await readInputBytes(id)
  discard validatePayload(kind, bytes)
  return (true, bytes)

proc attachDisconnectHandler(app: UiApp) =
  let cap = app
  app.active.onDisconnect(proc() =
    cap.isConnected = false
    setText("conn-status", "Disconnected")
    appendLog(if cap.isUsbMode: "[USB] Disconnected" else: "[BLE] Disconnected"))

proc probeDeviceInfo(app: UiApp) {.async.} =
  if not app.isConnected or app.active == nil:
    raise newException(TransportError, "Not connected. Connect via Bluetooth or USB-C first.")
  let proto = newStm32Protocol(app.active, initSppCodec())
  proto.log = appendLog
  await proto.start()
  await proto.flushRx()
  if app.isUsbMode:
    await proto.enableDebugMode()
  let v = await proto.version(8000)
  var espV = ""
  if not app.isUsbMode:
    try:
      espV = await proto.espVersion(3000)
    except CatchableError:
      espV = ""
  let sn = v{"reader_sn"}.getStr("?")
  let mcu = v{"mcu_firmware_version"}.getStr("?")
  let s355 = v{"aducm355_version"}.getStr("?")
  let chip = v{"chip_config_version"}.getStr("?")
  let assay = v{"assay_manager_version"}.getStr("?")
  var summary = "Reader SN: " & sn & " | MCU FW: " & mcu &
                " | 355 FW: " & s355 & " | Chip Config: " & chip &
                " | Assay Mgr: " & assay
  if espV.len > 0:
    summary.add(" | ESP32 BLE: " & espV)
  setText("device-info", summary)
  appendLog("[INFO] " & summary)

proc handleProbe(app: UiApp) {.async.} =
  setText("run-error", "")
  let btn = byId("btn-probe")
  jsSetDisabled(btn, true)
  try:
    await app.probeDeviceInfo()
  except CatchableError as e:
    setText("run-error", "[ProbeError] " & e.msg)
    appendLog("[ERROR:Probe] " & e.msg)
  finally:
    jsSetDisabled(btn, false)

proc handleConnectBle(app: UiApp) {.async.} =
  setText("run-error", "")
  setText("device-info", "")
  let btn = byId("btn-connect")
  let usbBtn = byId("btn-connect-usb")
  jsSetDisabled(btn, true)
  jsSetDisabled(usbBtn, true)
  try:
    if app.isConnected and app.active != nil:
      await app.active.disconnect()
      app.isConnected = false
    appendLog("[BLE] Opening browser device chooser...")
    await app.ble.requestDevice()
    appendLog("[BLE] Connecting GATT + discovering 0xABF0 characteristics...")
    await app.ble.connect()
    app.active = app.ble
    app.isUsbMode = false
    app.isConnected = true
    app.attachDisconnectHandler()
    let name = app.ble.deviceName()
    let wr = app.ble.supportsWriteResponse(Abf1)
    setText("conn-status", "BLE: " & (if name.len > 0: name else: "Metrix Reader"))
    appendLog("[BLE] Connected to " & (if name.len > 0: name else: "Metrix Reader") &
              " (ABF1 withResponse=" & $wr & ")")
    try:
      await app.probeDeviceInfo()
    except CatchableError as e:
      appendLog("[WARN] Auto-probe skipped: " & e.msg)
  except TransportError as e:
    app.isConnected = false
    setText("conn-status", "Disconnected")
    setText("run-error", "[TransportError] " & e.msg)
    appendLog("[ERROR:TransportError] " & e.msg)
  except CatchableError as e:
    app.isConnected = false
    setText("conn-status", "Disconnected")
    setText("run-error", "[Error] " & e.msg)
    appendLog("[ERROR] " & e.msg)
  finally:
    jsSetDisabled(btn, false)
    jsSetDisabled(usbBtn, false)

proc handleConnectUsb(app: UiApp) {.async.} =
  setText("run-error", "")
  setText("device-info", "")
  let btn = byId("btn-connect")
  let usbBtn = byId("btn-connect-usb")
  jsSetDisabled(btn, true)
  jsSetDisabled(usbBtn, true)
  try:
    if app.isConnected and app.active != nil:
      await app.active.disconnect()
      app.isConnected = false
    appendLog("[USB] Opening browser serial port chooser (select USB Serial / CH340)...")
    await app.usb.requestDevice()
    appendLog("[USB] Probing STM32 USART2 (460800 -> 115200 8N1)...")
    await app.usb.connect()
    app.active = app.usb
    app.isUsbMode = true
    app.isConnected = true
    app.attachDisconnectHandler()
    let label = app.usb.deviceName()
    setText("conn-status", "USB-C: " & label & " @ " & $app.usb.baudRate & " baud")
    appendLog("[USB] Connected to " & label & " at " & $app.usb.baudRate & " 8N1")
    try:
      await app.probeDeviceInfo()
    except CatchableError as e:
      appendLog("[WARN] Auto-probe skipped: " & e.msg)
  except TransportError as e:
    app.isConnected = false
    setText("conn-status", "Disconnected")
    setText("run-error", "[TransportError] " & e.msg)
    appendLog("[ERROR:TransportError] " & e.msg)
  except CatchableError as e:
    app.isConnected = false
    setText("conn-status", "Disconnected")
    setText("run-error", "[Error] " & e.msg)
    appendLog("[ERROR] " & e.msg)
  finally:
    jsSetDisabled(btn, false)
    jsSetDisabled(usbBtn, false)

proc verifyEsp32AfterReboot(t: WebBleTransport) {.async.} =
  appendLog("[ESP32] Waiting reboot grace (" & $DefaultRebootGraceMs & " ms) before reconnect...")
  await sleepMs(DefaultRebootGraceMs)
  let deadline = nowMs() + 30000.0
  var reconnected = false
  while nowMs() < deadline:
    try:
      await t.connect()
      reconnected = true
      break
    except CatchableError:
      await sleepMs(1000)
  if not reconnected:
    raise newException(TransportError, "Could not reconnect after ESP32 reboot within 30s")
  let proto = newStm32Protocol(t, initSppCodec())
  proto.log = appendLog
  await proto.start()
  let ver = await proto.espVersion(10000)
  appendLog("[ESP32] Reconnected. Reported ESP32 version: " & ver)

proc handleFlash(app: UiApp) {.async.} =
  setText("file-error", "")
  setText("run-error", "")
  let flashBtn = byId("btn-flash")
  jsSetDisabled(flashBtn, true)
  try:
    # 1. Pre-flight validation of all selected files BEFORE any BLE/USB check or write (§4.1).
    let appPayload = await validateInputIfPresent("file-app", pkStm32App)
    let assay = await validateInputIfPresent("file-assay", pkStm32AssayConfig)
    let chip = await validateInputIfPresent("file-chip", pkStm32ChipConfig)
    let includeEsp = jsIsChecked(byId("chk-esp32"))
    let esp =
      if includeEsp: await validateInputIfPresent("file-esp32", pkEsp32App)
      else: (false, newSeq[byte](0))

    if not appPayload.present and not assay.present and not chip.present and not esp.present:
      raise newException(PayloadError, "Select at least one firmware payload before flashing")
    if includeEsp and not esp.present:
      raise newException(PayloadError, "ESP32 OTA is checked, but no ESP32 .bin file is selected")
    if includeEsp and app.isUsbMode:
      raise newException(PayloadError,
        "ESP32 BLE OTA (ABF5/ABF6) requires a Bluetooth connection; USB-C connects directly to the STM32")

    if not app.isConnected or app.active == nil:
      raise newException(TransportError, "Not connected. Connect via Bluetooth or USB-C first.")

    let relock = jsIsChecked(byId("chk-relock"))
    let proto = newStm32Protocol(app.active, initSppCodec())
    proto.log = appendLog

    let confirmCb: ConfirmCb = proc(msg: string): Future[bool] =
      jsShowConfirm(byId("confirm-modal"), byId("confirm-msg"),
                    byId("confirm-yes"), byId("confirm-no"), msg.cstring)

    var ctx = UpdateContext(
      transport: app.active,
      protocol: proto,
      payloadBytes: @[],
      chunkSize: (if app.isUsbMode: 128 else: Abf1ChunkDefault),
      pace256Ms: DefaultPace256Ms,
      confirm: confirmCb,
      log: appendLog,
      relock: relock,
      cfgCmd: "",
      cfgPrompt: "",
      tPrompt: DefaultPromptMs,
      tSizeEcho: DefaultSizeEchoMs,
      tSuccess: DefaultSuccessMs,
      tVersionPoll: DefaultVersionPollMs,
      tVersionStep: DefaultVersionStepMs
    )

    if chip.present:
      appendLog("[CHIP] Starting STM32 chip config update (CMD01 -> 0x08078000)...")
      ctx.payloadBytes = chip.bytes
      ctx.cfgCmd = CmdChip
      ctx.cfgPrompt = MatchPromptChip
      ctx.relock = relock and not assay.present and not appPayload.present
      let res = await runConfig(ctx)
      appendLog("[CHIP] Complete. relocked=" & $res.relocked)

    if assay.present:
      appendLog("[ASSAY] Starting STM32 assay config update (CMD02 -> 0x08070000)...")
      ctx.payloadBytes = assay.bytes
      ctx.cfgCmd = CmdAssay
      ctx.cfgPrompt = MatchPromptAssay
      ctx.relock = relock and not appPayload.present
      let res = await runConfig(ctx)
      appendLog("[ASSAY] Complete. relocked=" & $res.relocked)

    if appPayload.present:
      appendLog("[APP] Starting STM32 application update (CMD03 -> staging 0x08040000)...")
      ctx.payloadBytes = appPayload.bytes
      ctx.relock = relock
      let res = await runApp(ctx)
      appendLog("[APP] Complete. Version=" & res.newVersion & " relocked=" & $res.relocked)
      appendLog("[APP] Note: If the reader was on v1.0.1 or the version did not change automatically after CMD04*, unplug USB-C power, wait 2 seconds, plug it back in, and click Re-Probe Version.")

    if esp.present:
      appendLog("[ESP32] Starting ESP32 self-OTA LAST (ABF5/ABF6)...")
      ctx.payloadBytes = esp.bytes
      await runEsp32Ota(ctx)
      await verifyEsp32AfterReboot(app.ble)
      app.isConnected = true

    appendLog("[DONE] All selected updates finished cleanly.")
  except PayloadError as e:
    setText("file-error", "[PayloadError] " & e.msg)
    appendLog("[ERROR:PayloadError] " & e.msg)
  except SizeMismatch as e:
    setText("run-error", "[SizeMismatch] " & e.msg)
    appendLog("[ERROR:SizeMismatch] " & e.msg)
  except FlashError as e:
    setText("run-error", "[FlashError] " & e.msg)
    appendLog("[ERROR:FlashError] " & e.msg)
  except TimeoutError as e:
    setText("run-error", "[TimeoutError] " & e.msg)
    appendLog("[ERROR:TimeoutError] " & e.msg)
  except UnexpectedReply as e:
    setText("run-error", "[UnexpectedReply] " & e.msg)
    appendLog("[ERROR:UnexpectedReply] " & e.msg)
  except TransportError as e:
    setText("run-error", "[TransportError] " & e.msg)
    appendLog("[ERROR:TransportError] " & e.msg)
  except UpdaterError as e:
    setText("run-error", "[UpdaterError] " & e.msg)
    appendLog("[ERROR:UpdaterError] " & e.msg)
  except CatchableError as e:
    setText("run-error", "[Error] " & e.msg)
    appendLog("[ERROR] " & e.msg)
  finally:
    if app.active != nil:
      app.attachDisconnectHandler()
    jsSetDisabled(flashBtn, false)

proc wireValidationPreview(id: string; kind: PayloadKind) =
  let el = byId(id)
  if el != nil:
    el.addEventListener("change".cstring, proc(ev: Event) =
      proc checkOne() {.async.} =
        setText("file-error", "")
        try:
          discard await validateInputIfPresent(id, kind)
        except PayloadError as e:
          setText("file-error", "[PayloadError] " & e.msg)
      discard checkOne())

proc startUi*(t: WebBleTransport) =
  let app = UiApp(ble: t, usb: newWebSerialTransport(), active: nil,
                  isConnected: false, isUsbMode: false)

  let btnConnect = byId("btn-connect")
  if btnConnect != nil:
    btnConnect.addEventListener("click".cstring, proc(ev: Event) =
      discard handleConnectBle(app))

  let btnUsb = byId("btn-connect-usb")
  if btnUsb != nil:
    btnUsb.addEventListener("click".cstring, proc(ev: Event) =
      discard handleConnectUsb(app))

  let btnProbe = byId("btn-probe")
  if btnProbe != nil:
    btnProbe.addEventListener("click".cstring, proc(ev: Event) =
      discard handleProbe(app))

  let btnFlash = byId("btn-flash")
  if btnFlash != nil:
    btnFlash.addEventListener("click".cstring, proc(ev: Event) =
      discard handleFlash(app))

  let btnClear = byId("btn-clear-log")
  if btnClear != nil:
    btnClear.addEventListener("click".cstring, proc(ev: Event) =
      setText("log", ""))

  let chkEsp = byId("chk-esp32")
  let fileEsp = byId("file-esp32")
  if chkEsp != nil and fileEsp != nil:
    chkEsp.addEventListener("change".cstring, proc(ev: Event) =
      jsSetDisabled(fileEsp, not jsIsChecked(chkEsp)))

  wireValidationPreview("file-app", pkStm32App)
  wireValidationPreview("file-assay", pkStm32AssayConfig)
  wireValidationPreview("file-chip", pkStm32ChipConfig)
  wireValidationPreview("file-esp32", pkEsp32App)
