## Browser UI & Live Emulator Controls (std/dom + std/jsffi).
## Drives the pure-Nim sequencers over Web Bluetooth, USB-C Web Serial,
## or the Live ARM Cortex-M4F Unicorn emulator (http://127.0.0.1:8676).
import std/[dom, jsffi, asyncjs, json, strutils]
import "./asyncshim"
import "./transport"
import "./transport_webble"
import "./transport_webserial"
import "./transport_unicorn"
import "./protocol"
import "./spp"
import "./payloads"
import "./sequencers"
import "./errors"
import "./constants"
import "./diagnostics"

const
  DefaultPace256Ms = 22
  BleAbf1Pace256Ms = 50
  DefaultPromptMs = 15000
  DefaultSizeEchoMs = 10000
  DefaultSuccessMs = 15000
  DefaultVersionPollMs = 30000
  DefaultVersionStepMs = 1500
  DefaultRebootGraceMs = 4000
  ChanColors = ["#ef4444", "#3b82f6", "#f59e0b", "#22c55e"]

type
  SimBackend = enum sbNone, sbUnicorn

  UiChannelTelemetry = object
    channel: int
    name: string
    enabled: bool
    swvVoltages: seq[float]
    swvCurrents: seq[float]
    times: seq[float]
    peakCurrents: seq[float]
    pr: float
    ct: float
    sd: float
    positive: bool

  UiApp = ref object
    ble: WebBleTransport
    usb: WebSerialTransport
    unicorn: UnicornBridgeTransport
    active: Transport
    backend: SimBackend
    isConnected: bool
    isUsbMode: bool
    isConnecting: bool
    isUpdating: bool
    isProbing: bool
    hasUpdateResult: bool
    gen2Verified: bool
    legacyEspBle: bool
    devMode: bool
    activeView: string
    wizStep: int
    connectedVersion: string
    lastSn: string
    lastMcu: string
    lastChip: string
    lastAssay: string
    lastEsp: string
    activeProto: Stm32Protocol
    synthLoaded: bool
    synthApp: seq[byte]
    synthAssay: seq[byte]
    synthChip: seq[byte]
    synthEsp: seq[byte]
    targetAppVer: string
    targetAssayVer: string
    targetChipVer: string
    targetEspVer: string
    ledTick: int
    unicornPolling: bool


proc jsHasFile(el: Element): bool {.importjs: "Boolean((function(e){ return e && e.files && e.files.length > 0; })(#))".}
proc jsFileName(el: Element): cstring {.importjs: "(function(e){ return (e && e.files && e.files[0]) ? String(e.files[0].name) : ''; })(#)".}
proc jsReadFileUint8(el: Element): Future[JsObject] {.importjs: "#.files[0].arrayBuffer().then(function(b){ return new Uint8Array(b); })".}
proc jsUint8Len(arr: JsObject): int {.importjs: "#.length".}
proc jsUint8Get(arr: JsObject; idx: int): byte {.importjs: "#[#]".}
proc jsJsLen(arr: JsObject): int {.importjs: "#.length".}
proc jsItemName(arr: JsObject; idx: int): cstring {.importjs: "#[#].name".}
proc jsItemBytes(arr: JsObject; idx: int): JsObject {.importjs: "#[#].bytes".}
proc jsHasBrowserApis(): bool {.importjs: "Boolean(typeof navigator !== 'undefined' && (navigator.bluetooth || navigator.serial))".}
proc jsHasDevQueryParam(): bool {.importjs: "Boolean(typeof window !== 'undefined' && window.location && String(window.location.search).indexOf('dev=1') >= 0)".}
proc jsSetHidden(el: Element; hidden: bool) {.importjs: "(function(e, h){ if (!e) return; e.hidden = h; e.style.display = h ? 'none' : ''; })(#, #)".}
proc jsSetDisplay(el: Element; disp: cstring) {.importjs: "(function(e, d){ if (e) e.style.display = d; })(#, #)".}
proc jsSetClass(el: Element; cls: cstring; on: bool) {.importjs: "(function(e, c, on){ if (!e || !e.classList) return; if (on) e.classList.add(c); else e.classList.remove(c); })(#, #, #)".}
proc jsBodyClass(cls: cstring; on: bool) {.importjs: "(function(c, on){ if (document && document.body && document.body.classList) { if (on) document.body.classList.add(c); else document.body.classList.remove(c); } })(#, #)".}
proc jsSetAttr(el: Element; k, v: cstring) {.importjs: "(function(e, k, v){ if (!e) return; if (v) e.setAttribute(k, v); else e.removeAttribute(k); })(#, #, #)".}
proc jsSetWidth(el: Element; w: cstring) {.importjs: "(function(e, w){ if (e) e.style.width = w; })(#, #)".}
proc jsIsChecked(el: Element): bool {.importjs: "Boolean((function(e){ return e && e.checked; })(#))".}
proc jsSetChecked(el: Element; v: bool) {.importjs: "(function(e, v){ if (e) e.checked = v; })(#, #)".}
proc jsSetDisabled(el: Element; v: bool) {.importjs: "(function(e, d){ if (e) e.disabled = d; })(#, #)".}
proc jsGetValue(el: Element): cstring {.importjs: "(function(e){ return e ? String(e.value) : ''; })(#)".}
proc jsSetHtml(el: Element; h: cstring) {.importjs: "(function(e, h){ if (e) e.innerHTML = h; })(#, #)".}
proc jsScrollBottom(el: Element) {.importjs: "(function(e){ if (e) e.scrollTop = e.scrollHeight; })(#)".}
proc jsSetInterval(cb: proc(); ms: int): int {.importjs: "setInterval(#, #)".}
proc jsGetText(el: Element): cstring {.importjs: "(function(e){ return e ? (e.textContent || '') : ''; })(#)".}
proc jsFocus(el: Element) {.importjs: "(function(e){ if (e && e.focus) { try { e.focus(); } catch (err) {} } })(#)".}
proc jsSetInert(el: Element; on: bool) {.importjs: "(function(e, on){ if (!e) return; try { e.inert = on; } catch (err) {} if (on) e.setAttribute('aria-hidden', 'true'); else e.removeAttribute('aria-hidden'); })(#, #)".}
proc jsTrapModalFocus(modalEl: Element) {.importjs: """
  (function(m){
    if (!m) return;
    m.addEventListener('keydown', function(ev){
      if (ev.key !== 'Tab' || m.hidden) return;
      var items = Array.prototype.slice.call(
        m.querySelectorAll('a[href], button:not([disabled]), input:not([disabled]), select:not([disabled]), [tabindex]:not([tabindex="-1"])')
      ).filter(function(el){ return el.offsetParent !== null; });
      if (!items.length) return;
      var first = items[0], last = items[items.length - 1];
      if (ev.shiftKey && document.activeElement === first) {
        ev.preventDefault(); last.focus();
      } else if (!ev.shiftKey && document.activeElement === last) {
        ev.preventDefault(); first.focus();
      }
    });
  })(#)
""".}
proc jsInitThemeToggle(btn1, btn2: Element) {.importjs: """
  (function(b1, b2){
    var order = ['auto', 'dark', 'light'];
    function currentMode(){
      try {
        var v = localStorage.getItem('metrix-theme');
        if (v === 'dark' || v === 'light') return v;
      } catch (e) {}
      return 'auto';
    }
    function applyMode(mode){
      if (mode === 'dark' || mode === 'light') {
        document.documentElement.setAttribute('data-theme', mode);
        try { localStorage.setItem('metrix-theme', mode); } catch (e) {}
      } else {
        document.documentElement.removeAttribute('data-theme');
        try { localStorage.removeItem('metrix-theme'); } catch (e) {}
      }
      var label = mode === 'dark' ? 'Theme: Dark' : (mode === 'light' ? 'Theme: Light' : 'Theme: Auto');
      var aria = 'Color theme: ' + mode + '. Click to switch between Auto, Dark, and Light.';
      [b1, b2].forEach(function(b){
        if (!b) return;
        b.textContent = label;
        b.setAttribute('aria-label', aria);
      });
    }
    function onClick(){
      var cur = currentMode();
      var next = order[(order.indexOf(cur) + 1) % order.length];
      applyMode(next);
    }
    applyMode(currentMode());
    if (b1) b1.addEventListener('click', onClick);
    if (b2) b2.addEventListener('click', onClick);
  })(#, #)
""".}
proc jsNavigatorUserAgent(): cstring {.importjs: "(typeof navigator !== 'undefined' && navigator.userAgent ? navigator.userAgent : '')".}
proc jsWindowLocationHref(): cstring {.importjs: "(typeof window !== 'undefined' && window.location ? window.location.href : '')".}
proc jsOpenExternal(url: cstring) {.importjs: "(function(u){ try { window.open(u, '_blank', 'noopener'); } catch (e) {} })(#)".}
proc jsEnableTracking() {.importjs: """
  (function(){
    var s = document.createElement("script");
    s.setAttribute("data-goatcounter", "https://metrixfwupdate.goatcounter.com/count");
    s.setAttribute("async", "");
    s.setAttribute("src", "https://gc.zgo.at/count.js");
    document.body.appendChild(s);
  })()
""".}
proc jsTrackEvent(path, title: cstring) {.importjs: """
  (function(p, t){
    try {
      if (window.goatcounter && typeof window.goatcounter.count === 'function') {
        window.goatcounter.count({ path: p, title: t, event: true });
      }
    } catch (e) {}
  })(#, #)
""".}

proc sanitizeFwTag(v: string): string =
  let s = v.strip().toLowerAscii()
  if s.len == 0 or s.len > 10:
    return "other"
  let norm = if s[0] == 'v': s else: "v" & s
  if norm.len > 10 or norm.len < 2:
    return "other"
  var hasDigit = false
  for i in 1 ..< norm.len:
    let ch = norm[i]
    if ch in {'0'..'9'}:
      hasDigit = true
    elif ch != '.':
      return "other"
  if hasDigit: norm else: "other"

proc classifyConnectBleFail(msg: string): string =
  let m = msg.toLowerAscii()
  if "timeout" in m or "timed out" in m: "timeout"
  elif "pairing" in m or "disconnected" in m: "pairing"
  elif "gatt" in m or "bluetooth" in m: "gatt"
  else: "other"

proc classifyConnectUsbFail(msg: string): string =
  let m = msg.toLowerAscii()
  if "probe" in m or "timeout" in m or "baud" in m: "probe"
  elif "open" in m or "serial" in m or "port" in m or "permission" in m or "access" in m: "open"
  else: "other"
proc jsCopyToClipboard(txt: cstring): Future[bool] {.importjs: """
  (async function(t){
    try {
      if (navigator && navigator.clipboard && navigator.clipboard.writeText) {
        await navigator.clipboard.writeText(t);
        return true;
      }
    } catch (e) {}
    try {
      var ta = document.createElement('textarea');
      ta.value = t;
      ta.style.position = 'fixed';
      ta.style.left = '-9999px';
      document.body.appendChild(ta);
      ta.select();
      var ok = document.execCommand('copy');
      document.body.removeChild(ta);
      return Boolean(ok);
    } catch (e) { return false; }
  })(#)
""".}

proc jsSetFileOnInput(el: Element; name: cstring; u8: JsObject) {.importjs: """
  (function(input, fname, bytes) {
    if (!input || typeof DataTransfer === 'undefined' || typeof File === 'undefined') return;
    try {
      var base = String(fname).split('/').pop().split('\\\\').pop() || 'firmware.bin';
      var dt = new DataTransfer();
      dt.items.add(new File([bytes], base, { type: 'application/octet-stream' }));
      input.files = dt.files;
    } catch (e) {}
  })(#, #, #)
""".}

proc jsClearFileOnInput(el: Element) {.importjs: """
  (function(input) {
    if (!input) return;
    try { input.value = ''; } catch (e) {}
  })(#)
""".}

proc jsExtractBundleFiles(el: Element): Future[JsObject] {.importjs: """
  (async function(input) {
    if (!input || !input.files || input.files.length === 0) return [];
    async function extractZip(u8) {
      var dv = new DataView(u8.buffer, u8.byteOffset, u8.byteLength);
      var eocd = -1;
      for (var i = u8.length - 22; i >= Math.max(0, u8.length - 65558); i--) {
        if (dv.getUint32(i, true) === 0x06054b50) { eocd = i; break; }
      }
      if (eocd < 0) throw new Error('Not a valid .ipa or .zip archive');
      var cdCount = dv.getUint16(eocd + 10, true);
      var cdOff = dv.getUint32(eocd + 16, true);
      var dec = new TextDecoder();
      var res = [];
      for (var e = 0; e < cdCount; e++) {
        if (cdOff + 46 > u8.length || dv.getUint32(cdOff, true) !== 0x02014b50) break;
        var method = dv.getUint16(cdOff + 10, true);
        var compSize = dv.getUint32(cdOff + 20, true);
        var uncompSize = dv.getUint32(cdOff + 24, true);
        var nameLen = dv.getUint16(cdOff + 28, true);
        var extraLen = dv.getUint16(cdOff + 30, true);
        var commentLen = dv.getUint16(cdOff + 32, true);
        var lfhOff = dv.getUint32(cdOff + 42, true);
        var name = dec.decode(u8.subarray(cdOff + 46, cdOff + 46 + nameLen));
        cdOff += 46 + nameLen + extraLen + commentLen;
        if (!name.toLowerCase().endsWith('.bin') || uncompSize < 512) continue;
        var lfhNameLen = dv.getUint16(lfhOff + 26, true);
        var lfhExtraLen = dv.getUint16(lfhOff + 28, true);
        var dataStart = lfhOff + 30 + lfhNameLen + lfhExtraLen;
        var slice = u8.subarray(dataStart, dataStart + compSize);
        var outBytes;
        if (method === 0) {
          outBytes = new Uint8Array(slice);
        } else if (method === 8) {
          if (typeof DecompressionStream === 'undefined') {
            throw new Error('This browser cannot decompress .ipa files; extract the .bin files first or update Chrome.');
          }
          var ds = new DecompressionStream('deflate-raw');
          var wr = ds.writable.getWriter();
          wr.write(slice);
          wr.close();
          outBytes = new Uint8Array(await new Response(ds.readable).arrayBuffer());
        } else {
          throw new Error('Unsupported ZIP compression method ' + method + ' for ' + name);
        }
        res.push({ name: name, bytes: outBytes });
      }
      return res;
    }
    var all = [];
    for (var fi = 0; fi < input.files.length; fi++) {
      var f = input.files[fi];
      var ab = await f.arrayBuffer();
      var u8 = new Uint8Array(ab);
      if (u8.length >= 4 && u8[0] === 0x50 && u8[1] === 0x4b && u8[2] === 0x03 && u8[3] === 0x04) {
        var inside = await extractZip(u8);
        for (var k = 0; k < inside.length; k++) all.push(inside[k]);
      } else {
        all.push({ name: f.name || ('file-' + fi), bytes: u8 });
      }
    }
    return all;
  })(#)
""".}

