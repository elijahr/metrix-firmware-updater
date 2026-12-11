## Web Bluetooth transport (nim js only; the ONLY std/jsffi Web Bluetooth module).
import std/[jsffi, asyncjs, tables]
import "./transport"
import "./constants"
import "./errors"

type WebBleTransport* = ref object of Transport
  device*: JsObject
  service*: JsObject
  chars*: JsObject
  discCb*: DisconnectCb
  notifyCbs: Table[string, NotifyCb]
  notifyAttached: Table[string, bool]

var navigator {.importc, nodecl.}: JsObject

proc jsHasBluetooth(): bool {.importjs: "Boolean(typeof navigator !== 'undefined' && navigator.bluetooth)".}
proc jsRequestDevice(bt: JsObject; opts: JsObject): Future[JsObject] {.importjs: "#.requestDevice(#)".}
proc jsGattConnectTimed(d: JsObject; ms: int): Future[JsObject] {.importjs:
  "(function(d, ms){ var t; return Promise.race([d.gatt.connect(), new Promise(function(_, rej){ t = setTimeout(function(){ try { if (d && d.gatt) d.gatt.disconnect(); } catch(e) {} rej(new Error('GATT connect timed out after ' + Math.round(ms/1000) + 's')); }, ms); })]).finally(function(){ clearTimeout(t); }); })(#, #)".}
proc jsWithTimeout[T](p: Future[T]; ms: int; label: cstring): Future[T] {.importjs:
  "(function(p, ms, lbl){ var t; return Promise.race([p, new Promise(function(_, rej){ t = setTimeout(function(){ rej(new Error(lbl + ' timed out after ' + Math.round(ms/1000) + 's')); }, ms); })]).finally(function(){ clearTimeout(t); }); })(#, #, #)".}
proc jsGattDisconnect(d: JsObject) {.importjs: "(function(d){ if (d && d.gatt && d.gatt.connected) d.gatt.disconnect(); })(#)".}
proc jsGetPrimaryService(s: JsObject; u: cstring): Future[JsObject] {.importjs: "#.getPrimaryService(#)".}
proc jsGetChar(s: JsObject; u: cstring): Future[JsObject] {.importjs: "#.getCharacteristic(#)".}
proc jsWriteNoRsp(c: JsObject; d: JsObject): Future[void] {.importjs: "#.writeValueWithoutResponse(#)".}
proc jsWriteRsp(c: JsObject; d: JsObject): Future[void] {.importjs: "#.writeValueWithResponse(#)".}
proc jsStartNotifications(c: JsObject): Future[JsObject] {.importjs: "#.startNotifications()".}
proc jsHasWriteProp(c: JsObject): bool {.importjs: "Boolean((function(c){ return c && c.properties && c.properties.write; })(#))".}
proc jsNewUint8Array(len: int): JsObject {.importjs: "(new Uint8Array(#))".}
proc jsSetByte(arr: JsObject; idx: int; val: byte) {.importjs: "#[#] = #".}
proc jsDataViewToUint8(ev: JsObject): JsObject {.importjs:
  "(function(v){ return new Uint8Array(v.buffer, v.byteOffset, v.byteLength); })(#.target.value)".}
proc jsUint8Len(arr: JsObject): int {.importjs: "#.length".}
proc jsUint8Get(arr: JsObject; idx: int): byte {.importjs: "#[#]".}
proc jsAddEventListener(target: JsObject; ev: cstring; cb: proc(e: JsObject)) {.importjs: "#.addEventListener(#, #)".}
proc jsDeviceName(d: JsObject): cstring {.importjs: "(function(d){ return (d && d.name) ? d.name : ''; })(#)".}

proc newWebBleTransport*(): WebBleTransport =
  WebBleTransport(
    chars: newJsObject(),
    notifyCbs: initTable[string, NotifyCb](),
    notifyAttached: initTable[string, bool]()
  )

proc deviceName*(t: WebBleTransport): string =
  if t.device.isNil: "" else: $jsDeviceName(t.device)

proc toUint8Array(data: seq[byte]): JsObject =
  result = jsNewUint8Array(data.len)
  for i, b in data:
    jsSetByte(result, i, b)

proc fromDataViewEvent(ev: JsObject): seq[byte] =
  let u8 = jsDataViewToUint8(ev)
  let n = jsUint8Len(u8)
  result = newSeq[byte](n)
  for i in 0 ..< n:
    result[i] = jsUint8Get(u8, i)

