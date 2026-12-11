import std/[unittest, asyncdispatch, strutils, json]
import "../src/metrix/protocol"
import "../src/metrix/spp"
import "../src/metrix/transport"
import "../src/metrix/errors"
import "../src/metrix/constants"

type PushTransport = ref object of Transport
  writes: seq[tuple[uuid: string, data: seq[byte]]]
  notifyCb: NotifyCb
  onWrite*: proc(uuid: string; s: string) {.closure.}

method write(t: PushTransport; uuid: cstring; data: seq[byte]; wr: bool): Future[void] =
  t.writes.add(($uuid, data))
  if t.onWrite != nil:
    t.onWrite($uuid, asStr(data))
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
    check asStr(t.writes[0].data) == "CMD03*"
  test "expectPrompt resolves on a matching message":
    let t = PushTransport(writes: @[])
    var p = newStm32Protocol(t, initSppCodec())
    waitFor p.start()
    t.push("Please send new firmware file...*")
    let msg = waitFor p.expectPrompt(@[MatchPromptFirmware], 1000)
    check asStr(msg).contains("Please send new firmware file")
  test "expect* rejects with mapped error on a known error reply or ACK03":
    let t = PushTransport(writes: @[])
    var p = newStm32Protocol(t, initSppCodec())
    waitFor p.start()
    t.push("Firmware file is incomplete*")
    expect SizeMismatch: discard waitFor p.expectReply(@[MatchSuccess], 1000)
    p.clearBuffer()
    t.push("ACK03")
    expect FlashError: discard waitFor p.expectReply(@[AckOk], 1000)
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
  test "unlock accepts Unlocked, ACK01, ACK04, and Unknown OTA request":
    for reply in ["Unlocked*", "ACK01", "ACK04", "Unknown OTA request\r\n"]:
      let t = PushTransport(writes: @[])
      var p = newStm32Protocol(t, initSppCodec())
      waitFor p.start()
      t.onWrite = proc(uuid, s: string) =
        if s == "CMD98*": t.push(reply)
      waitFor p.unlock(500)
  test "unlock aborts with UnexpectedReply when NOT acknowledged":
    let t = PushTransport(writes: @[])
    var p = newStm32Protocol(t, initSppCodec())
    waitFor p.start()
    expect UnexpectedReply: waitFor p.unlock(30)   # silent reader -> abort
  test "version parses caret-delimited v2.0.0 BLE CMD17* reply":
    let t = PushTransport(writes: @[])
    var p = newStm32Protocol(t, initSppCodec())
    waitFor p.start()
    t.onWrite = proc(uuid, s: string) =
      if s == "CMD17*":
        t.push("^R000000B001234/v2.0.0/2.2.0/v2.0.0/v2.0.0/822-00011^...\r\n")
        t.push("ACK01")
    let v = waitFor p.version(500)
    check v["reader_sn"].getStr == "R000000B001234"
    check v["mcu_firmware_version"].getStr == "v2.0.0"
    check v["chip_config_version"].getStr == "v2.0.0"
    check v["assay_manager_version"].getStr == "v2.0.0"
  test "version falls back to CMD10* when v1.0.1 rejects CMD17*":
    let t = PushTransport(writes: @[])
    var p = newStm32Protocol(t, initSppCodec())
    waitFor p.start()
    t.onWrite = proc(uuid, s: string) =
      if s == "CMD17*":
        t.push("Command received: CMD17\r\n")
        t.push("Unknown OTA request\r\n")
      elif s == "CMD10*":
        t.push("Command received: CMD10\r\n")
        t.push("PCBA - SN: B0000000001234\r\n")
        t.push("Reader - SN: R000000B001234\r\n")
        t.push("MCU Firmware Version: v1.0.1\r\n")
        t.push("355 Firmware Version: 2.2.0\r\n")
        t.push("Chip Config Version: v1.0.1\r\n")
        t.push("Assay Manager Version: v1.0.1\r\n")
        t.push("Device meta data report done!\r\n")
    let v = waitFor p.version(500)
    check v["reader_sn"].getStr == "R000000B001234"
    check v["mcu_firmware_version"].getStr == "v1.0.1"
    check v["chip_config_version"].getStr == "v1.0.1"
    check v["assay_manager_version"].getStr == "v1.0.1"
  test "version reassembles chunk-split CMD17* without falling back to CMD10*":
    let t = PushTransport(writes: @[])
    var sent: seq[string] = @[]
    var p = newStm32Protocol(t, initSppCodec())
    waitFor p.start()
    t.onWrite = proc(uuid, s: string) =
      sent.add(s)
      if s == "CMD17*":
        t.push("^R000")
        t.push("000B001234/v2.0.0/2.2.0/v2.0.0-gen2.2/v2.0.0-gen2.2/^")
        t.push("...\r\n")
        t.push("ACK01")
    let v = waitFor p.version(500)
    check v["reader_sn"].getStr == "R000000B001234"
    check v["mcu_firmware_version"].getStr == "v2.0.0"
    check v["chip_config_version"].getStr == "v2.0.0-gen2.2"
    check v["assay_manager_version"].getStr == "v2.0.0-gen2.2"
    check "CMD17*" in sent
    check "CMD10*" notin sent
  test "isGen2ReaderReport identifies Gen 2 hardware and rejects non-Gen-2 payloads":
    check isGen2ReaderReport(%*{"reader_sn": "R000000B001234", "mcu_firmware_version": "v2.0.0"}) == false
    check isGen2ReaderReport(%*{"reader_sn": "R200000B001234", "mcu_firmware_version": "v1.0.1"}) == true
    check isGen2ReaderReport(%*{"fcc": "2AC7Z-ESPS3WROOM1"}) == true
    check isGen2ReaderReport(%*{"device_name": "Metrix Reader", "aducm355_version": "2.2.0"}) == true
    check isGen2ReaderReport(%*{"device_name": "Generic USB Modem"}) == false
    check isGen2ReaderReport(newJObject()) == false

  test "parseVersionReport sanitizes erased 0xFF flash slots":
    let erased = "\xff".repeat(64) & "v2.0.0"
    let r17 = parseVersionReport("^R200000B001234/v2.0.0/2.2.0/" & erased & "/v2.0.0-gen2.2/^")
    check r17["chip_config_version"].getStr() == "Erased (needs update)"
    check r17["assay_manager_version"].getStr() == "v2.0.0-gen2.2"
    let r10 = parseVersionReport("Chip Config Version: " & erased & "\nAssay Manager Version: " & erased & "\n")
    check r10["chip_config_version"].getStr() == "Erased (needs update)"
    check r10["assay_manager_version"].getStr() == "Erased (needs update)"

  test "expectReply aborts immediately when p.aborted is set":
    let tr = PushTransport(writes: @[])
    let p = newStm32Protocol(tr, initSppCodec())
    waitFor p.start()
    p.aborted = true
    var raised = false
    try:
      discard waitFor p.expectReply(@["OK"], 5000)
    except TransportError:
      raised = true
    check raised
