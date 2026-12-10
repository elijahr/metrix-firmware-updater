## Transport base object: the test seam. transport_webble.nim (js) and
## fake_device.nim (native) override these methods. No jsffi here.
import "./asyncshim"

type
  NotifyCb*     = proc(bytes: seq[byte]) {.closure.}
  DisconnectCb* = proc() {.closure.}
  Transport* = ref object of RootObj

method requestDevice*(t: Transport): Future[void] {.base.} =
  raise newException(Defect, "Transport.requestDevice not implemented")
method connect*(t: Transport): Future[void] {.base.} =
  raise newException(Defect, "Transport.connect not implemented")
method disconnect*(t: Transport): Future[void] {.base.} =
  raise newException(Defect, "Transport.disconnect not implemented")
method write*(t: Transport; uuid: cstring; data: seq[byte]; withResponse: bool): Future[void] {.base.} =
  raise newException(Defect, "Transport.write not implemented")
method startNotify*(t: Transport; uuid: cstring; cb: NotifyCb): Future[void] {.base.} =
  raise newException(Defect, "Transport.startNotify not implemented")
method onDisconnect*(t: Transport; cb: DisconnectCb) {.base.} =
  raise newException(Defect, "Transport.onDisconnect not implemented")
method supportsWriteResponse*(t: Transport; uuid: cstring): bool {.base.} = false
method isSerial*(t: Transport): bool {.base.} = false
proc noopAsync(): Future[void] {.async.} = discard
method cycleBaud*(t: Transport): Future[void] {.base.} = noopAsync()