proc doRequestDevice(t: WebBleTransport): Future[void] {.async.} =
  if not jsHasBluetooth():
    raise newException(TransportError, "Web Bluetooth is not available in this browser")
  let filt = newJsObject()
  filt["namePrefix"] = "Metrix Reader".cstring
  let opts = newJsObject()
  opts["filters"] = @[filt]
  opts["optionalServices"] = @[Abf0.cstring]
  try:
    t.device = await jsRequestDevice(navigator["bluetooth"], opts)
  except:
    raise newException(TransportError, "Device selection failed: " & getCurrentExceptionMsg())
  let self = t
  jsAddEventListener(t.device, "gattserverdisconnected".cstring, proc(ev: JsObject) =
    if self.discCb != nil: self.discCb())

proc doConnect(t: WebBleTransport): Future[void] {.async.} =
  if t.device.isNil:
    raise newException(TransportError, "No BLE device selected")
  try:
    t.chars = newJsObject()
    t.notifyAttached = initTable[string, bool]()
    let srv = await jsGattConnectTimed(t.device, 8000)
    t.service = await jsWithTimeout(jsGetPrimaryService(srv, Abf0.cstring), 8000, "getPrimaryService".cstring)
    for u in [Abf1, Abf2, Abf3]:
      t.chars[u.cstring] = await jsWithTimeout(jsGetChar(t.service, u.cstring), 8000, "getCharacteristic".cstring)
    for u in [Abf4, Abf5, Abf6]:
      try:
        t.chars[u.cstring] = await jsWithTimeout(jsGetChar(t.service, u.cstring), 8000, "getCharacteristic".cstring)
      except:
        discard
  except:
    raise newException(TransportError, "GATT connect failed: " & getCurrentExceptionMsg())

proc doDisconnect(t: WebBleTransport): Future[void] {.async.} =
  if not t.device.isNil:
    jsGattDisconnect(t.device)

proc doWrite(t: WebBleTransport; uuid: cstring; data: seq[byte]; withResponse: bool): Future[void] {.async.} =
  let ch = t.chars[uuid]
  if ch.isNil:
    raise newException(TransportError, "Characteristic not loaded: " & $uuid)
  let u8 = toUint8Array(data)
  try:
    if withResponse:
      await jsWriteRsp(ch, u8)
    else:
      await jsWriteNoRsp(ch, u8)
  except:
    raise newException(TransportError, "BLE write failed on " & $uuid & ": " & getCurrentExceptionMsg())

proc doStartNotify(t: WebBleTransport; uuid: cstring; cb: NotifyCb): Future[void] {.async.} =
  let ch = t.chars[uuid]
  if ch.isNil:
    raise newException(TransportError, "Characteristic not loaded: " & $uuid)
  let key = $uuid
  t.notifyCbs[key] = cb
  if not t.notifyAttached.getOrDefault(key, false):
    try:
      discard await jsWithTimeout(jsStartNotifications(ch), 8000, "startNotifications".cstring)
      let self = t
      jsAddEventListener(ch, "characteristicvaluechanged".cstring, proc(ev: JsObject) =
        let handler = self.notifyCbs.getOrDefault(key, nil)
        if handler != nil:
          handler(fromDataViewEvent(ev)))
      t.notifyAttached[key] = true
    except:
      raise newException(TransportError, "startNotifications failed on " & $uuid & ": " & getCurrentExceptionMsg())

method requestDevice*(t: WebBleTransport): Future[void] = t.doRequestDevice()
method connect*(t: WebBleTransport): Future[void] = t.doConnect()
method disconnect*(t: WebBleTransport): Future[void] = t.doDisconnect()
method write*(t: WebBleTransport; uuid: cstring; data: seq[byte]; withResponse: bool): Future[void] =
  t.doWrite(uuid, data, withResponse)
method startNotify*(t: WebBleTransport; uuid: cstring; cb: NotifyCb): Future[void] =
  t.doStartNotify(uuid, cb)
method onDisconnect*(t: WebBleTransport; cb: DisconnectCb) =
  t.discCb = cb
method supportsWriteResponse*(t: WebBleTransport; uuid: cstring): bool =
  let ch = t.chars[uuid]
  if ch.isNil: false else: jsHasWriteProp(ch)

proc hasEspOtaChars*(t: WebBleTransport): bool =
  (not t.chars[Abf5.cstring].isNil) and (not t.chars[Abf6.cstring].isNil)
