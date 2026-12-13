## Web Serial transport over USB-C (nim js only; WCH CH340 0x1A86:0x7523 -> STM32 USART2).
## Auto-detects 460800 vs 115200 8N1 using a read-only *MOD03* probe.
import std/[jsffi, asyncjs, strutils]
import "./asyncshim"
import "./transport"
import "./spp"
import "./constants"
import "./errors"

type WebSerialTransport* = ref object of Transport
  port*: JsObject
  state: JsObject
  baudRate*: int
  connected*: bool
  discCb*: DisconnectCb
  notifyCb*: NotifyCb
  probeBuf: string

var navigator {.importc, nodecl.}: JsObject

proc jsHasSerial(): bool {.importjs: "Boolean(typeof navigator !== 'undefined' && navigator.serial)".}
proc jsRequestUsbSerialPort(ser: JsObject): Future[JsObject] {.importjs: """
  #.requestPort({
    filters: [
      { usbVendorId: 0x1a86 },
      { usbVendorId: 0x10c4 },
      { usbVendorId: 0x0403 },
      { usbVendorId: 0x067b }
    ]
  })
""".}
proc jsNewUint8Array(len: int): JsObject {.importjs: "(new Uint8Array(#))".}
proc jsSetByte(arr: JsObject; idx: int; val: byte) {.importjs: "#[#] = #".}
proc jsUint8Len(arr: JsObject): int {.importjs: "#.length".}
proc jsUint8Get(arr: JsObject; idx: int): byte {.importjs: "#[#]".}
proc jsPortLabel(p: JsObject): cstring {.importjs: """
  (function(p){
    if (!p || !p.getInfo) return 'USB Serial';
    var info = p.getInfo();
    if (info && info.usbVendorId !== undefined) {
      var vid = info.usbVendorId.toString(16).padStart(4, '0');
      var pid = (info.usbProductId || 0).toString(16).padStart(4, '0');
      return 'USB Serial (' + vid + ':' + pid + ')';
    }
    return 'USB Serial';
  })(#)
""".}
proc jsAddDisconnectListener(p: JsObject; cb: proc()) {.importjs: """
  (function(p, cb){
    if (p && p.addEventListener) {
      p.addEventListener('disconnect', function(){ cb(); });
    }
  })(#, #)
""".}
proc jsOpenPort(p: JsObject; baud: int): Future[void] {.importjs: """
  #.open({ baudRate: #, dataBits: 8, stopBits: 1, parity: 'none', flowControl: 'none' })
""".}
proc jsStartReader(p, st: JsObject; onData: proc(u8: JsObject); onErr: proc(msg: cstring)) {.importjs: """
  (function(port, st, onData, onErr){
    st.reading = true;
    st.buf = [];
    st.idleTimer = null;
    st.reader = null;
    function flushBuf(){
      if (st.idleTimer !== null) {
        clearTimeout(st.idleTimer);
        st.idleTimer = null;
      }
      if (st.buf.length > 0) {
        var out = new Uint8Array(st.buf);
        st.buf = [];
        onData(out);
      }
    }
    st.loopPromise = (async function(){
      try {
        while (st.reading && port.readable) {
          st.reader = port.readable.getReader();
          try {
            while (st.reading) {
              var res = await st.reader.read();
              if (res.done) break;
              var v = res.value;
              if (v && v.length) {
                for (var i = 0; i < v.length; i++) {
                  var b = v[i];
                  st.buf.push(b);
                  if (b === 10 || b === 42) {
                    flushBuf();
                  }
                }
                if (st.buf.length > 0) {
                  if (st.idleTimer !== null) clearTimeout(st.idleTimer);
                  st.idleTimer = setTimeout(flushBuf, 25);
                }
              }
            }
          } finally {
            try { st.reader.releaseLock(); } catch(_e) {}
            st.reader = null;
          }
        }
      } catch(err) {
        if (st.reading && onErr) onErr(String(err));
      } finally {
        flushBuf();
      }
    })();
  })(#, #, #, #)
""".}
proc jsClosePort(p, st: JsObject): Future[void] {.importjs: """
  (async function(port, st){
    st.reading = false;
    if (st.idleTimer !== null) {
      clearTimeout(st.idleTimer);
      st.idleTimer = null;
    }
    if (st.reader) {
      try { await st.reader.cancel(); } catch(_e) {}
    }
    if (st.loopPromise) {
      try { await st.loopPromise; } catch(_e) {}
      st.loopPromise = null;
    }
    if (port) {
      try { await port.close(); } catch(_e) {}
    }
  })(#, #)
""".}
proc jsWriteBytes(p, u8: JsObject): Future[void] {.importjs: """
  (async function(port, u8){
    if (!port || !port.writable) throw new Error('Serial port is not writable');
    var w = port.writable.getWriter();
    try {
      await w.write(u8);
    } finally {
      w.releaseLock();
    }
  })(#, #)
""".}

proc newWebSerialTransport*(): WebSerialTransport =
  WebSerialTransport(state: newJsObject(), baudRate: 0, connected: false, probeBuf: "")

proc deviceName*(t: WebSerialTransport): string =
  if t.port.isNil: "" else: $jsPortLabel(t.port)

proc toUint8Array(data: seq[byte]): JsObject =
  result = jsNewUint8Array(data.len)
  for i, b in data:
    jsSetByte(result, i, b)

