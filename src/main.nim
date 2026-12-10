import std/dom
import "metrix/transport_webble"
import "metrix/ui"

when isMainModule:
  window.addEventListener("DOMContentLoaded".cstring, proc(ev: Event) =
    startUi(newWebBleTransport()))
