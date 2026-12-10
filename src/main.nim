import "metrix/transport_webble"

when isMainModule:
  discard newWebBleTransport()   # smoke: the jsffi layer type-checks and codegens