proc fromUint8(u8: JsObject): seq[byte] =
  let n = jsUint8Len(u8)
  result = newSeq[byte](n)
  for i in 0 ..< n:
    result[i] = jsUint8Get(u8, i)

proc handleChunk(t: WebSerialTransport; u8: JsObject) =
  let bytes = fromUint8(u8)
  let s = asStr(bytes)
  t.probeBuf.add(s)
  if t.notifyCb != nil:
    t.notifyCb(bytes)

proc looksValidAsciiProbe(s: string): bool =
  s.contains("Command received") or s.contains("Current Mode") or
    s.contains("Switching to mode") or s.contains("Unknown OTA") or
    s.contains("ACK0")

proc openAtBaud(t: WebSerialTransport; baud: int): Future[void] {.async.} =
  t.probeBuf = ""
  let self = t
  await jsOpenPort(t.port, baud)
  jsStartReader(t.port, t.state,
    proc(u8: JsObject) = self.handleChunk(u8),
    proc(msg: cstring) =
      if self.connected:
        self.connected = false
        if self.discCb != nil: self.discCb())
  t.baudRate = baud

proc doRequestDevice(t: WebSerialTransport): Future[void] {.async.} =
  if not jsHasSerial():
    raise newException(TransportError, "Web Serial is not available in this browser (requires Chrome/Edge)")
  try:
    # Filter to USB-to-UART bridge chips (WCH CH340, CP210x, FTDI, Prolific)
    # so Bluetooth headsets and debug consoles do not clutter the browser chooser.
    t.port = await jsRequestUsbSerialPort(navigator["serial"])
  except:
    raise newException(TransportError, "Serial port selection failed: " & getCurrentExceptionMsg())
  let self = t
  jsAddDisconnectListener(t.port, proc() =
    self.connected = false
    if self.discCb != nil: self.discCb())

proc doConnect(t: WebSerialTransport): Future[void] {.async.} =
  if t.port.isNil:
    raise newException(TransportError, "No USB serial port selected")
  try:
    if t.connected:
      await jsClosePort(t.port, t.state)
      t.connected = false
    await t.openAtBaud(UsbBaudPrimary)
    t.connected = true
    # Read-only baud + debug-mode probe at 460800
    await jsWriteBytes(t.port, toUint8Array(toBytes("*MOD03*")))
    let deadline = nowMs() + 450.0
    var matched460k = false
    while nowMs() < deadline:
      if looksValidAsciiProbe(t.probeBuf):
        matched460k = true
        break
      await sleepMs(20)
    if not matched460k:
      # Fall back to 115200 8N1
      t.connected = false
      await jsClosePort(t.port, t.state)
      await sleepMs(40)
      await t.openAtBaud(UsbBaudFallback)
      t.connected = true
      await jsWriteBytes(t.port, toUint8Array(toBytes("*MOD03*")))
      await sleepMs(250)
  except:
    t.connected = false
    try:
      await jsClosePort(t.port, t.state)
    except:
      discard
    raise newException(TransportError, "USB serial connect failed: " & getCurrentExceptionMsg())

proc doDisconnect(t: WebSerialTransport): Future[void] {.async.} =
  t.connected = false
  if not t.port.isNil:
    try:
      await jsClosePort(t.port, t.state)
    except:
      discard
  if t.discCb != nil: t.discCb()

proc doWrite(t: WebSerialTransport; uuid: cstring; data: seq[byte]; withResponse: bool): Future[void] {.async.} =
  if not t.connected or t.port.isNil:
    raise newException(TransportError, "USB serial port is not connected")
  if uuid != Abf1:
    raise newException(TransportError,
      "Characteristic " & $uuid & " is BLE-only; USB-C connects directly to STM32 USART2")
  try:
    await jsWriteBytes(t.port, toUint8Array(data))
  except:
    raise newException(TransportError, "USB serial write failed: " & getCurrentExceptionMsg())

proc doStartNotify(t: WebSerialTransport; uuid: cstring; cb: NotifyCb): Future[void] {.async.} =
  if uuid == Abf2:
    t.notifyCb = cb

proc doCycleBaud(t: WebSerialTransport): Future[void] {.async.} =
  if t.port.isNil: return
  let nextBaud = if t.baudRate == UsbBaudPrimary: UsbBaudFallback else: UsbBaudPrimary
  try:
    t.connected = false
    await jsClosePort(t.port, t.state)
    await sleepMs(40)
    await t.openAtBaud(nextBaud)
    t.connected = true
  except:
    t.connected = false

method requestDevice*(t: WebSerialTransport): Future[void] = t.doRequestDevice()
method connect*(t: WebSerialTransport): Future[void] = t.doConnect()
method disconnect*(t: WebSerialTransport): Future[void] = t.doDisconnect()
method write*(t: WebSerialTransport; uuid: cstring; data: seq[byte]; withResponse: bool): Future[void] =
  t.doWrite(uuid, data, withResponse)
method startNotify*(t: WebSerialTransport; uuid: cstring; cb: NotifyCb): Future[void] =
  t.doStartNotify(uuid, cb)
method onDisconnect*(t: WebSerialTransport; cb: DisconnectCb) =
  t.discCb = cb
method supportsWriteResponse*(t: WebSerialTransport; uuid: cstring): bool = false
method isSerial*(t: WebSerialTransport): bool = true
method cycleBaud*(t: WebSerialTransport): Future[void] = t.doCycleBaud()