proc jsSetLedStyle(el: Element; rCss, gCss, bCss: int; glowAlpha: float) {.importjs: """
  (function(e, r, g, b, ga){
    if (!e) return;
    if (r === 0 && g === 0 && b === 0) {
      e.style.background = '\x2314161a';
      e.style.borderColor = '\x23353945';
      e.style.boxShadow = 'none';
    } else {
      var rgb = 'rgb(' + r + ',' + g + ',' + b + ')';
      e.style.background = rgb;
      e.style.borderColor = rgb;
      e.style.boxShadow = '0 0 18px 4px rgba(' + r + ',' + g + ',' + b + ',' + ga.toFixed(2) + ')';
    }
  })(#, #, #, #, #)
""".}

proc jsSetHeatBar(el: Element; pct: float; onTarget: bool) {.importjs: """
  (function(e, pct, ok){
    if (!e) return;
    e.style.width = Math.max(4, Math.min(100, pct)).toFixed(1) + '%';
    e.style.background = ok ? '\x2322c55e' : (pct > 38 ? '\x23f59e0b' : '\x234c8bf5');
  })(#, #, #)
""".}

proc jsDrawPlot(canvasEl: Element; xLabel, yLabel: cstring;
                xMin, xMax, yMin, yMax: float; seriesJson: cstring) {.importjs: """
  (function(canvas, xl, yl, x0, x1, y0, y1, sJson){
    if (!canvas || !canvas.getContext) return;
    var ctx = canvas.getContext('2d');
    var W = canvas.width, H = canvas.height;
    var padL = 48, padR = 14, padT = 22, padB = 30;
    var pw = W - padL - padR, ph = H - padT - padB;
    ctx.clearRect(0, 0, W, H);
    ctx.fillStyle = '\x230b0b0e';
    ctx.fillRect(0, 0, W, H);

    ctx.strokeStyle = '\x231f222b';
    ctx.lineWidth = 1;
    ctx.fillStyle = '\x238b909d';
    ctx.font = '11px ui-monospace, Menlo, monospace';
    for (var gi = 0; gi <= 4; gi++) {
      var gy = padT + (ph * gi / 4);
      ctx.beginPath(); ctx.moveTo(padL, gy); ctx.lineTo(padL + pw, gy); ctx.stroke();
      var yv = y1 - (y1 - y0) * (gi / 4);
      ctx.fillText(yv.toFixed(0), 6, gy + 4);
      var gx = padL + (pw * gi / 4);
      ctx.beginPath(); ctx.moveTo(gx, padT); ctx.lineTo(gx, padT + ph); ctx.stroke();
      var xv = x0 + (x1 - x0) * (gi / 4);
      ctx.fillText(xv.toFixed(0), gx - 12, H - 10);
    }

    ctx.strokeStyle = '\x233b404d';
    ctx.strokeRect(padL, padT, pw, ph);
    ctx.fillStyle = '\x23a0a0a8';
    ctx.fillText(yl, 6, 13);
    ctx.fillText(xl, W - 70, H - 10);

    var series = [];
    try { series = JSON.parse(sJson); } catch (e) { series = []; }
    for (var si = 0; si < series.length; si++) {
      var s = series[si];
      if (!s.xs || s.xs.length === 0) continue;
      ctx.strokeStyle = s.color || '\x23ffffff';
      ctx.lineWidth = 2;
      ctx.beginPath();
      for (var k = 0; k < s.xs.length; k++) {
        var px = padL + ((s.xs[k] - x0) / (x1 - x0 || 1)) * pw;
        var py = padT + ph - ((s.ys[k] - y0) / (y1 - y0 || 1)) * ph;
        if (k === 0) ctx.moveTo(px, py); else ctx.lineTo(px, py);
      }
      ctx.stroke();
      ctx.fillStyle = s.color || '\x23ffffff';
      ctx.fillRect(padL + si * 95, 7, 10, 8);
      ctx.fillStyle = '\x23d4d6de';
      ctx.fillText(s.name, padL + si * 95 + 14, 15);
    }
  })(#, #, #, #, #, #, #, #)
""".}

