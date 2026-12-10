import std/[unittest, asyncdispatch, strutils]
import "../src/metrix/protocol"
import "../src/metrix/spp"
import "../src/metrix/transport"
import "../src/metrix/errors"
import "../src/metrix/constants"

type PushTransport = ref object of Transport
  writes: seq[seq[byte]]
  notifyCb: NotifyCb

method write(t: PushTransport; uuid: cstring; data: seq[byte]; wr: bool): Future[void] =
  t.writes.add(data)
  result = newFuture[void]("push.write"); result.complete()
method startNotify(t: PushTransport; uuid: cstring; cb: NotifyCb): Future[void] =
  if uuid == Abf2: t.notifyCb = cb
  result = newFuture[void]("push.notify"); result.complete()
method supportsWriteResponse(t: PushTransport; uuid: cstring): bool = false
proc push(t: PushTransport; s: string) = t.notifyCb(toBytes(s))

suite "Stm32Protocol":
  test "sendCommand appends * and writes to ABF1":
    let t = PushTransport(writes: @[])
    var p = newStm32Protocol(t, initSppCodec())
    waitFor p.start()
    waitFor p.sendCommand("CMD03")
    check asStr(t.writes[0]) == "CMD03*"
  test "expectPrompt resolves on a matching message":
    let t = PushTransport(writes: @[])
    var p = newStm32Protocol(t, initSppCodec())
    waitFor p.start()
    t.push("Please send new firmware file...*")
    let msg = waitFor p.expectPrompt(@[MatchPromptFirmware], 1000)
    check asStr(msg).contains("Please send new firmware file")
  test "expect* rejects with mapped error on a known error reply":
    let t = PushTransport(writes: @[])
    var p = newStm32Protocol(t, initSppCodec())
    waitFor p.start()
    t.push("Firmware file is incomplete*")
    expect SizeMismatch: discard waitFor p.expectReply(@[MatchSuccess], 1000)
  test "expect* times out when nothing matches":
    let t = PushTransport(writes: @[])
    var p = newStm32Protocol(t, initSppCodec())
    waitFor p.start()
    expect TimeoutError: discard waitFor p.expectReply(@[MatchSuccess], 30)
  test "readReceivedSize parses the integer":
    let t = PushTransport(writes: @[])
    var p = newStm32Protocol(t, initSppCodec())
    waitFor p.start()
    t.push("Received firmware file size 196608 bytes.*")
    check (waitFor p.readReceivedSize(1000)) == 196608
  test "unlock resolves when CMD98 is acknowledged":
    let t = PushTransport(writes: @[])
    var p = newStm32Protocol(t, initSppCodec())
    waitFor p.start()
    t.push("Unlocked*")
    waitFor p.unlock(1000)                 # no raise
  test "unlock aborts with UnexpectedReply when NOT acknowledged":
    let t = PushTransport(writes: @[])
    var p = newStm32Protocol(t, initSppCodec())
    waitFor p.start()
    expect UnexpectedReply: waitFor p.unlock(30)   # silent reader -> abort
