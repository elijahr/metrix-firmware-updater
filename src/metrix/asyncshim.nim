## One place that selects the async backend. On the js backend std/asyncjs; on
## native std/asyncdispatch. Both provide {.async.}, await, Future. Re-exported
## so every module shares one surface. (nim-probe/asyncshim.nim + seq_consumer.nim
## prove it: native nim c -r runs an async expectLine via waitFor, nim js compiles it.)
when defined(js):
  import std/asyncjs
  export asyncjs
  proc sleepMs*(ms: int): Future[void] {.importjs:
    "new Promise(function(r){setTimeout(r, #)})".}
  proc nowMs*(): float {.importjs: "Date.now()".}
else:
  import std/[asyncdispatch, times]
  export asyncdispatch
  proc sleepMs*(ms: int): Future[void] = sleepAsync(ms)
  proc nowMs*(): float = epochTime() * 1000.0
