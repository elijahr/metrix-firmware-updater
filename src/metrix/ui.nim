## Thin browser UI (std/dom + std/jsffi). Drives the pure-Nim sequencers.
import std/[dom, jsffi, asyncjs, strutils]
import "./asyncshim"
import "./transport_webble"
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

proc handleConnect(t: WebBleTransport) {.async.} =
  setText("run-error", "")
  let btn = byId("btn-connect")
  jsSetDisabled(btn, true)
  try:
    appendLog("[BLE] Opening browser device chooser...")
    await t.requestDevice()
    appendLog("[BLE] Connecting GATT + discovering 0xABF0 characteristics...")
    await t.connect()
    let name = t.deviceName()
    let wr = t.supportsWriteResponse(Abf1)
    setText("conn-status", "Connected: " & (if name.len > 0: name else: "Metrix Reader"))
    setText("write-mode-info", "ABF1 writeWithResponse=" & $wr & " (D-2). Ready.")
    appendLog("[BLE] Connected to " & (if name.len > 0: name else: "Metrix Reader") & " (ABF1 withResponse=" & $wr & ")")
  except TransportError as e:
    setText("conn-status", "Disconnected")
    setText("run-error", "[TransportError] " & e.msg)
    appendLog("[ERROR:TransportError] " & e.msg)
  except CatchableError as e:
    setText("conn-status", "Disconnected")
    setText("run-error", "[Error] " & e.msg)
    appendLog("[ERROR] " & e.msg)
  finally:
    jsSetDisabled(btn, false)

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
  appendLog("=> BLE01* (ABF3)")
  await t.write(Abf3, toBytes(CmdEspVersion & "*"), false)
  let reply = await proto.expectReply(@["v", "0", "1", "2", "3", "4", "5", "6", "7", "8", "9"], 10000)
  var ver = asStr(reply)
  ver.removeSuffix("*")
  appendLog("[ESP32] Reconnected. Reported ESP32 version: " & ver)

proc handleFlash(t: WebBleTransport) {.async.} =
  setText("file-error", "")
  setText("run-error", "")
  let flashBtn = byId("btn-flash")
  jsSetDisabled(flashBtn, true)
  try:
    # 1. Pre-flight validation of all selected files BEFORE any BLE check/write (§4.1).
    let app = await validateInputIfPresent("file-app", pkStm32App)
    let assay = await validateInputIfPresent("file-assay", pkStm32Config)
    let chip = await validateInputIfPresent("file-chip", pkStm32Config)
    let includeEsp = jsIsChecked(byId("chk-esp32"))
    let esp =
      if includeEsp: await validateInputIfPresent("file-esp32", pkEsp32App)
      else: (false, newSeq[byte](0))

    if not app.present and not assay.present and not chip.present and not esp.present:
      raise newException(PayloadError, "Select at least one firmware payload before flashing")
    if includeEsp and not esp.present:
      raise newException(PayloadError, "ESP32 OTA is checked, but no ESP32 .bin file is selected")

    if t.device.isNil:
      raise newException(TransportError, "Not connected. Click 'Select & Connect Reader' first.")

    let relock = jsIsChecked(byId("chk-relock"))
    let proto = newStm32Protocol(t, initSppCodec())
    proto.log = appendLog

    let confirmCb: ConfirmCb = proc(msg: string): Future[bool] =
      jsShowConfirm(byId("confirm-modal"), byId("confirm-msg"),
                    byId("confirm-yes"), byId("confirm-no"), msg.cstring)

    var ctx = UpdateContext(
      transport: t,
      protocol: proto,
      payloadBytes: @[],
      chunkSize: Abf1ChunkDefault,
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

    if app.present:
      appendLog("[APP] Starting STM32 application update (CMD03)...")
      ctx.payloadBytes = app.bytes
      let res = await runApp(ctx)
      appendLog("[APP] Complete. Version=" & res.newVersion & " relocked=" & $res.relocked)

    if assay.present:
      appendLog("[ASSAY] Starting STM32 assay config update (CMD02)...")
      ctx.payloadBytes = assay.bytes
      ctx.cfgCmd = CmdAssay
      ctx.cfgPrompt = MatchPromptAssay
      let res = await runConfig(ctx)
      appendLog("[ASSAY] Complete. relocked=" & $res.relocked)

    if chip.present:
      appendLog("[CHIP] Starting STM32 chip config update (CMD01)...")
      ctx.payloadBytes = chip.bytes
      ctx.cfgCmd = CmdChip
      ctx.cfgPrompt = MatchPromptChip
      let res = await runConfig(ctx)
      appendLog("[CHIP] Complete. relocked=" & $res.relocked)

    if esp.present:
      appendLog("[ESP32] Starting ESP32 self-OTA LAST (ABF5/ABF6)...")
      ctx.payloadBytes = esp.bytes
      await runEsp32Ota(ctx)
      await verifyEsp32AfterReboot(t)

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
    t.onDisconnect(proc() =
      setText("conn-status", "Disconnected")
      appendLog("[BLE] Disconnected"))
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
  t.onDisconnect(proc() =
    setText("conn-status", "Disconnected")
    appendLog("[BLE] Disconnected"))

  let btnConnect = byId("btn-connect")
  if btnConnect != nil:
    btnConnect.addEventListener("click".cstring, proc(ev: Event) =
      discard handleConnect(t))

  let btnFlash = byId("btn-flash")
  if btnFlash != nil:
    btnFlash.addEventListener("click".cstring, proc(ev: Event) =
      discard handleFlash(t))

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
  wireValidationPreview("file-assay", pkStm32Config)
  wireValidationPreview("file-chip", pkStm32Config)
  wireValidationPreview("file-esp32", pkEsp32App)