proc jsShowConfirm(modalEl, msgEl, yesBtn, noBtn: Element; text: cstring): Future[bool] {.importjs: """
  (function(m, t, y, n, txt){
    return new Promise(function(resolve){
      var prev = document.activeElement;
      var shell = document.getElementById('app-shell');
      if (shell) { try { shell.inert = true; } catch (err) {} shell.setAttribute('aria-hidden', 'true'); }
      t.textContent = txt;
      m.style.display = 'flex';
      function getFocusable(){
        return Array.prototype.slice.call(m.querySelectorAll('button:not([disabled]), a[href], input:not([disabled])'));
      }
      function cleanup(ans){
        m.style.display = 'none';
        if (shell) { try { shell.inert = false; } catch (err) {} shell.removeAttribute('aria-hidden'); }
        y.removeEventListener('click', onYes);
        n.removeEventListener('click', onNo);
        m.removeEventListener('keydown', onKey);
        if (prev && prev.focus) { try { prev.focus(); } catch (err) {} }
        resolve(ans);
      }
      function onYes(){ cleanup(true); }
      function onNo(){ cleanup(false); }
      function onKey(ev){
        if (ev.key === 'Escape') { ev.preventDefault(); cleanup(false); return; }
        if (ev.key === 'Tab') {
          var items = getFocusable();
          if (!items.length) return;
          var first = items[0], last = items[items.length - 1];
          if (ev.shiftKey && document.activeElement === first) { ev.preventDefault(); last.focus(); }
          else if (!ev.shiftKey && document.activeElement === last) { ev.preventDefault(); first.focus(); }
        }
      }
      y.addEventListener('click', onYes);
      n.addEventListener('click', onNo);
      m.addEventListener('keydown', onKey);
      if (n && n.focus) n.focus();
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
  if id == "run-error":
    jsSetHidden(byId("error-report-bar"), txt.len == 0)
    if txt.len == 0:
      let s = byId("copy-report-err-status")
      if s != nil: s.textContent = "".cstring

const RepoUrl = "https://github.com/elijahr/metrix-firmware-updater"

proc currentErrorText(): string =
  let runErr = ($jsGetText(byId("run-error"))).strip()
  if runErr.len > 0: return runErr
  ($jsGetText(byId("file-error"))).strip()

proc buildUiDiagnosticReport(app: UiApp; maxLogChars = 0): string =
  let modeStr =
    if app.backend == sbUnicorn:
      "Emulator (" & (if app.isUsbMode: "USB" else: "BLE") & ")"
    elif not app.isConnected:
      "Disconnected"
    elif app.isUsbMode:
      "USB-C"
    else:
      "Bluetooth"
  buildIssueReport(
    modeStr,
    $jsWindowLocationHref(),
    $jsNavigatorUserAgent(),
    app.lastMcu,
    app.lastChip,
    app.lastAssay,
    app.lastEsp,
    currentErrorText(),
    $jsGetText(byId("log")),
    app.legacyEspBle,
    maxLogChars = maxLogChars
  )

proc handleCopyReport(app: UiApp; statusId: string) {.async.} =
  let title = suggestIssueTitle(currentErrorText(), $jsGetText(byId("log")))
  let report = "Suggested Issue Title: " & title & "\n\n" & buildUiDiagnosticReport(app, maxLogChars = 0)
  let ok = await jsCopyToClipboard(report.cstring)
  if ok:
    jsTrackEvent("event/copy-report", "Copied Scrubbed Report")
  setText(statusId,
    if ok: "Copied scrubbed report (serial numbers removed)."
    else: "Copy failed — copy from Serial & Protocol Terminal Output instead.")

proc handleOpenIssue(app: UiApp) =
  jsTrackEvent("event/report-issue", "Report Issue Clicked")
  let rawLog = $jsGetText(byId("log"))
  let title = suggestIssueTitle(currentErrorText(), rawLog)
  let body = buildUiDiagnosticReport(app, maxLogChars = 3200)
  jsOpenExternal(buildGitHubIssueUrl(RepoUrl, title, body).cstring)

proc fmt1(x: float): string = formatFloat(x, ffDecimal, 1)
proc fmt2(x: float): string = formatFloat(x, ffDecimal, 2)

proc statusName(st: int): string =
  case st
  of 2: "TESTING"
  of 3: "SENSOR_LOADED"
  of 4: "STANDBY"
  of 6: "TEST_FAILED"
  of 7: "ERROR"
  of 8: "TEST_DONE"
  of 9: "OTA_UPDATING"
  of 11: "STATION_LOCKED"
  else: "UNKNOWN"

proc maskSummary(mask: int; st, icCh: int): string =
  if st == 6: return "FAIL"
  if st == 7: return "ERR"
  if st != 8: return "idle"
  if mask == 0: return "Invalid (No IC)"
  var parts: seq[string] = @[]
  if (mask and 1) != 0: parts.add("COVID+")
  if (mask and 2) != 0: parts.add("Flu A+")
  if (mask and 4) != 0: parts.add("Flu B+")
  if parts.len == 0:
    if (mask and (1 shl icCh)) != 0: return "Negative"
    return "Invalid"
  parts.join(" + ")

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

proc validateInputOrSynth(app: UiApp; id: string; kind: PayloadKind;
                          synthBytes: seq[byte]): Future[tuple[present: bool, bytes: seq[byte]]] {.async.} =
  let el = byId(id)
  if el != nil and jsHasFile(el):
    let bytes = await readInputBytes(id)
    discard validatePayload(kind, bytes)
    return (true, bytes)
  if app.synthLoaded and synthBytes.len > 0:
    discard validatePayload(kind, synthBytes)
    return (true, synthBytes)
  return (false, newSeq[byte](0))

proc renderLedArray(leds: array[3, array[3, int]]) =
  for i in 0 ..< 3:
    let rPwm = leds[i][0]
    let gPwm = leds[i][1]
    let bPwm = leds[i][2]
    let rCss = min(255, (rPwm * 255) div 1000)
    let gCss = min(255, (gPwm * 255) div 1000)
    let bCss = min(255, (bPwm * 255) div 750)
    let maxP = max(rCss, max(gCss, bCss))
    let ga = if maxP > 0: 0.3 + 0.55 * (float(maxP) / 255.0) else: 0.0
    jsSetLedStyle(byId("led-" & $i), rCss, gCss, bCss, ga)
    setText("led-rgb-" & $i, "R:" & $rPwm & " G:" & $gPwm & " B:" & $bPwm)

proc renderPlots(channels: seq[UiChannelTelemetry]) =
  var swvArr = newJArray()
  var kinArr = newJArray()
  var maxSwvY = 70.0
  var maxKinX = 310.0
  var maxKinY = 65.0

  for i, ch in channels:
    if i >= 4: break
    let col = ChanColors[i]
    if ch.swvVoltages.len > 0 and ch.swvCurrents.len == ch.swvVoltages.len:
      var xs = newJArray()
      var ys = newJArray()
      for k in 0 ..< ch.swvVoltages.len:
        xs.add(%ch.swvVoltages[k])
        ys.add(%ch.swvCurrents[k])
        if ch.swvCurrents[k] > maxSwvY:
          maxSwvY = ch.swvCurrents[k] * 1.15
      swvArr.add(%*{"name": "CH" & $ch.channel & " " & ch.name, "color": col, "xs": xs, "ys": ys})

    if ch.times.len > 0 and ch.peakCurrents.len == ch.times.len:
      var kxs = newJArray()
      var kys = newJArray()
      for k in 0 ..< ch.times.len:
        kxs.add(%ch.times[k])
        kys.add(%ch.peakCurrents[k])
        if ch.times[k] > maxKinX: maxKinX = ch.times[k]
        if ch.peakCurrents[k] > maxKinY: maxKinY = ch.peakCurrents[k] * 1.15
      kinArr.add(%*{"name": "CH" & $ch.channel & " " & ch.name, "color": col, "xs": kxs, "ys": kys})

  jsDrawPlot(byId("canvas-swv"), "mV".cstring, "uA".cstring,
             -500.0, 100.0, 0.0, maxSwvY, ($swvArr).cstring)
  jsDrawPlot(byId("canvas-kinetics"), "sec".cstring, "Pc(uA)".cstring,
             0.0, maxKinX, 0.0, maxKinY, ($kinArr).cstring)

proc renderChanTable(channels: seq[UiChannelTelemetry]; st: int) =
  let tbody = byId("chan-table-body")
  if tbody == nil: return
  if channels.len == 0:
    jsSetHtml(tbody, "<tr><td colspan='6' class='hint'>No channel scan data yet.</td></tr>".cstring)
    return
  var rows = ""
  for i, c in channels:
    let enStr = if c.enabled: "Yes" else: "No"
    let callStr =
      if not c.enabled: "-"
      elif c.positive: "<strong style='color:#ef4444'>POSITIVE</strong>"
      elif c.swvCurrents.len > 0 and st in [6, 7, 8]: "<span style='color:#22c55e'>NEG</span>"
      else: "<span class='hint'>-</span>"
    rows.add(
      "<tr><td class='mono' style='color:" & ChanColors[min(i, 3)] & "'>CH" & $c.channel & " (" & c.name & ")</td>" &
      "<td>" & enStr & "</td>" &
      "<td class='mono'>" & fmt2(c.pr) & "</td>" &
      "<td class='mono'>" & fmt1(c.ct) & "</td>" &
      "<td class='mono'>" & fmt2(c.sd) & "</td>" &
      "<td>" & callStr & "</td></tr>"
    )
  jsSetHtml(tbody, rows.cstring)

proc updateCartridgeVisual(app: UiApp) =
  let sidStr = $jsGetValue(byId("sim-cartridge"))
  let cartName =
    case sidStr
    of "1": "COVID / FLU"
    of "6": "COVID 510K"
    of "7": "COVID-19"
    of "3": "DEMO"
    else: "SENSOR"
  setText("visual-cartridge-label", cartName)

  var isInserted = false
  var slotMsg = "Slot empty — ready"
  if app.backend == sbUnicorn and app.unicorn != nil and app.unicorn.lastState.kind == JObject:
    let s = app.unicorn.lastState
    let st = s{"reader_status"}.getInt(4)
    let sensorId = s{"sensor_id"}.getInt(0)
    isInserted = (sensorId != 0) or (st in [2, 3, 6, 7, 8])
    slotMsg =
      if isInserted:
        case st
        of 2: "Sensor locked in — testing..."
        of 3: "Sensor detected"
        of 8: "Test complete — result on LEDs"
        of 6, 7: "Sensor error — remove cartridge"
        else: "Sensor in slot"
      elif st == 11:
        "Station locked (CMD97*)"
      else:
        "Slot empty — standby"
  jsSetClass(byId("visual-cartridge"), "inserted", isInserted)
  setText("visual-slot-status", slotMsg)

proc renderLedsOnly(app: UiApp) =
  if app.backend == sbUnicorn and app.unicorn != nil and app.unicorn.lastState.kind == JObject:
    let lj = app.unicorn.lastState{"leds"}
    if lj != nil and lj.kind == JArray and lj.len == 3:
      var arr: array[3, array[3, int]]
      for i in 0 ..< 3:
        for c in 0 ..< 3:
          arr[i][c] = lj[i][c].getInt(0)
      renderLedArray(arr)

proc jsSetClassName(el: Element; cls: cstring) {.importjs: "(function(e, c){ if (e) e.className = c; })(#, #)".}

proc setStatusLine(id, msg, kind: string) =
  let el = byId(id)
  if el == nil: return
  el.textContent = msg.cstring
  let cls =
    if kind == "ok": "status-line ok"
    elif kind == "err": "status-line err"
    else: "status-line"
  jsSetClassName(el, cls.cstring)

proc showDevView(app: UiApp; view: string) =
  let target = if app.devMode and view == "emulator": "emulator" else: "firmware"
  app.activeView = target
  let onEmu = target == "emulator"
  jsSetHidden(byId("view-firmware"), onEmu)
  jsSetHidden(byId("view-emulator"), not onEmu)
  let fwTab = byId("mode-tab-firmware")
  let emuTab = byId("mode-tab-emulator")
  jsSetClass(fwTab, "active", not onEmu)
  jsSetClass(emuTab, "active", onEmu)
  jsSetAttr(fwTab, "aria-selected".cstring, (if not onEmu: "true" else: "false").cstring)
  jsSetAttr(emuTab, "aria-selected".cstring, (if onEmu: "true" else: "false").cstring)

proc updateEmulatorGroup(app: UiApp) =
  let onEmu = app.backend == sbUnicorn and app.isConnected
  jsSetHidden(byId("mode-tabs"), not app.devMode)
  jsSetDisabled(byId("emu-group"), not onEmu)
  if onEmu:
    let wireTxt = if app.isUsbMode: "USB huart2" else: "BLE huart6"
    setStatusLine("emu-connect-status",
      "✓ Connected to ARM Cortex-M4F emulator (" & wireTxt & " · http://127.0.0.1:8676)", "ok")
  app.showDevView(app.activeView)

proc setReaderInfo(conn, sn, mcu, s355, chip, assay, esp: string) =
  setText("dev-info-conn", conn)
  setText("dev-info-sn", sn)
  setText("dev-info-mcu", mcu)
  setText("dev-info-355", s355)
  setText("dev-info-chip", chip)
  setText("dev-info-assay", assay)
  setText("dev-info-esp", esp)

proc renderTelemetry(app: UiApp) =
  app.updateEmulatorGroup()
  app.updateCartridgeVisual()
  if app.backend == sbUnicorn and app.unicorn != nil and app.unicorn.lastState.kind == JObject:
    let s = app.unicorn.lastState
    let st = s{"reader_status"}.getInt(4)
    let mask = s{"result_bitmask"}.getInt(0)
    let icCh = s{"ic_channel"}.getInt(3)
    let locked = s{"locked"}.getBool(false)
    let curStage = s{"current_stage"}.getStr("")
    setText("sim-status-pill", "status: " & $st & " " & statusName(st))
    setText("sim-mask-pill", "mask: 0x" & toHex(mask, 2) & " (" & maskSummary(mask, st, icCh) & ")")
    setText("sim-lock-pill", if locked: "Locked (11)" else: "Unlocked")
    setText("sim-stage-pill", "stage: " & (if curStage.len > 0: curStage else: "idle"))

    if s.hasKey("heaters"):
      let h = s["heaters"]
      let hl = h{"left"}.getFloat(25.0)
      let hr = h{"right"}.getFloat(25.0)
      let ht = h{"top"}.getFloat(25.0)
      let hlt = h{"left_target"}.getFloat(25.0)
      let hrt = h{"right_target"}.getFloat(25.0)
      let htt = h{"top_target"}.getFloat(25.0)
      let onT = h{"on_target"}.getBool(false)
      setText("htr-left", fmt1(hl) & " / " & fmt1(hlt) & " °C")
      setText("htr-right", fmt1(hr) & " / " & fmt1(hrt) & " °C")
      setText("htr-top", fmt1(ht) & " / " & fmt1(htt) & " °C")
      setText("htr-target", $onT)
      jsSetHeatBar(byId("htr-bar-left"), hl / 80.0 * 100.0, onT)
      jsSetHeatBar(byId("htr-bar-right"), hr / 80.0 * 100.0, onT)
      jsSetHeatBar(byId("htr-bar-top"), ht / 80.0 * 100.0, onT)

    if s.hasKey("flash") and s.hasKey("versions"):
      let fl = s["flash"]
      let vs = s["versions"]
      setText("mem-active", $fl{"active_app_bytes"}.getInt(0) & " B (" & vs{"mcu"}.getStr("?") & ")")
      setText("mem-staging", $fl{"staging_app_bytes"}.getInt(0) & " B | flag=" & $fl{"boot_flag_p31"}.getInt(0))
      setText("mem-configs", $fl{"assay_cfg_bytes"}.getInt(0) & " B / " & $fl{"chip_cfg_bytes"}.getInt(0) & " B")
      let prog = app.unicorn.rxProgress()
      let progStr = if prog.total > 0: prog.stateName & " " & $prog.got & "/" & $prog.total else: "idle"
      setText("mem-esp", vs{"esp32"}.getStr("?") & " | " & progStr)

    var chList: seq[UiChannelTelemetry] = @[]
    if s.hasKey("channels") and s["channels"].kind == JArray:
      for cj in s["channels"]:
        var ct = UiChannelTelemetry(
          channel: cj{"channel"}.getInt(0),
          name: cj{"name"}.getStr("ch"),
          enabled: cj{"enabled"}.getBool(false),
          pr: cj{"pr"}.getFloat(0.0),
          ct: cj{"ct"}.getFloat(0.0),
          sd: cj{"sd"}.getFloat(0.0),
          positive: cj{"positive"}.getBool(false)
        )
        for v in cj{"times"}: ct.times.add(v.getFloat(0.0))
        for v in cj{"peak_currents"}: ct.peakCurrents.add(v.getFloat(0.0))
        for v in cj{"swv_voltages"}: ct.swvVoltages.add(v.getFloat(0.0))
        for v in cj{"swv_currents"}: ct.swvCurrents.add(v.getFloat(0.0))
        chList.add(ct)
    renderLedsOnly(app)
    renderPlots(chList)
    renderChanTable(chList, st)

proc setProgress(pct: int; msg: string; ok = false) =
  let track = byId("wiz-progress-track")
  if track != nil:
    jsSetAttr(track, "aria-valuenow".cstring, ($pct).cstring)
    let vt = if msg.len > 0: $pct & "%: " & msg else: $pct & "%"
    jsSetAttr(track, "aria-valuetext".cstring, vt.cstring)
  let bar = byId("wiz-progress-bar")
  if bar != nil:
    jsSetWidth(bar, ($pct & "%").cstring)
  let txt = byId("wiz-progress-text")
  if txt != nil:
    txt.textContent = msg.cstring
    if ok:
      jsSetClassName(txt, "progress-text status-line ok".cstring)
    else:
      jsSetClassName(txt, "progress-text".cstring)

proc hasCompleteStm32Bundle(app: UiApp): bool =
  app.synthLoaded and
    app.synthChip.len == Stm32ConfigSize and
    app.synthAssay.len == Stm32ConfigSize and
    app.synthApp.len == Stm32AppSize

proc slotsMatchSelectedTargets(app: UiApp): bool =
  if app.targetAppVer.len == 0 or app.lastMcu.len == 0:
    return false
  if app.lastMcu != app.targetAppVer:
    return false
  if app.targetChipVer.len > 0 and app.lastChip != app.targetChipVer:
    return false
  if app.targetAssayVer.len > 0 and app.lastAssay != app.targetAssayVer:
    return false
  true

proc escHtml(s: string): string =
  result = newStringOfCap(s.len)
  for ch in s:
    case ch
    of '&': result.add("&amp;")
    of '<': result.add("&lt;")
    of '>': result.add("&gt;")
    of '"': result.add("&quot;")
    of '\'': result.add("&#39;")
    else: result.add(ch)

proc slotBadge(installed, target: string; hasBundle, pendingBle: bool): (string, string) =
  if pendingBle:
    return ("Pending", "muted")
  if hasBundle and target.len > 0:
    if installed == target: ("Up to date", "ok")
    else: ("Update available", "warn")
  else:
    ("Installed", "muted")

proc renderSlotRow(name, desc, installed, inFile, badgeText, badgeKind: string; showInFile: bool): string =
  result =
    "<tr><th scope='row'><span class='ver-name'>" & escHtml(name) & "</span>" &
    "<span class='ver-desc'>" & escHtml(desc) & "</span></th>" &
    "<td data-label='On reader'><span class='version-val'>" & escHtml(installed) & "</span></td>"
  if showInFile:
    result.add("<td data-label='In file'><span class='version-val'>" & escHtml(inFile) & "</span></td>")
  result.add("<td data-label='Status'><span class='ver-badge " & badgeKind & "'>" & escHtml(badgeText) & "</span></td></tr>")

proc renderVersionListInto(id: string; app: UiApp) =
  let el = byId(id)
  if el == nil: return
  if app.lastMcu.len == 0:
    jsSetHidden(el, true)
    jsSetHtml(el, "".cstring)
    return

  let hasBundle = app.hasCompleteStm32Bundle()
  let pendingBle = app.legacyEspBle and app.lastMcu == "Pending Bluetooth update"

  let (verdictKind, verdictText) =
    if not app.gen2Verified and app.connectedVersion != "legacy-ble":
      ("err", "Not a supported Gen 2 reader. Updates are blocked for safety.")
    elif app.legacyEspBle:
      ("warn", "Bluetooth update needed first (for wireless updates). Your reader has older Bluetooth firmware. Continue to Step 3 to update Bluetooth first, or switch to a USB-C cable to update the main firmware directly.")
    elif hasBundle and app.slotsMatchSelectedTargets():
      if not app.isUsbMode and app.lastEsp.len > 0 and app.targetEspVer.len > 0 and app.lastEsp != app.targetEspVer:
        ("ok", "Main firmware and test configs are up to date (" & app.targetAppVer & "). Only the optional Bluetooth radio has a newer version (" & app.targetEspVer & ").")
      elif app.isUsbMode:
        ("ok", "Up to date — no update needed. Your main firmware and test configs match the loaded file (" & app.targetAppVer & "). Bluetooth radio version is only checked over Bluetooth and is not needed to run tests.")
      else:
        ("ok", "Up to date — no update needed. Every component on your reader matches the loaded firmware file (" & app.targetAppVer & ").")
    elif hasBundle:
      let fileVer = if app.targetAppVer.len > 0: app.targetAppVer else: "the loaded file"
      ("warn", "Update available. Your reader is on " & app.lastMcu & ", and the loaded firmware file has " & fileVer & ". Continue to Step 3 to update.")
    else:
      ("info", "Current firmware read (" & app.lastMcu & "). Go back to Step 1 and load the latest metrix.ipa from Apple to see whether an update is available.")

  let (mcuBadge, mcuKind) = slotBadge(app.lastMcu, app.targetAppVer, hasBundle, pendingBle)
  let (chipBadge, chipKind) = slotBadge(app.lastChip, app.targetChipVer, hasBundle, pendingBle)
  let (assayBadge, assayKind) = slotBadge(app.lastAssay, app.targetAssayVer, hasBundle, pendingBle)

  let espInstalled =
    if app.legacyEspBle: "Older Bluetooth firmware"
    elif app.lastEsp.len > 0: app.lastEsp
    elif app.isUsbMode: "Not checked over USB-C"
    else: "Not reported"
  let espInFile = if app.targetEspVer.len > 0: app.targetEspVer else: "—"
  let (espBadge, espKind) =
    if app.legacyEspBle: ("Update first (BLE)", "warn")
    elif app.isUsbMode: ("Not checked on USB-C", "muted")
    elif app.lastEsp.len > 0 and app.targetEspVer.len > 0 and app.lastEsp == app.targetEspVer: ("Up to date", "ok")
    elif app.lastEsp.len > 0 and app.targetEspVer.len > 0 and app.lastEsp != app.targetEspVer: ("Optional update", "warn")
    elif app.lastEsp.len > 0 and not hasBundle: ("Installed", "muted")
    else: ("Optional", "muted")

  let headerCols =
    if hasBundle:
      "<tr><th scope='col'>Component</th><th scope='col'>On reader</th><th scope='col'>In file</th><th scope='col'>Status</th></tr>"
    else:
      "<tr><th scope='col'>Component</th><th scope='col'>On reader</th><th scope='col'>Status</th></tr>"

  let rowsHtml =
    renderSlotRow(
      "Main Firmware (MCU)",
      "Runs the reader hardware, heaters, and sensors. Needed when new firmware is required for tests.",
      app.lastMcu,
      (if app.targetAppVer.len > 0: app.targetAppVer else: "—"),
      mcuBadge, mcuKind, hasBundle) &
    renderSlotRow(
      "Test Types (Chip Config)",
      "Lists which test cartridges the reader recognizes. Needed for newly released tests.",
      app.lastChip,
      (if app.targetChipVer.len > 0: app.targetChipVer else: "—"),
      chipBadge, chipKind, hasBundle) &
    renderSlotRow(
      "Test Procedures (Assay Manager)",
      "Controls temperature steps and timing for each test. Needed for newly released tests.",
      app.lastAssay,
      (if app.targetAssayVer.len > 0: app.targetAssayVer else: "—"),
      assayBadge, assayKind, hasBundle) &
    renderSlotRow(
      "Bluetooth Radio (ESP32)",
      "Handles wireless connections only (iOS app and Bluetooth updates). Not needed to run tests or update over USB-C.",
      espInstalled,
      espInFile,
      espBadge, espKind, hasBundle)

  let html =
    "<div class='ver-verdict " & verdictKind & "'>" & escHtml(verdictText) & "</div>" &
    "<div class='version-list-title'>Installed Firmware Versions" &
    (if app.lastSn.len > 0: " &middot; " & escHtml(app.lastSn) else: "") &
    "</div>" &
    "<table class='version-table'>" &
    "<caption class='sr-only'>Reader firmware comparison</caption>" &
    "<thead>" & headerCols & "</thead>" &
    "<tbody>" & rowsHtml & "</tbody></table>"
  jsSetHtml(el, html.cstring)
  jsSetHidden(el, false)

proc renderVersionLists(app: UiApp) =
  renderVersionListInto("reader-versions-step2", app)
  renderVersionListInto("reader-versions-step3", app)

proc setConnectButtonsDisabled(dis: bool) =
  for id in ["btn-connect", "btn-connect-usb", "btn-connect-unicorn", "btn-connect-unicorn-emu"]:
    jsSetDisabled(byId(id), dis)

proc maxUnlockedStep(app: UiApp): int =
  if app.isUpdating or app.hasUpdateResult:
    return 3
  if app.hasCompleteStm32Bundle() and app.isConnected and not app.isConnecting and app.lastMcu.len > 0:
    return 3
  return 2

proc syncDisclaimerGate(app: UiApp) =
  let agreed = jsIsChecked(byId("chk-acknowledge-warning"))
  let busy = app.isUpdating or app.isProbing or app.isConnecting
  let canFlash = agreed and app.isConnected and not busy
  jsSetDisabled(byId("btn-flash"), not canFlash)
  jsSetDisabled(byId("btn-flash-esp-only"), not canFlash)
  jsSetDisabled(byId("btn-flash-dev"), not canFlash)
  let canProbe = (app.isConnected or app.hasUpdateResult) and not busy
  jsSetDisabled(byId("btn-probe"), not canProbe)
  jsSetDisabled(byId("btn-dev-probe"), (not app.isConnected) or busy)
  jsSetDisabled(byId("btn-step3-back"), app.isUpdating or app.isProbing)

proc showWizardStep(app: UiApp; step: int; focusHeading = false) =
  let step1Ready = app.hasCompleteStm32Bundle()
  let step2Ready = step1Ready and app.isConnected and not app.isConnecting and app.lastMcu.len > 0
  let maxStep = app.maxUnlockedStep()
  let s =
    if app.isUpdating or app.hasUpdateResult: clamp(step, 1, 3)
    else: clamp(step, 1, maxStep)
  app.wizStep = s
  for i in 1 .. 3:
    jsSetHidden(byId("wiz-step-" & $i), i != s)
    let tab = byId("tab-step-" & $i)
    jsSetClass(tab, "active", i == s)
    jsSetAttr(tab, "aria-current".cstring, (if i == s: "step" else: "").cstring)

  jsSetDisabled(byId("tab-step-1"), app.isUpdating or app.isProbing)
  jsSetDisabled(byId("tab-step-2"), app.isUpdating or app.isProbing)
  jsSetDisabled(byId("tab-step-3"), not (step2Ready or app.isUpdating or app.hasUpdateResult))
  jsSetDisabled(byId("btn-step1-next"), not step1Ready)
  jsSetDisabled(byId("btn-step2-next"), not step2Ready)
  let step2NextTip =
    if not step1Ready: "Go back to Step 1 to load the firmware file (metrix.ipa) first"
    elif not step2Ready: "Connect your reader first"
    else: ""
  jsSetAttr(byId("btn-step2-next-wrap"), "title".cstring, step2NextTip.cstring)

  if s == 2 and not app.isConnecting:
    setConnectButtonsDisabled(false)

  jsSetClass(byId("tab-step-1"), "done", step1Ready)
  jsSetClass(byId("tab-step-2"), "done", app.isConnected)
  jsSetHtml(byId("btn-step2-back"),
    (if not step1Ready and app.isConnected: "<span aria-hidden='true'>&larr;</span> Step 1: Load Firmware File"
     else: "<span aria-hidden='true'>&larr;</span> Back").cstring)
  jsSetHtml(byId("btn-step2-next"),
    (if step2Ready and app.slotsMatchSelectedTargets() and not app.legacyEspBle: "Continue to Update (Optional) <span aria-hidden='true'>&rarr;</span>"
     else: "Continue to Update <span aria-hidden='true'>&rarr;</span>").cstring)
  let espTargetTag = if app.targetEspVer.len > 0: " (" & app.targetEspVer & ")" else: ""
  setText("btn-flash",
    if app.legacyEspBle: "Update Bluetooth Radio" & espTargetTag
    elif app.slotsMatchSelectedTargets(): "Re-install Firmware"
    else: "Start Update")
  setText("btn-probe", if not app.isConnected and app.hasUpdateResult: "Reconnect & Check Versions" else: "Check Current Version")
  let hasEspBin = (byId("file-esp32") != nil and jsHasFile(byId("file-esp32"))) or app.synthEsp.len > 0
  let showEspOnly = app.isConnected and not app.isUsbMode and not app.legacyEspBle and hasEspBin
  jsSetHidden(byId("btn-flash-esp-only"), not showEspOnly)
  app.syncDisclaimerGate()

  if s == 3:
    var parts: seq[string] = @[]
    if step1Ready:
      let fwVerTxt = if app.targetAppVer.len > 0: " " & app.targetAppVer else: ""
      parts.add("Firmware: verified" & fwVerTxt & " ready")
    else:
      parts.add("Firmware: incomplete or not selected (go to Step 1)")
    if app.isConnected:
      if app.legacyEspBle:
        let toEsp = if app.targetEspVer.len > 0: " to " & app.targetEspVer else: ""
        parts.add("Reader: connected via Bluetooth (legacy Bluetooth firmware) — Bluetooth radio will update" & toEsp & " first")
      else:
        let modeTxt =
          if app.isUsbMode:
            "USB-C (STM32 slots)"
          elif not app.devMode and app.lastEsp.len > 0 and app.targetEspVer.len > 0 and app.lastEsp == app.targetEspVer:
            "Bluetooth (STM32 slots; Bluetooth radio already " & app.lastEsp & ")"
          elif jsIsChecked(byId("chk-esp32")) and app.synthEsp.len > 0:
            "Bluetooth (STM32 + Bluetooth" & espTargetTag & " OTA)"
          else:
            "Bluetooth (STM32 slots)"
        let verTxt = if app.connectedVersion.len > 0: ", currently " & app.connectedVersion else: ""
        parts.add("Reader: connected via " & modeTxt & verTxt)
    elif app.hasUpdateResult:
      parts.add("Reader: disconnected after update (click Reconnect & Check Versions to reconnect)")
    else:
      parts.add("Reader: not connected (go to Step 2)")
    setText("wiz-ready-summary", parts.join(" · "))

  if focusHeading:
    jsFocus(byId("wiz-step-" & $s & "-heading"))

proc bindTabClick(app: UiApp; stepNum: int) =
  let tab = byId("tab-step-" & $stepNum)
  if tab != nil:
    tab.addEventListener("click".cstring, proc(ev: Event) =
      if stepNum <= app.maxUnlockedStep() and not app.isUpdating:
        app.showWizardStep(stepNum, focusHeading = true))

proc updateOptionWarnings() =
  let chkEsp = byId("chk-esp32")
  let warnEsp = byId("warn-esp32")
  if chkEsp != nil and warnEsp != nil:
    jsSetDisplay(warnEsp, (if not jsIsChecked(chkEsp): "block" else: "none").cstring)

  let chkRelock = byId("chk-relock")
  let warnRelock = byId("warn-relock")
  if chkRelock != nil and warnRelock != nil:
    jsSetDisplay(warnRelock, (if jsIsChecked(chkRelock): "block" else: "none").cstring)

proc setDevMode(app: UiApp; on: bool) =
  app.devMode = on
  jsBodyClass("dev-mode".cstring, on)
  let btn = byId("btn-toggle-dev")
  if btn != nil:
    btn.textContent = (if on: "Developer Mode: On" else: "Developer Mode: Off").cstring
    jsSetAttr(btn, "aria-pressed".cstring, (if on: "true" else: "false").cstring)
  if on:
    jsSetAttr(byId("log-disclosure"), "open".cstring, "open".cstring)
  updateOptionWarnings()
  app.updateEmulatorGroup()

proc attachDisconnectHandler(app: UiApp) =
  let cap = app
  app.active.onDisconnect(proc() =
    cap.isConnected = false
    cap.backend = sbNone
    if cap.activeProto != nil:
      cap.activeProto.aborted = true
    setText("conn-status", "Disconnected")
    cap.syncDisclaimerGate()
    if cap.isUpdating:
      appendLog(if cap.isUsbMode: "[USB] Disconnected (rebooting during update...)" else: "[BLE] Disconnected (rebooting during update...)")
      return
    if cap.hasUpdateResult and cap.wizStep == 3:
      setStatusLine("device-info",
        if cap.isUsbMode: "USB-C disconnected — reconnect to continue."
        else: "Bluetooth disconnected — click Check Current Version or return to Step 2 to reconnect.", "err")
      cap.showWizardStep(3)
      renderTelemetry(cap)
      appendLog(if cap.isUsbMode: "[USB] Disconnected" else: "[BLE] Disconnected")
      return
    cap.lastMcu = ""
    cap.lastChip = ""
    cap.lastAssay = ""
    cap.lastEsp = ""
    cap.gen2Verified = false
    cap.legacyEspBle = false
    cap.renderVersionLists()
    setReaderInfo("—", "—", "—", "—", "—", "—", "—")
    setStatusLine("post-update-version", "", "")
    setStatusLine("emu-connect-status", "", "")
    setStatusLine("device-info",
      if cap.isUsbMode: "USB-C disconnected — reconnect to continue."
      else: "Bluetooth disconnected — click Connect with Bluetooth to reconnect.", "err")
    showWizardStep(cap, cap.wizStep)
    renderTelemetry(cap)
    appendLog(if cap.isUsbMode: "[USB] Disconnected" else: "[BLE] Disconnected"))

proc probeDeviceInfo(app: UiApp; versionTimeoutMs: int = 8000) {.async.} =
  if not app.isConnected or app.active == nil:
    raise newException(TransportError, "Not connected. Please connect your reader in Step 2 first.")
  let proto = newStm32Protocol(app.active, initSppCodec())
  proto.log = appendLog
  app.activeProto = proto
  try:
    await proto.start()
    if not app.isUsbMode and app.backend == sbNone:
      await sleepMs(1500)
      if not app.isConnected:
        raise newException(TransportError, "Disconnected while settling")
    await proto.flushRx()
    if app.isUsbMode:
      await proto.enableDebugMode()
    var v: JsonNode
    var bleNeededRetry = false
    try:
      v = await proto.version(versionTimeoutMs)
    except TimeoutError as e:
      if not app.isConnected:
        raise e
      bleNeededRetry = not app.isUsbMode
      appendLog((if app.isUsbMode: "[USB]" else: "[BLE]") & " Retrying version check...")
      await sleepMs(500)
      await proto.flushRx()
      try:
        v = await proto.version(5000)
      except TimeoutError as e2:
        if app.isConnected and not app.isUsbMode and app.backend == sbNone and
           app.ble.hasEspOtaChars() and app.ble.deviceName().startsWith("Metrix Reader"):
          let devNm = app.ble.deviceName()
          app.legacyEspBle = true
          app.gen2Verified = true
          app.connectedVersion = "legacy-ble"
          app.lastSn = devNm
          app.lastMcu = "Pending Bluetooth update"
          app.lastChip = "Pending Bluetooth update"
          app.lastAssay = "Pending Bluetooth update"
          app.lastEsp = "Older Bluetooth firmware (update first)"
          app.renderVersionLists()
          setReaderInfo("Bluetooth (legacy)", devNm, "—", "—", "—", "—", "Older (update first)")
          appendLog("[BLE] Legacy Bluetooth firmware detected (ABF2 stalled while ABF5/ABF6 available) — keeping link open for Bluetooth OTA.")
          let btNext = if app.targetEspVer.len > 0: app.targetEspVer else: "the selected version"
          setStatusLine("device-info",
            "Connected to " & devNm & " (older Bluetooth firmware) — continue to Step 3 to update Bluetooth to " & btNext & " first.",
            "ok")
          setStatusLine("post-update-version",
            "Older Bluetooth firmware detected on " & devNm & " — run Update Bluetooth Radio first.",
            "ok")
          showWizardStep(app, app.wizStep)
          renderTelemetry(app)
          return
        raise e2
    let detectedLegacyEsp = bleNeededRetry and (not app.isUsbMode) and (app.backend == sbNone) and app.ble.hasEspOtaChars()
    app.legacyEspBle = detectedLegacyEsp
    var espV = ""
    if not app.isUsbMode and not detectedLegacyEsp:
      try:
        espV = await proto.espVersion(3000)
      except CatchableError:
        espV = ""
    elif detectedLegacyEsp:
      espV = "Older Bluetooth firmware (update first)"
      appendLog("[BLE] First CMD17* round stalled before retry — legacy Bluetooth firmware detected. Step 3 will update Bluetooth first.")
    let sn = v{"reader_sn"}.getStr("?")
    let mcu = v{"mcu_firmware_version"}.getStr("?")
    let s355 = v{"aducm355_version"}.getStr("?")
    let chip = v{"chip_config_version"}.getStr("?")
    let assay = v{"assay_manager_version"}.getStr("?")
    app.connectedVersion = mcu
    app.lastSn = sn
    app.lastMcu = mcu
    app.lastChip = chip
    app.lastAssay = assay
    app.lastEsp = espV
    app.gen2Verified = (app.backend == sbUnicorn) or isGen2ReaderReport(v)
    app.renderVersionLists()

    let connLabel =
      if app.backend == sbUnicorn: "Emulator (" & (if app.isUsbMode: "USB huart2" else: "BLE huart6") & ")"
      elif app.isUsbMode: "USB-C"
      else: "Bluetooth"
    setReaderInfo(connLabel, sn, mcu, s355, chip, assay, if espV.len > 0: espV else: "—")

    var techSummary = "Reader SN: " & sn & " | MCU FW: " & mcu &
                      " | 355 FW: " & s355 & " | Chip Config: " & chip &
                      " | Assay Mgr: " & assay
    if espV.len > 0:
      techSummary.add(" | ESP32 BLE: " & espV)
    appendLog("[INFO] " & techSummary)

    let friendly =
      if not app.gen2Verified:
        "Device did not identify as a Metrix Reader Gen 2 (reported SN: " & sn & "). Updates are blocked for safety."
      elif app.devMode:
        techSummary
      elif detectedLegacyEsp:
        "Connected to Metrix Reader Gen 2 (" & sn & ") — older Bluetooth firmware detected; see version table below"
      elif app.hasCompleteStm32Bundle():
        if app.slotsMatchSelectedTargets():
          "Connected to Metrix Reader Gen 2 (" & sn & ") — already up to date"
        else:
          "Connected to Metrix Reader Gen 2 (" & sn & ") — update available (see table below)"
      else:
        "Connected to Metrix Reader Gen 2 (" & sn & ") — current firmware: " & mcu & " (load metrix.ipa in Step 1 to check for updates)"
    setStatusLine("device-info", friendly, if app.gen2Verified: "ok" else: "err")
    var postSummary = "Device reports: Reader " & sn & " — MCU: " & mcu &
                      " · Chip: " & chip & " · Assay: " & assay
    if espV.len > 0:
      postSummary.add(" · BLE: " & espV)
    setStatusLine("post-update-version", postSummary, if app.gen2Verified: "ok" else: "err")
    showWizardStep(app, app.wizStep)
    renderTelemetry(app)
  finally:
    app.activeProto = nil

proc handleProbe(app: UiApp) {.async.} =
  if app.isUpdating or app.isProbing or app.isConnecting:
    return
  setText("run-error", "")
  app.isProbing = true
  app.showWizardStep(app.wizStep)
  try:
    if not app.isConnected and app.backend == sbNone:
      if not app.isUsbMode:
        appendLog("[BLE] Opening browser device chooser to reconnect...")
        setStatusLine("post-update-version", "Select your Metrix Reader in the Bluetooth chooser...", "")
        await app.ble.requestDevice()
        await app.ble.connect()
        app.active = app.ble
        app.isConnected = true
        app.attachDisconnectHandler()
        let nm = app.ble.deviceName()
        setText("conn-status", "BLE: " & (if nm.len > 0: nm else: "Metrix Reader"))
      else:
        appendLog("[USB] Opening browser serial port chooser to reconnect...")
        setStatusLine("post-update-version", "Select the USB Serial entry in the port chooser...", "")
        await app.usb.requestDevice()
        await app.usb.connect()
        app.active = app.usb
        app.isConnected = true
        app.attachDisconnectHandler()
        let label = app.usb.deviceName()
        setText("conn-status", "USB-C: " & label & " @ " & $app.usb.baudRate & " baud")
    await app.probeDeviceInfo()
  except CatchableError as e:
    if app.backend != sbUnicorn:
      let mode = if app.isUsbMode: "usb" else: "ble"
      jsTrackEvent(("event/fail/" & mode & "/probe").cstring, ("Probe Failed (" & mode & ")").cstring)
    setText("run-error", "[ProbeError] " & e.msg)
    appendLog("[ERROR:Probe] " & e.msg)
  finally:
    app.isProbing = false
    app.showWizardStep(app.wizStep)
    app.syncDisclaimerGate()

proc disconnectActiveIfNeeded(app: UiApp) {.async.} =
  if app.isConnected and app.active != nil:
    await app.active.disconnect()
    app.isConnected = false
    app.backend = sbNone
    app.lastMcu = ""
    app.lastChip = ""
    app.lastAssay = ""
    app.lastEsp = ""
    app.gen2Verified = false
    app.legacyEspBle = false
    app.renderVersionLists()
    setStatusLine("emu-connect-status", "", "")
    app.updateEmulatorGroup()

proc handleConnectBle(app: UiApp) {.async.} =
  setText("run-error", "")
  setText("device-info", "")
  app.hasUpdateResult = false
  app.legacyEspBle = false
  app.isConnecting = true
  setConnectButtonsDisabled(true)
  try:
    await disconnectActiveIfNeeded(app)
    appendLog("[BLE] Opening browser device chooser...")
    await app.ble.requestDevice()
    appendLog("[BLE] Connecting GATT + discovering 0xABF0 characteristics...")
    let name = app.ble.deviceName()
    let dispName = if name.len > 0: name else: "Metrix Reader"
    proc markBleConnected(infoMsg, infoKind: string) =
      app.active = app.ble
      app.backend = sbNone
      app.isUsbMode = false
      app.isConnected = true
      app.updateEmulatorGroup()
      app.attachDisconnectHandler()
      setText("conn-status", "BLE: " & dispName)
      setStatusLine("device-info", infoMsg, infoKind)

    await app.ble.connect()
    let wr = app.ble.supportsWriteResponse(Abf1)
    markBleConnected(
      "Connected — checking reader versions (if asked for a Bluetooth PIN, enter the last 6 digits of the serial number)...",
      "")
    appendLog("[BLE] Connected to " & dispName & " (ABF1 withResponse=" & $wr & ")")

    var probeOk = false
    try:
      await app.probeDeviceInfo(versionTimeoutMs = 6000)
      probeOk = app.isConnected
    except CatchableError as e:
      appendLog("[WARN] Initial probe interrupted (" & e.msg & ")")

    if not app.isConnected or (not probeOk and not app.legacyEspBle):
      appendLog("[BLE] Connection dropped during pairing — reconnecting (attempt 1/1)...")
      setStatusLine("device-info", "Finishing Bluetooth pairing — reconnecting...", "")
      await sleepMs(1500)
      try:
        await app.ble.connect()
        markBleConnected("Reconnected — reading current firmware versions...", "")
        await app.probeDeviceInfo(versionTimeoutMs = 10000)
        if app.isConnected and app.lastMcu.len > 0:
          probeOk = true
      except CatchableError as e:
        appendLog("[WARN] Reconnect attempt 1/1 failed (" & e.msg & ")")

    if not app.isConnected or (app.lastMcu.len == 0 and not app.legacyEspBle):
      raise newException(TransportError,
        "Bluetooth disconnected after pairing — click Connect with Bluetooth again, forget the reader in OS Bluetooth settings if it keeps disconnecting, or use USB-C.")
    jsTrackEvent("event/connect-ble", "Connected via Bluetooth")
    if app.lastMcu.len > 0:
      let tag = sanitizeFwTag(app.lastMcu)
      jsTrackEvent(("event/from-fw/" & tag).cstring, ("Reader Firmware " & tag).cstring)
    if app.legacyEspBle:
      jsTrackEvent("event/legacy-esp-detected", "Legacy Bluetooth Firmware Detected")
  except CatchableError as e:
    if not e.msg.contains("User cancelled"):
      jsTrackEvent("event/connect-ble-failed", "Bluetooth Connect Failed")
      let kind = classifyConnectBleFail(e.msg)
      jsTrackEvent(("event/fail/ble/connect-" & kind).cstring, ("Bluetooth Connect Failed (" & kind & ")").cstring)
    app.isConnected = false
    app.lastMcu = ""
    app.renderVersionLists()
    setText("conn-status", "Disconnected")
    setStatusLine("device-info", e.msg, "err")
    setText("run-error", "[Error] " & e.msg)
    appendLog("[ERROR] " & e.msg)
  finally:
    app.isConnecting = false
    setConnectButtonsDisabled(false)
    showWizardStep(app, app.wizStep)

proc handleConnectUsb(app: UiApp) {.async.} =
  setText("run-error", "")
  setText("device-info", "")
  app.hasUpdateResult = false
  app.legacyEspBle = false
  app.isConnecting = true
  setConnectButtonsDisabled(true)
  try:
    await disconnectActiveIfNeeded(app)
    appendLog("[USB] Opening browser serial port chooser (select USB Serial)...")
    await app.usb.requestDevice()
    appendLog("[USB] Probing STM32 USART2 (460800 -> 115200 8N1)...")
    await app.usb.connect()
    app.active = app.usb
    app.backend = sbNone
    app.isUsbMode = true
    app.isConnected = true
    app.updateEmulatorGroup()
    app.attachDisconnectHandler()
    let label = app.usb.deviceName()
    setText("conn-status", "USB-C: " & label & " @ " & $app.usb.baudRate & " baud")
    setStatusLine("device-info", "Connected via USB-C (" & label & ") — reading current firmware versions...", "")
    appendLog("[USB] Connected to " & label & " at " & $app.usb.baudRate & " 8N1")
    await app.probeDeviceInfo()
    jsTrackEvent("event/connect-usb", "Connected via USB-C")
    if app.lastMcu.len > 0:
      let tag = sanitizeFwTag(app.lastMcu)
      jsTrackEvent(("event/from-fw/" & tag).cstring, ("Reader Firmware " & tag).cstring)
  except CatchableError as e:
    if not e.msg.contains("No port selected"):
      jsTrackEvent("event/connect-usb-failed", "USB-C Connect Failed")
      let kind = classifyConnectUsbFail(e.msg)
      jsTrackEvent(("event/fail/usb/connect-" & kind).cstring, ("USB-C Connect Failed (" & kind & ")").cstring)
    app.isConnected = false
    app.lastMcu = ""
    app.renderVersionLists()
    setText("conn-status", "Disconnected")
    setStatusLine("device-info", e.msg, "err")
    setText("run-error", "[Error] " & e.msg)
    appendLog("[ERROR] " & e.msg)
  finally:
    app.isConnecting = false
    setConnectButtonsDisabled(false)
    showWizardStep(app, app.wizStep)

proc handleConnectUnicorn(app: UiApp) {.async.} =
  setText("run-error", "")
  setText("device-info", "")
  setStatusLine("emu-connect-status", "Connecting to emulator...", "")
  app.hasUpdateResult = false
  app.legacyEspBle = false
  app.isConnecting = true
  setConnectButtonsDisabled(true)
  try:
    await disconnectActiveIfNeeded(app)
    if app.unicorn == nil:
      app.unicorn = newUnicornBridgeTransport("http://127.0.0.1:8676")
    let cap = app
    app.unicorn.onStateChange = proc() = renderTelemetry(cap)
    app.unicorn.onSerialLog = proc(msg: string) = appendLog("[STM32 UART] " & msg)
    appendLog("[UNICORN] Connecting to http://127.0.0.1:8676 ...")
    await app.unicorn.connect()
    app.active = app.unicorn
    app.backend = sbUnicorn
    app.isUsbMode = not app.unicorn.bleMode
    app.isConnected = true
    jsSetChecked(byId("sim-ble-mode"), app.unicorn.bleMode)
    app.attachDisconnectHandler()
    setText("conn-status", "Emulator (" & (if app.unicorn.bleMode: "BLE huart6" else: "USB huart2") & ")")
    appendLog("[UNICORN] Connected to live STM32F4 ARM Cortex-M4F emulator.")
    renderTelemetry(app)
    await app.probeDeviceInfo()
  except CatchableError as e:
    app.isConnected = false
    app.backend = sbNone
    app.lastMcu = ""
    app.renderVersionLists()
    setText("conn-status", "Disconnected")
    setStatusLine("device-info", e.msg, "err")
    setStatusLine("emu-connect-status", e.msg, "err")
    setText("run-error", "[EmulatorError] " & e.msg)
    appendLog("[ERROR:Emulator] " & e.msg)
  finally:
    app.isConnecting = false
    setConnectButtonsDisabled(false)
    showWizardStep(app, app.wizStep)

proc verifyEsp32AfterReboot(t: Transport; graceMs: int; timeoutMs: int = 10000): Future[string] {.async.} =
  appendLog("[ESP32] Waiting reboot grace (" & $graceMs & " ms) before reconnect...")
  await sleepMs(graceMs)
  let deadline = nowMs() + float(timeoutMs)
  var reconnected = false
  while nowMs() < deadline:
    try:
      await t.connect()
      reconnected = true
      break
    except CatchableError:
      await sleepMs(1000)
  if not reconnected:
    raise newException(TransportError, "Could not reconnect after ESP32 reboot within " & $(timeoutMs div 1000) & "s")
  let proto = newStm32Protocol(t, initSppCodec())
  proto.log = appendLog
  await proto.start()
  let ver = await proto.espVersion(10000)
  appendLog("[ESP32] Reconnected. Reported ESP32 version: " & ver)
  return ver

proc handleFlash(app: UiApp; espOnly: bool = false) {.async.} =
  if app.isUpdating or app.isProbing or app.isConnecting:
    return
  setText("file-error", "")
  setText("run-error", "")
  setStatusLine("post-update-version", "", "")
  jsSetDisplay(byId("wiz-powercycle-tip"), "none".cstring)
  app.isUpdating = true
  app.hasUpdateResult = false
  app.showWizardStep(app.wizStep)
  var flashSucceeded = false
  var failKind = ""
  var stage = "preflight"
  try:
    if not jsIsChecked(byId("chk-acknowledge-warning")):
      raise newException(UpdaterError,
        "You must acknowledge the warning before starting a firmware update.")
    if not app.isConnected or app.active == nil:
      raise newException(TransportError, "Reader not connected. Please connect your reader in Step 2 first.")
    if not app.gen2Verified and app.backend != sbUnicorn:
      raise newException(UpdaterError,
        "Connected device did not identify as a Metrix Reader Gen 2. This updater only supports Gen 2 readers.")
    let doEspOnly = espOnly or app.legacyEspBle
    if app.backend != sbUnicorn:
      if doEspOnly:
        jsTrackEvent("event/update-start-esp-only", "Update Started (Bluetooth Radio)")
      elif app.isUsbMode:
        jsTrackEvent("event/update-start-usb", "Update Started (USB-C)")
      else:
        jsTrackEvent("event/update-start-ble", "Update Started (Bluetooth)")
    if doEspOnly:
      if app.isUsbMode:
        raise newException(UpdaterError,
          "Bluetooth firmware update requires a Bluetooth connection (Step 2 -> Connect with Bluetooth).")
      let esp = await app.validateInputOrSynth("file-esp32", pkEsp32App, app.synthEsp)
      if not esp.present:
        raise newException(PayloadError, "No valid ESP32 Bluetooth firmware (.bin) is loaded.")
      let proto = newStm32Protocol(app.active, initSppCodec())
      proto.log = appendLog
      app.activeProto = proto
      let capDev = app.devMode
      let confirmCb: ConfirmCb = proc(msg: string): Future[bool] =
        if not capDev:
          let fut = newPromise[bool](proc(resolve: proc(v: bool)) = resolve(true))
          return fut
        jsShowConfirm(byId("confirm-modal"), byId("confirm-msg"),
                      byId("confirm-yes"), byId("confirm-no"), msg.cstring)
      let paceMs = if app.backend != sbNone: 0 else: DefaultPace256Ms
      let stepMs = if app.backend == sbNone: DefaultVersionStepMs else: 50
      var ctx = UpdateContext(
        transport: app.active,
        protocol: proto,
        payloadBytes: esp.bytes,
        chunkSize: Abf1ChunkDefault,
        pace256Ms: paceMs,
        confirm: confirmCb,
        log: appendLog,
        onProgress: proc(pct: int; msg: string) = setProgress(pct, msg),
        relock: false,
        cfgCmd: "",
        cfgPrompt: "",
        tPrompt: DefaultPromptMs,
        tSizeEcho: DefaultSizeEchoMs,
        tSuccess: DefaultSuccessMs,
        tVersionPoll: DefaultVersionPollMs,
        tVersionStep: stepMs
      )
      stage = "esp32-only"
      setProgress(4, "Preparing Bluetooth radio update...")
      appendLog("[ESP32] Starting standalone ESP32 BLE OTA (ABF5/ABF6)...")
      await runEsp32Ota(ctx)
      let grace = if app.backend == sbNone: DefaultRebootGraceMs else: 80
      try:
        let verifiedVer = await verifyEsp32AfterReboot(app.active, grace, timeoutMs = 10000)
        app.isConnected = true
        app.legacyEspBle = false
        app.attachDisconnectHandler()
        if app.backend == sbNone and not app.isUsbMode:
          let nm = app.ble.deviceName()
          setText("conn-status", "BLE: " & (if nm.len > 0: nm else: "Metrix Reader"))
        try:
          await app.probeDeviceInfo(versionTimeoutMs = 6000)
        except CatchableError as pe:
          appendLog("[WARN] Post-ESP32 STM32 check skipped: " & pe.msg)
        app.lastEsp = verifiedVer
        app.renderVersionLists()
        let allUpdated = app.slotsMatchSelectedTargets()
        let nextMainTxt = if app.targetAppVer.len > 0: app.targetAppVer else: "the selected"
        let doneMsg =
          if allUpdated:
            "✓ Bluetooth updated to " & verifiedVer & "! All firmware slots match the selected bundle."
          else:
            "✓ Bluetooth updated to " & verifiedVer & "! Click Start Update again to install the main " & nextMainTxt & " reader firmware."
        setProgress(100, "✓ Bluetooth update complete (" & verifiedVer & ")", ok = true)
        if allUpdated:
          jsSetClass(byId("tab-step-3"), "done", true)
        setStatusLine("post-update-version", doneMsg, "ok")
      except CatchableError as e:
        appendLog("[INFO] ESP32 rebooted after transfer (" & e.msg & "); awaiting manual power cycle / reconnect.")
        app.isConnected = false
        app.legacyEspBle = false
        app.lastMcu = ""
        app.lastChip = ""
        app.lastAssay = ""
        app.lastEsp = ""
        app.renderVersionLists()
        setText("conn-status", "Disconnected")
        jsSetDisplay(byId("wiz-powercycle-tip"), "none".cstring)
        setProgress(100, "✓ Bluetooth firmware transfer finished!", ok = true)
        setStatusLine("post-update-version",
          "Unplug power for 3 seconds (or tap the reset pinhole once), plug back in, then click Reconnect & Check Versions.",
          "ok")
        jsSetClass(byId("tab-step-3"), "done", true)
      renderTelemetry(app)
      flashSucceeded = true
      if app.backend != sbUnicorn:
        jsTrackEvent("event/update-ok-esp-only", "Update Succeeded (Bluetooth Radio)")
      return

    let appPayload = await app.validateInputOrSynth("file-app", pkStm32App, app.synthApp)
    let assay = await app.validateInputOrSynth("file-assay", pkStm32AssayConfig, app.synthAssay)
    let chip = await app.validateInputOrSynth("file-chip", pkStm32ChipConfig, app.synthChip)

    if not (appPayload.present and assay.present and chip.present):
      var missing: seq[string] = @[]
      if not chip.present: missing.add("Chip Config (CMD01)")
      if not assay.present: missing.add("Assay Config (CMD02)")
      if not appPayload.present: missing.add("Main Application (CMD03)")
      raise newException(PayloadError,
        "Partial updates are disallowed. Missing required STM32 files: " & missing.join(", ") &
        ". Please select the official .ipa or all 3 STM32 .bin files together.")

    let espChecked = jsIsChecked(byId("chk-esp32"))
    var includeEsp = false
    var esp: tuple[present: bool, bytes: seq[byte]] = (false, newSeq[byte](0))
    if espChecked:
      if app.isUsbMode:
        appendLog("[ESP32] Connected over USB-C: skipping ESP32 BLE OTA (ABF5/ABF6 requires Bluetooth; updating all 3 STM32 slots).")
      elif not app.devMode and app.lastEsp.len > 0 and app.targetEspVer.len > 0 and app.lastEsp == app.targetEspVer:
        appendLog("[ESP32] Bluetooth radio is already " & app.lastEsp & "; skipping redundant ESP32 re-flash.")
      else:
        esp = await app.validateInputOrSynth("file-esp32", pkEsp32App, app.synthEsp)
        if not esp.present:
          raise newException(PayloadError, "ESP32 BLE OTA is enabled, but no valid ESP32 .bin image is loaded.")
        includeEsp = true

    let relock = if app.devMode: jsIsChecked(byId("chk-relock")) else: false
    let proto = newStm32Protocol(app.active, initSppCodec())
    proto.log = appendLog
    app.activeProto = proto

    let capDev = app.devMode
    let confirmCb: ConfirmCb = proc(msg: string): Future[bool] =
      if not capDev:
        let fut = newPromise[bool](proc(resolve: proc(v: bool)) = resolve(true))
        return fut
      jsShowConfirm(byId("confirm-modal"), byId("confirm-msg"),
                    byId("confirm-yes"), byId("confirm-no"), msg.cstring)

    let paceMs = if app.backend != sbNone: 0 elif app.isUsbMode: 38 else: BleAbf1Pace256Ms
    let stepMs = if app.backend == sbNone: DefaultVersionStepMs else: 50
    let chunkSz = if app.isUsbMode and app.backend == sbNone: 128 else: Abf1ChunkDefault

    var ctx = UpdateContext(
      transport: app.active,
      protocol: proto,
      payloadBytes: @[],
      chunkSize: chunkSz,
      pace256Ms: paceMs,
      confirm: confirmCb,
      log: appendLog,
      relock: relock,
      cfgCmd: "",
      cfgPrompt: "",
      tPrompt: DefaultPromptMs,
      tSizeEcho: DefaultSizeEchoMs,
      tSuccess: DefaultSuccessMs,
      tVersionPoll: DefaultVersionPollMs,
      tVersionStep: stepMs
    )

    setProgress(8, "Preparing reader for update...")

    if chip.present:
      stage = "chip"
      setProgress(15, "Updating test types (Chip Config)...")
      appendLog("[CHIP] Starting STM32 chip config update (CMD01 -> 0x08078000)...")
      ctx.payloadBytes = chip.bytes
      ctx.cfgCmd = CmdChip
      ctx.cfgPrompt = MatchPromptChip
      ctx.relock = relock and not assay.present and not appPayload.present
      ctx.onProgress = proc(pct: int; msg: string) =
        setProgress(15 + (pct * 15) div 100, "Updating test types (" & msg & ")...")
      let res = await runConfig(ctx)
      appendLog("[CHIP] Complete. relocked=" & $res.relocked)

    if assay.present:
      stage = "assay"
      setProgress(35, "Updating test procedures (Assay Config)...")
      appendLog("[ASSAY] Starting STM32 assay config update (CMD02 -> 0x08070000)...")
      ctx.payloadBytes = assay.bytes
      ctx.cfgCmd = CmdAssay
      ctx.cfgPrompt = MatchPromptAssay
      ctx.relock = relock and not appPayload.present
      ctx.onProgress = proc(pct: int; msg: string) =
        setProgress(35 + (pct * 15) div 100, "Updating test procedures (" & msg & ")...")
      let res = await runConfig(ctx)
      appendLog("[ASSAY] Complete. relocked=" & $res.relocked)

    var needsPowerCycle = false
    if appPayload.present:
      stage = "app"
      let expAppVer =
        if app.targetAppVer.len > 0: app.targetAppVer
        else: extractPayloadVersion(pkStm32App, appPayload.bytes)
      ctx.expectedVersion = expAppVer
      setProgress(55, "Installing main reader firmware (keep reader powered)...")
      appendLog("[APP] Starting STM32 application update (CMD03 -> staging 0x08040000)...")
      ctx.payloadBytes = appPayload.bytes
      ctx.relock = relock
      ctx.onProgress = proc(pct: int; msg: string) =
        setProgress(55 + (pct * 33) div 100, "Installing main reader firmware (" & msg & ")...")
      let res = await runApp(ctx)
      appendLog("[APP] Complete. Version=" & res.newVersion & " relocked=" & $res.relocked)
      app.connectedVersion = res.newVersion
      if not app.isUsbMode and res.newVersion.len > 0 and
         (res.newVersion != app.lastMcu or (expAppVer.len > 0 and res.newVersion == expAppVer)):
        app.isConnected = true
        app.attachDisconnectHandler()
      if expAppVer.len > 0 and res.newVersion.len > 0 and res.newVersion != expAppVer and res.newVersion != "2.2.0":
        needsPowerCycle = true

    if esp.present:
      stage = "esp32"
      if includeEsp and app.backend == sbNone and not app.isConnected:
        appendLog("[ESP32] Reconnecting over Bluetooth before ESP32 radio update...")
        await app.active.connect()
        app.isConnected = true
        app.attachDisconnectHandler()
      setProgress(80, "Updating Bluetooth firmware (reader will restart briefly)...")
      appendLog("[ESP32] Starting ESP32 self-OTA LAST (ABF5/ABF6)...")
      ctx.payloadBytes = esp.bytes
      ctx.onProgress = proc(pct: int; msg: string) = setProgress(80 + (pct * 18) div 100, msg)
      await runEsp32Ota(ctx)
      let grace = if app.backend == sbNone: DefaultRebootGraceMs else: 80
      try:
        let espVer = await verifyEsp32AfterReboot(app.active, grace, timeoutMs = 10000)
        app.lastEsp = espVer
        app.isConnected = true
        app.attachDisconnectHandler()
        if app.backend == sbNone and not app.isUsbMode:
          let nm = app.ble.deviceName()
          setText("conn-status", "BLE: " & (if nm.len > 0: nm else: "Metrix Reader"))
      except CatchableError as e:
        appendLog("[INFO] ESP32 rebooted after transfer (" & e.msg & "); power-cycle reader to finish.")
        needsPowerCycle = true
        app.isConnected = false
        setText("conn-status", "Disconnected")

    appendLog("[DONE] All selected updates finished cleanly.")
    if not needsPowerCycle:
      stage = "post-probe"
      try:
        if not app.isConnected and app.active != nil and not app.isUsbMode and app.backend == sbNone:
          await app.active.connect()
          app.isConnected = true
          app.attachDisconnectHandler()
        let savedEsp = app.lastEsp
        await app.probeDeviceInfo()
        if savedEsp.len > 0 and app.lastEsp.len == 0:
          app.lastEsp = savedEsp
          app.renderVersionLists()
      except CatchableError as e:
        appendLog("[WARN] Post-update version read-back skipped: " & e.msg)
    if needsPowerCycle:
      jsSetDisplay(byId("wiz-powercycle-tip"), "block".cstring)
      setProgress(95, "Transfer complete — unplug power for 2 seconds and plug back in to activate.")
    else:
      let reportedVer = if app.connectedVersion.len > 0: app.connectedVersion else: "unknown"
      let doneMsg = "✓ Update complete! Reader now reports " & reportedVer & " and is ready for new Metrix tests."
      setProgress(100, doneMsg, ok = true)
      jsSetClass(byId("tab-step-3"), "done", true)
    renderTelemetry(app)
    flashSucceeded = true
    if app.backend != sbUnicorn:
      if app.isUsbMode:
        jsTrackEvent("event/update-ok-usb", "Update Succeeded (USB-C)")
      else:
        jsTrackEvent("event/update-ok-ble", "Update Succeeded (Bluetooth)")
  except PayloadError as e:
    failKind = "payload"
    setText("file-error", "[PayloadError] " & e.msg)
    setText("run-error", e.msg)
    setProgress(0, "")
    appendLog("[ERROR:PayloadError] " & e.msg)
  except SizeMismatch as e:
    failKind = "size"
    setText("run-error", "[SizeMismatch] " & e.msg & " Unplug power for 5 seconds, reconnect with a USB-C data cable, and retry.")
    appendLog("[ERROR:SizeMismatch] " & e.msg)
  except FlashError as e:
    failKind = "flash"
    setText("run-error", "[FlashError] " & e.msg & " Unplug power for 5 seconds, reconnect with a USB-C data cable, and retry.")
    appendLog("[ERROR:FlashError] " & e.msg)
  except TimeoutError as e:
    failKind = "timeout"
    setText("run-error", "[TimeoutError] " & e.msg & " Unplug power for 5 seconds, reconnect with a USB-C data cable, and retry.")
    appendLog("[ERROR:TimeoutError] " & e.msg)
  except UnexpectedReply as e:
    failKind = "reply"
    setText("run-error", "[UnexpectedReply] " & e.msg & " Unplug power for 5 seconds, reconnect with a USB-C data cable, and retry.")
    appendLog("[ERROR:UnexpectedReply] " & e.msg)
  except TransportError as e:
    failKind = "transport"
    setText("run-error", "[TransportError] " & e.msg & " Unplug power for 5 seconds, reconnect with a USB-C data cable, and retry.")
    appendLog("[ERROR:TransportError] " & e.msg)
  except UpdaterError as e:
    failKind = "other"
    setText("run-error", "[UpdaterError] " & e.msg & " Unplug power for 5 seconds, reconnect with a USB-C data cable, and retry.")
    appendLog("[ERROR:UpdaterError] " & e.msg)
  except CatchableError as e:
    failKind = "other"
    setText("run-error", "[Error] " & e.msg & " Unplug power for 5 seconds, reconnect with a USB-C data cable, and retry.")
    appendLog("[ERROR] " & e.msg)
  finally:
    if not flashSucceeded and app.backend != sbUnicorn:
      jsTrackEvent("event/update-failed", "Update Failed")
      let mode = if app.isUsbMode: "usb" else: "ble"
      let fk = if failKind.len > 0: failKind else: "other"
      jsTrackEvent(("event/update-fail-" & fk).cstring, ("Update Failed (" & fk & ")").cstring)
      jsTrackEvent(("event/fail/" & mode & "/" & stage & "-" & fk).cstring,
        ("Update Failed (" & mode & " " & stage & " " & fk & ")").cstring)
    app.activeProto = nil
    app.isUpdating = false
    app.hasUpdateResult = true
    if app.active != nil and app.isConnected:
      app.attachDisconnectHandler()
    setConnectButtonsDisabled(false)
    renderTelemetry(app)
    app.showWizardStep(app.wizStep)
    app.syncDisclaimerGate()

proc readCartConfig(): tuple[sid: int, posSet: set[0..3], posArr: seq[int],
                             ffdOk, htrOk, peakOk, aduOk, remAfter: bool] =
  let sidStr = $jsGetValue(byId("sim-cartridge"))
  result.sid = (try: parseInt(sidStr) except CatchableError: 1)
  result.posArr = @[]
  for ch in 0 ..< 4:
    if jsIsChecked(byId("sim-ch" & $ch)):
      result.posSet.incl(ch)
      result.posArr.add(ch)
  result.ffdOk = jsIsChecked(byId("sim-ffd-ok"))
  result.htrOk = jsIsChecked(byId("sim-heater-ok"))
  result.peakOk = jsIsChecked(byId("sim-peak-ok"))
  result.aduOk = jsIsChecked(byId("sim-adu-ok"))
  result.remAfter = jsIsChecked(byId("sim-remove-after"))

proc handleSimRunTest(app: UiApp) {.async.} =
  setText("run-error", "")
  let btn = byId("btn-sim-run-test")
  jsSetDisabled(btn, true)
  try:
    if not app.isConnected or app.backend != sbUnicorn or app.unicorn == nil:
      raise newException(TransportError, "Connect Emulator in Step 2 first.")
    let cfg = readCartConfig()
    let logTxt = await app.unicorn.runCartridge(
      cfg.sid, cfg.posArr, cfg.ffdOk, cfg.htrOk, cfg.peakOk, cfg.aduOk, cfg.remAfter)
    setText("sim-test-log", if logTxt.len > 0: logTxt else: "Emulator cartridge test executed.")
    appendLog("[EMULATOR:TEST] ID=" & $cfg.sid & " finished.")
    renderTelemetry(app)
  except CatchableError as e:
    setText("run-error", "[TestError] " & e.msg)
    appendLog("[ERROR:SimTest] " & e.msg)
  finally:
    jsSetDisabled(btn, false)

proc handleSimRemoveCartridge(app: UiApp) {.async.} =
  if not app.isConnected or app.backend != sbUnicorn or app.unicorn == nil: return
  let msg = await app.unicorn.removeCartridge()
  setText("sim-test-log", msg)
  renderTelemetry(app)

proc handleSimLockCmd(app: UiApp; cmd: string) {.async.} =
  if not app.isConnected or app.backend != sbUnicorn or app.unicorn == nil:
    setText("run-error", "Connect Emulator in Step 2 first.")
    return
  try:
    let proto = newStm32Protocol(app.active, initSppCodec())
    proto.log = appendLog
    await proto.start()
    await proto.sendCommand(cmd)
    if app.active.isSerial():
      discard await proto.expectReply(@["Unlocked", "Locked", AckOk, "Cannot switch"], 3000)
    else:
      discard await proto.expectReply(@[AckOk, AckFlashErr], 3000)
    await app.unicorn.pollState()
    renderTelemetry(app)
  except CatchableError as e:
    setText("run-error", "[CmdError] " & e.msg)

proc handleSimReset(app: UiApp) {.async.} =
  if app.backend != sbUnicorn or app.unicorn == nil: return
  let bleOn = jsIsChecked(byId("sim-ble-mode"))
  await app.unicorn.resetSim(bleMode = bleOn)
  app.isUsbMode = not bleOn
  setText("conn-status", "Emulator (" & (if app.unicorn.bleMode: "BLE huart6" else: "USB huart2") & ")")
  setText("sim-test-log", "Unicorn ARM Cortex-M4F cold-reset complete.")
  renderTelemetry(app)

const PresetDefs = [
  ("preset-neg",     false, false, false, true,  "Negative (0x08) — IC only"),
  ("preset-covid",   true,  false, false, true,  "COVID+ (0x09) — CH0 + IC"),
  ("preset-flua",    false, true,  false, true,  "Flu A+ (0x0A) — CH1 + IC"),
  ("preset-flub",    false, false, true,  true,  "Flu B+ (0x0C) — CH2 + IC"),
  ("preset-co",      true,  true,  false, true,  "COVID+FluA (0x0B) — CH0 + CH1 + IC"),
  ("preset-invalid", false, false, false, false, "Invalid (0x00) — No IC")
]

proc syncPresetHighlight() =
  let ch0 = jsIsChecked(byId("sim-ch0"))
  let ch1 = jsIsChecked(byId("sim-ch1"))
  let ch2 = jsIsChecked(byId("sim-ch2"))
  let ch3 = jsIsChecked(byId("sim-ch3"))
  let sensorsOk = jsIsChecked(byId("sim-ffd-ok")) and jsIsChecked(byId("sim-heater-ok")) and
                  jsIsChecked(byId("sim-peak-ok")) and jsIsChecked(byId("sim-adu-ok"))
  var activeLabel = ""
  for p in PresetDefs:
    let match = sensorsOk and ch0 == p[1] and ch1 == p[2] and ch2 == p[3] and ch3 == p[4]
    let btn = byId(p[0])
    if btn != nil:
      jsSetClass(btn, "active", match)
      jsSetAttr(btn, "aria-pressed".cstring, (if match: "true" else: "false").cstring)
    if match:
      activeLabel = p[5]
  if activeLabel.len > 0:
    setText("preset-status", "Next test preset: " & activeLabel)
  else:
    setText("preset-status", "Next test: Custom channels / sensor fault")

proc setChannelPreset(ch0, ch1, ch2, ch3: bool) =
  jsSetChecked(byId("sim-ch0"), ch0)
  jsSetChecked(byId("sim-ch1"), ch1)
  jsSetChecked(byId("sim-ch2"), ch2)
  jsSetChecked(byId("sim-ch3"), ch3)
  jsSetChecked(byId("sim-ffd-ok"), true)
  jsSetChecked(byId("sim-heater-ok"), true)
  jsSetChecked(byId("sim-peak-ok"), true)
  jsSetChecked(byId("sim-adu-ok"), true)
  syncPresetHighlight()

proc jsSetTextColor(el: Element; c: cstring) {.importjs: "(function(e, col){ if (e) e.style.color = col; })(#, #)".}

proc setVerifyStatus(verifyId, text: string; ok: bool; clearErr = false) =
  let el = byId(verifyId)
  if el == nil: return
  if text.len == 0:
    el.textContent = "".cstring
    jsSetTextColor(el, "".cstring)
  elif ok:
    el.textContent = ("✓ " & text).cstring
    jsSetTextColor(el, "#3fb950".cstring)
    if clearErr: setText("file-error", "")
  else:
    el.textContent = ("✗ " & text).cstring
    jsSetTextColor(el, "#ff8080".cstring)

proc inspectOneSlot(app: UiApp; fileId, verifyId: string; kind: PayloadKind;
                    synthBytes: seq[byte]; logEach = false): Future[tuple[checked, ok: bool]] {.async.} =
  let el = byId(fileId)
  var bytes: seq[byte] = @[]
  var srcTag = ""
  if el != nil and jsHasFile(el):
    try:
      bytes = await readInputBytes(fileId)
      srcTag = "file"
    except CatchableError as e:
      setVerifyStatus(verifyId, e.msg, false)
      setText("file-error", "[PayloadError] " & e.msg)
      return (true, false)
  elif app.synthLoaded and synthBytes.len > 0:
    bytes = synthBytes
    srcTag = "synthetic"
  else:
    setVerifyStatus(verifyId, "", true)
    return (false, true)

  try:
    let summary = inspectPayload(kind, bytes)
    setVerifyStatus(verifyId, summary, true)
    if logEach:
      appendLog("[VERIFY:" & fileId & " (" & srcTag & ")] " & summary)
    return (true, true)
  except PayloadError as e:
    setVerifyStatus(verifyId, e.msg, false)
    setText("file-error", "[PayloadError] " & e.msg)
    if logEach:
      appendLog("[VERIFY FAIL:" & fileId & "] " & e.msg)
    return (true, false)

proc verifyAllSelectedFiles(app: UiApp; logEach = true) {.async.} =
  setText("file-error", "")
  let r1 = await app.inspectOneSlot("file-app", "verify-file-app", pkStm32App, app.synthApp, logEach)
  let r2 = await app.inspectOneSlot("file-assay", "verify-file-assay", pkStm32AssayConfig, app.synthAssay, logEach)
  let r3 = await app.inspectOneSlot("file-chip", "verify-file-chip", pkStm32ChipConfig, app.synthChip, logEach)
  let espPresent = jsIsChecked(byId("chk-esp32")) or
                   (byId("file-esp32") != nil and jsHasFile(byId("file-esp32"))) or
                   app.synthEsp.len > 0
  let r4 =
    if espPresent:
      await app.inspectOneSlot("file-esp32", "verify-file-esp32", pkEsp32App, app.synthEsp, logEach)
    else:
      setVerifyStatus("verify-file-esp32", "", true)
      (false, true)

  var count = 0
  for r in [r1, r2, r3, r4]:
    if r.checked: inc count
  let allOk = r1.ok and r2.ok and r3.ok and r4.ok
  let allStm32 = app.hasCompleteStm32Bundle()

  if logEach:
    let stEl = byId("synth-status")
    if count == 0:
      setText("synth-status", "No firmware files selected yet.")
      jsSetTextColor(stEl, "#ff8080".cstring)
      setText("file-error", "No firmware files selected yet.")
    elif not allOk:
      setText("synth-status", "✗ Verification failed — check red slot errors below.")
      jsSetTextColor(stEl, "#ff8080".cstring)
    elif not allStm32:
      let msg = "✗ Incomplete STM32 set (" & $count & " valid slot(s), but Chip + Assay + Main App are all required together)."
      setText("synth-status", msg)
      jsSetTextColor(stEl, "#ff8080".cstring)
      setText("file-error", msg)
    else:
      let msg = "✓ Verified " & $count & " firmware slot(s): headers, sizes & SHA-256 valid."
      setText("synth-status", msg)
      jsSetTextColor(stEl, "#3fb950".cstring)
      appendLog("[VERIFY] " & msg)

proc jsToBytes(u8: JsObject): seq[byte] =
  let n = jsUint8Len(u8)
  result = newSeq[byte](n)
  for i in 0 ..< n:
    result[i] = jsUint8Get(u8, i)

proc handleBundleInput(app: UiApp) {.async.} =
  setStatusLine("bundle-status", "Checking firmware files...", "")
  setText("file-error", "")
  setText("synth-status", "")
  try:
    let items = await jsExtractBundleFiles(byId("file-bundle"))
    let cnt = jsJsLen(items)
    if cnt == 0:
      setStatusLine("bundle-status", "", "")
      return
    app.synthApp = @[]
    app.synthAssay = @[]
    app.synthChip = @[]
    app.synthEsp = @[]
    app.targetAppVer = ""
    app.targetAssayVer = ""
    app.targetChipVer = ""
    app.targetEspVer = ""
    app.synthLoaded = false
    for fid in ["file-app", "file-assay", "file-chip", "file-esp32"]:
      jsClearFileOnInput(byId(fid))
    for vid in ["verify-file-app", "verify-file-assay", "verify-file-chip", "verify-file-esp32"]:
      setVerifyStatus(vid, "", true)

    var matched = 0
    for i in 0 ..< cnt:
      let name = $jsItemName(items, i)
      let rawBytes = jsItemBytes(items, i)
      let bytes = jsToBytes(rawBytes)
      if bytes.len == Stm32AppSize:
        discard validatePayload(pkStm32App, bytes)
        app.synthApp = bytes
        app.targetAppVer = extractPayloadVersion(pkStm32App, bytes, name)
        jsSetFileOnInput(byId("file-app"), name.cstring, rawBytes)
        inc matched
      elif bytes.len == Stm32ConfigSize:
        var matchedCfg = false
        try:
          discard validatePayload(pkStm32ChipConfig, bytes)
          app.synthChip = bytes
          app.targetChipVer = extractPayloadVersion(pkStm32ChipConfig, bytes, name)
          jsSetFileOnInput(byId("file-chip"), name.cstring, rawBytes)
          matchedCfg = true
          inc matched
        except PayloadError:
          discard
        if not matchedCfg:
          discard validatePayload(pkStm32AssayConfig, bytes)
          app.synthAssay = bytes
          app.targetAssayVer = extractPayloadVersion(pkStm32AssayConfig, bytes, name)
          jsSetFileOnInput(byId("file-assay"), name.cstring, rawBytes)
          inc matched
      elif bytes.len >= 512 and bytes[0] == EspMagic:
        discard validatePayload(pkEsp32App, bytes)
        app.synthEsp = bytes
        app.targetEspVer = extractPayloadVersion(pkEsp32App, bytes, name)
        jsSetFileOnInput(byId("file-esp32"), name.cstring, rawBytes)
        inc matched
      else:
        appendLog("[BUNDLE] Skipped unrecognized file " & name & " (" & $bytes.len & " B)")

    if matched == 0:
      raise newException(PayloadError,
        "No valid Metrix firmware files were found inside that selection.")

    let allStm32Ready =
      app.synthChip.len == Stm32ConfigSize and
      app.synthAssay.len == Stm32ConfigSize and
      app.synthApp.len == Stm32AppSize

    await verifyAllSelectedFiles(app, logEach = false)

    if not allStm32Ready:
      app.synthLoaded = false
      var missing: seq[string] = @[]
      if app.synthChip.len == 0: missing.add("Chip Config")
      if app.synthAssay.len == 0: missing.add("Assay Config")
      if app.synthApp.len == 0: missing.add("Main Firmware")
      let errMsg = "Incomplete selection: missing " & missing.join(", ") &
                   ". Select the .ipa file or all 3 STM32 .bin files together (partial flashing is disallowed)."
      setStatusLine("bundle-status", "✗ " & errMsg, "err")
      setText("file-error", errMsg)
      setText("synth-status", "✗ " & errMsg)
      jsSetTextColor(byId("synth-status"), "#ff8080".cstring)
      showWizardStep(app, app.wizStep)
      appendLog("[ERROR:Bundle] " & errMsg)
      jsTrackEvent("event/firmware-load-error", "Firmware Load Error")
      return

    app.synthLoaded = true
    jsTrackEvent("event/firmware-loaded", "Firmware Bundle Loaded")
    var foundParts: seq[string] = @["Chip config", "Assay config", "Main firmware"]
    if app.synthEsp.len > 0:
      foundParts.add("Bluetooth firmware")

    let statusMsg = "✓ Official firmware verified & ready (" & foundParts.join(", ") & ")."
    setStatusLine("bundle-status", statusMsg, "ok")
    setText("synth-status", "✓ Pre-filled " & $foundParts.len & " verified slot(s) from bundle.")
    jsSetTextColor(byId("synth-status"), "#3fb950".cstring)
    appendLog("[BUNDLE] " & statusMsg)
    app.renderVersionLists()
    showWizardStep(app, app.wizStep)
  except CatchableError as e:
    app.synthLoaded = false
    setStatusLine("bundle-status", "✗ " & e.msg, "err")
    app.renderVersionLists()
    showWizardStep(app, app.wizStep)
    appendLog("[ERROR:Bundle] " & e.msg)
    jsTrackEvent("event/firmware-load-error", "Firmware Load Error")

proc wireValidationPreview(app: UiApp; id, verifyId: string; kind: PayloadKind) =
  let el = byId(id)
  if el != nil:
    el.addEventListener("change".cstring, proc(ev: Event) =
      proc checkOne() {.async.} =
        setText("file-error", "")
        var valid = false
        var loaded: seq[byte] = @[]
        var fname = ""
        if jsHasFile(el):
          fname = $jsFileName(el)
          try:
            loaded = await readInputBytes(id)
            let summary = inspectPayload(kind, loaded)
            setVerifyStatus(verifyId, summary, true)
            appendLog("[VERIFY:" & id & " (file)] " & summary)
            valid = true
          except CatchableError as e:
            setVerifyStatus(verifyId, e.msg, false)
            setText("file-error", "[PayloadError] " & e.msg)
            appendLog("[VERIFY FAIL:" & id & "] " & e.msg)
        else:
          setVerifyStatus(verifyId, "", true)

        let extVer = if valid: extractPayloadVersion(kind, loaded, fname) else: ""
        case kind
        of pkStm32App:
          app.synthApp = (if valid: loaded else: @[])
          app.targetAppVer = extVer
        of pkStm32AssayConfig:
          app.synthAssay = (if valid: loaded else: @[])
          app.targetAssayVer = extVer
        of pkStm32ChipConfig:
          app.synthChip = (if valid: loaded else: @[])
          app.targetChipVer = extVer
        of pkEsp32App:
          app.synthEsp = (if valid: loaded else: @[])
          app.targetEspVer = extVer
        else: discard

        app.synthLoaded =
          app.synthChip.len == Stm32ConfigSize and
          app.synthAssay.len == Stm32ConfigSize and
          app.synthApp.len == Stm32AppSize
        if app.synthLoaded:
          setStatusLine("bundle-status", "✓ STM32 firmware slots verified & ready.", "ok")
        else:
          setStatusLine("bundle-status", "", "")
        app.renderVersionLists()
        app.showWizardStep(app.wizStep)
      discard checkOne())

proc startUi*(t: WebBleTransport) =
  let app = UiApp(ble: t, usb: newWebSerialTransport(), active: nil,
                  backend: sbNone, isConnected: false, isUsbMode: false,
                  devMode: jsHasDevQueryParam(), activeView: "firmware", wizStep: 1)

  if not jsHasBrowserApis():
    jsSetDisplay(byId("platform-banner"), "block".cstring)
    jsTrackEvent("event/unsupported-browser", "Unsupported Browser")

  app.setDevMode(app.devMode)
  app.showWizardStep(1)
  jsSetChecked(byId("sim-ble-mode"), true)
  app.updateCartridgeVisual()
  app.updateEmulatorGroup()

  if byId("btn-toggle-dev") != nil:
    byId("btn-toggle-dev").addEventListener("click".cstring, proc(ev: Event) =
      app.setDevMode(not app.devMode))
  if byId("mode-tab-firmware") != nil:
    byId("mode-tab-firmware").addEventListener("click".cstring, proc(ev: Event) =
      app.showDevView("firmware"))
  if byId("mode-tab-emulator") != nil:
    byId("mode-tab-emulator").addEventListener("click".cstring, proc(ev: Event) =
      app.showDevView("emulator"))

  for stepIdx in 1 .. 3:
    app.bindTabClick(stepIdx)
  if byId("btn-check-version-first") != nil:
    byId("btn-check-version-first").addEventListener("click".cstring, proc(ev: Event) =
      jsTrackEvent("event/check-version-first", "Check My Reader First")
      app.showWizardStep(2, focusHeading = true))
  if byId("btn-step1-next") != nil:
    byId("btn-step1-next").addEventListener("click".cstring, proc(ev: Event) =
      if 2 <= app.maxUnlockedStep(): app.showWizardStep(2, focusHeading = true))
  if byId("btn-step2-back") != nil:
    byId("btn-step2-back").addEventListener("click".cstring, proc(ev: Event) =
      app.showWizardStep(1, focusHeading = true))
  if byId("btn-step2-next") != nil:
    byId("btn-step2-next").addEventListener("click".cstring, proc(ev: Event) =
      if 3 <= app.maxUnlockedStep(): app.showWizardStep(3, focusHeading = true))
  if byId("btn-step3-back") != nil:
    byId("btn-step3-back").addEventListener("click".cstring, proc(ev: Event) =
      app.showWizardStep(2, focusHeading = true))

  if byId("file-bundle") != nil:
    byId("file-bundle").addEventListener("change".cstring, proc(ev: Event) =
      discard handleBundleInput(app))

  if byId("btn-connect") != nil:
    byId("btn-connect").addEventListener("click".cstring, proc(ev: Event) =
      discard handleConnectBle(app))
  if byId("btn-connect-usb") != nil:
    byId("btn-connect-usb").addEventListener("click".cstring, proc(ev: Event) =
      discard handleConnectUsb(app))
  if byId("btn-connect-unicorn") != nil:
    byId("btn-connect-unicorn").addEventListener("click".cstring, proc(ev: Event) =
      discard handleConnectUnicorn(app))
  if byId("btn-connect-unicorn-emu") != nil:
    byId("btn-connect-unicorn-emu").addEventListener("click".cstring, proc(ev: Event) =
      discard handleConnectUnicorn(app))
  if byId("btn-probe") != nil:
    byId("btn-probe").addEventListener("click".cstring, proc(ev: Event) =
      discard handleProbe(app))
  if byId("btn-dev-probe") != nil:
    byId("btn-dev-probe").addEventListener("click".cstring, proc(ev: Event) =
      discard handleProbe(app))
  if byId("btn-flash") != nil:
    byId("btn-flash").addEventListener("click".cstring, proc(ev: Event) =
      discard handleFlash(app))
  if byId("btn-flash-esp-only") != nil:
    byId("btn-flash-esp-only").addEventListener("click".cstring, proc(ev: Event) =
      discard handleFlash(app, espOnly = true))
  if byId("btn-flash-dev") != nil:
    byId("btn-flash-dev").addEventListener("click".cstring, proc(ev: Event) =
      discard handleFlash(app))
  if byId("btn-clear-log") != nil:
    byId("btn-clear-log").addEventListener("click".cstring, proc(ev: Event) =
      setText("log", "")
      setText("copy-report-status", ""))
  if byId("btn-copy-report") != nil:
    byId("btn-copy-report").addEventListener("click".cstring, proc(ev: Event) =
      discard handleCopyReport(app, "copy-report-status"))
  if byId("btn-report-issue") != nil:
    byId("btn-report-issue").addEventListener("click".cstring, proc(ev: Event) =
      handleOpenIssue(app))
  if byId("btn-copy-report-err") != nil:
    byId("btn-copy-report-err").addEventListener("click".cstring, proc(ev: Event) =
      discard handleCopyReport(app, "copy-report-err-status"))
  if byId("btn-report-issue-err") != nil:
    byId("btn-report-issue-err").addEventListener("click".cstring, proc(ev: Event) =
      handleOpenIssue(app))

  if byId("btn-verify-files") != nil:
    byId("btn-verify-files").addEventListener("click".cstring, proc(ev: Event) =
      discard verifyAllSelectedFiles(app, logEach = true))

  if byId("chk-esp32") != nil:
    byId("chk-esp32").addEventListener("change".cstring, proc(ev: Event) =
      updateOptionWarnings()
      app.showWizardStep(app.wizStep))
  if byId("chk-relock") != nil:
    byId("chk-relock").addEventListener("change".cstring, proc(ev: Event) =
      updateOptionWarnings())
  if byId("chk-acknowledge-disclaimer") != nil:
    byId("chk-acknowledge-disclaimer").addEventListener("change".cstring, proc(ev: Event) =
      app.syncDisclaimerGate())
  app.syncDisclaimerGate()
  if byId("btn-copy-ipatool") != nil:
    byId("btn-copy-ipatool").addEventListener("click".cstring, proc(ev: Event) =
      proc copyCmds() {.async.} =
        let txt = ($jsGetText(byId("ipatool-cmd"))).strip()
        let ok = await jsCopyToClipboard(txt.cstring)
        if ok:
          jsTrackEvent("event/copy-ipatool", "Copied ipatool Commands")
        setText("copy-ipatool-status",
          if ok: "Copied ipatool commands."
          else: "Copy failed — select and copy the commands above manually.")
      discard copyCmds())
  jsInitThemeToggle(byId("btn-toggle-theme"), byId("btn-gate-theme"))
  if byId("chk-warning-gate") != nil and byId("btn-warning-gate-acknowledge") != nil:
    jsSetInert(byId("app-shell"), true)
    jsTrapModalFocus(byId("warning-gate-modal"))
    jsFocus(byId("warning-gate-title"))
    jsSetDisabled(byId("btn-warning-gate-acknowledge"), not jsIsChecked(byId("chk-warning-gate")))
    byId("chk-warning-gate").addEventListener("change".cstring, proc(ev: Event) =
      jsSetDisabled(byId("btn-warning-gate-acknowledge"), not jsIsChecked(byId("chk-warning-gate"))))
    byId("btn-warning-gate-acknowledge").addEventListener("click".cstring, proc(ev: Event) =
      if jsIsChecked(byId("chk-warning-gate")):
        jsSetHidden(byId("warning-gate-modal"), true)
        jsSetInert(byId("app-shell"), false)
        jsFocus(byId("page-title"))
        jsTrackEvent("event/warning-acknowledged", "Warning Acknowledged"))
  if byId("btn-track") != nil:
    byId("btn-track").addEventListener("click".cstring, proc(ev: Event) =
      jsEnableTracking()
      jsSetHidden(byId("btn-track"), true))
  if byId("sim-cartridge") != nil:
    byId("sim-cartridge").addEventListener("change".cstring, proc(ev: Event) =
      app.updateCartridgeVisual())

  if byId("btn-sim-run-test") != nil:
    byId("btn-sim-run-test").addEventListener("click".cstring, proc(ev: Event) =
      discard handleSimRunTest(app))
  if byId("btn-sim-remove-cart") != nil:
    byId("btn-sim-remove-cart").addEventListener("click".cstring, proc(ev: Event) =
      discard handleSimRemoveCartridge(app))
  if byId("btn-sim-unlock") != nil:
    byId("btn-sim-unlock").addEventListener("click".cstring, proc(ev: Event) =
      discard handleSimLockCmd(app, CmdUnlock))
  if byId("btn-sim-lock") != nil:
    byId("btn-sim-lock").addEventListener("click".cstring, proc(ev: Event) =
      discard handleSimLockCmd(app, CmdLock))
  if byId("btn-sim-reset") != nil:
    byId("btn-sim-reset").addEventListener("click".cstring, proc(ev: Event) =
      discard handleSimReset(app))

  if byId("sim-ble-mode") != nil:
    byId("sim-ble-mode").addEventListener("change".cstring, proc(ev: Event) =
      if app.backend != sbNone:
        discard handleSimReset(app))

  if byId("preset-neg") != nil:
    byId("preset-neg").addEventListener("click".cstring, proc(ev: Event) =
      setChannelPreset(false, false, false, true))
  if byId("preset-covid") != nil:
    byId("preset-covid").addEventListener("click".cstring, proc(ev: Event) =
      setChannelPreset(true, false, false, true))
  if byId("preset-flua") != nil:
    byId("preset-flua").addEventListener("click".cstring, proc(ev: Event) =
      setChannelPreset(false, true, false, true))
  if byId("preset-flub") != nil:
    byId("preset-flub").addEventListener("click".cstring, proc(ev: Event) =
      setChannelPreset(false, false, true, true))
  if byId("preset-co") != nil:
    byId("preset-co").addEventListener("click".cstring, proc(ev: Event) =
      setChannelPreset(true, true, false, true))
  if byId("preset-invalid") != nil:
    byId("preset-invalid").addEventListener("click".cstring, proc(ev: Event) =
      setChannelPreset(false, false, false, false))
  for cid in ["sim-ch0", "sim-ch1", "sim-ch2", "sim-ch3",
              "sim-ffd-ok", "sim-heater-ok", "sim-peak-ok", "sim-adu-ok"]:
    let cb = byId(cid)
    if cb != nil:
      cb.addEventListener("change".cstring, proc(ev: Event) =
        syncPresetHighlight())
  syncPresetHighlight()

  wireValidationPreview(app, "file-app", "verify-file-app", pkStm32App)
  wireValidationPreview(app, "file-assay", "verify-file-assay", pkStm32AssayConfig)
  wireValidationPreview(app, "file-chip", "verify-file-chip", pkStm32ChipConfig)
  wireValidationPreview(app, "file-esp32", "verify-file-esp32", pkEsp32App)

  # Initialize empty plots & poll emulator LED/stage animations every 200ms (~30 STM32 LED ticks/sec)
  renderPlots(@[])
  discard jsSetInterval(proc() =
    app.ledTick += 6
    if not app.isConnected: return
    if app.backend == sbUnicorn and app.unicorn != nil:
      let st = if app.unicorn.lastState.kind == JObject: app.unicorn.lastState{"reader_status"}.getInt(4) else: 4
      if st in [2, 3, 6, 7, 8, 9] and not app.unicornPolling:
        app.unicornPolling = true
        proc stepPoll() {.async.} =
          try:
            await app.unicorn.pollState()
          except CatchableError:
            discard
          finally:
            app.unicornPolling = false
        discard stepPoll()
  , 200)
