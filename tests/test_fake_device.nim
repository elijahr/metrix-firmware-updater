import std/[unittest, asyncdispatch, sequtils, strutils]
import "../src/metrix/fake_device"
import "../src/metrix/transport"
import "../src/metrix/spp"
import "../src/metrix/constants"

proc collect(dev: FakeDevice): ref seq[string] =
  let msgs = new(seq[string]); msgs[] = @[]
  waitFor dev.startNotify(Abf2, proc(bytes: seq[byte]) =
    var s = asStr(bytes); s.removeSuffix("*"); msgs[].add(s))
  msgs
proc w(dev: FakeDevice; uuid: cstring; s: string) =
  waitFor dev.write(uuid, toBytes(s), false)
proc wb(dev: FakeDevice; uuid: cstring; n: int) =
  waitFor dev.write(uuid, newSeq[byte](n), false)

suite "FakeDevice":
  test "CMD03 then exactly 196608 bytes -> success echo":
    let dev = newFakeDevice()
    let msgs = collect(dev)
    dev.w(Abf1, "CMD98*"); dev.w(Abf1, "CMD03*")
    dev.wb(Abf1, Stm32AppSize)
    check msgs[].anyIt(it.contains("Please send new firmware file"))
    check msgs[].anyIt(it.contains("size 196608 bytes"))
    check msgs[].anyIt(it.contains("updated successfully!"))
  test "BLE mode CMD98 -> ACK01, CMD03 -> ACK05, 196608 bytes -> ACK01":
    let dev = newFakeDevice(oldVersion = "v1.0.1", newVersion = "v2.0.0", bleMode = true)
    let msgs = collect(dev)
    dev.w(Abf1, "CMD98*"); dev.w(Abf1, "CMD03*")
    dev.wb(Abf1, Stm32AppSize)
    check msgs[].anyIt(it == "ACK05")
    check msgs[].countIt(it == "ACK01") >= 2
  test "one byte short -> incomplete, no success":
    let dev = newFakeDevice()
    let msgs = collect(dev)
    dev.w(Abf1, "CMD98*"); dev.w(Abf1, "CMD03*")
    dev.wb(Abf1, Stm32AppSize - 1)
    waitFor dev.finishStream()
    check msgs[].anyIt(it.contains("is incomplete"))
    check not msgs[].anyIt(it.contains("updated successfully!"))
  test "locked reader rejects CMD03":
    let dev = newFakeDevice()
    let msgs = collect(dev)
    dev.w(Abf1, "CMD03*")
    check msgs[].anyIt(it.toLowerAscii.contains("locked"))
  test "ESP32 ABF6 write > 255 bytes is rejected":
    let dev = newFakeDevice()
    dev.w(Abf5, "\x00")
    expect CatchableError: dev.wb(Abf6, 256)
