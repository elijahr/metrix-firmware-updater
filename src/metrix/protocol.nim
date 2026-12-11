## STM32 ASCII command/ACK state machine supporting both BLE (huart6 ACK0x) and
## wired USB-C (huart2 verbose), plus v1.0.1 CMD10* metadata fallback.
import std/[strutils, json]
import "./asyncshim"
import "./transport"
import "./spp"
import "./errors"
import "./constants"

type
  Stm32Protocol* = ref object
    transport: Transport
    codec: SppCodec
    buf: seq[seq[byte]]
    accum*: string
    started: bool
    aborted*: bool
    log*: proc(line: string) {.closure.}

proc newStm32Protocol*(t: Transport; c: SppCodec): Stm32Protocol =
  Stm32Protocol(transport: t, codec: c, buf: @[], accum: "", started: false,
                log: proc(line: string) = discard)

proc clearBuffer*(p: Stm32Protocol) =
  p.buf.setLen(0)
  p.accum = ""

proc deliver(p: Stm32Protocol; msg: seq[byte]) =
  let s = asStr(msg)
  p.log("<= " & s)
  p.buf.add(msg)
  var clean = s
  if clean.endsWith("*") and clean.len > 1:
    clean.setLen(clean.len - 1)
  if clean.endsWith("\n"):
    p.accum.add(clean)
  else:
    p.accum.add(clean & "\n")

proc start*(p: Stm32Protocol): Future[void] {.async.} =
  if p.started: return
  let cap = p
  await p.transport.startNotify(Abf2, proc(bytes: seq[byte]) =
    for m in cap.codec.feed(bytes): cap.deliver(m))
  p.started = true

proc classifyError(msg: string; allowUnknown = false) =
  ## Raise the mapped exception for a known error reply (design §2.5 / huart6).
  if msg.contains(MatchIncomplete) or msg.contains(MatchOversizeFw) or msg.contains(MatchOversizeCfg):
    raise newException(SizeMismatch, msg)
  elif msg.contains(MatchFlashError) or msg.contains(MatchUpdateFailed) or
       msg.contains(MatchBootInfoFailed) or msg.contains(AckFlashErr):
    raise newException(FlashError, msg)
  elif msg.contains("Reader is locked") or msg.contains("Command too long") or
       msg.contains(AckBusy):
    raise newException(UnexpectedReply, msg)
  elif not allowUnknown and (msg.contains(MatchUnknownCmd) or
       msg.contains(AckUnknown) or msg.contains("Unknown command")):
    raise newException(UnexpectedReply, msg)

proc sendCommand*(p: Stm32Protocol; cmd: string): Future[void] {.async.} =
  p.log("=> " & cmd & "*")
  await p.transport.write(Abf1, toBytes(cmd & "*"), p.transport.supportsWriteResponse(Abf1))

proc expectReply*(p: Stm32Protocol; substrings: seq[string]; timeoutMs: int;
                  allowUnknown = false): Future[seq[byte]] {.async.} =
  let deadline = nowMs() + float(timeoutMs)
  while nowMs() < deadline:
    if p.aborted:
      raise newException(TransportError, "Disconnected while waiting for reader")
    var i = 0
    while i < p.buf.len:
      let s = asStr(p.buf[i])
      classifyError(s, allowUnknown)
      for sub in substrings:
        if s.contains(sub):
          let matched = p.buf[i]
          p.buf.delete(i)
          return matched
      inc i
    if p.accum.len > 0:
      let joined = p.accum.replace("\r", "").replace("\n", "")
      for sub in substrings:
        if p.accum.contains(sub) or joined.contains(sub):
          classifyError(p.accum, allowUnknown)
          p.buf.setLen(0)
          return toBytes(p.accum)
    await sleepMs(5)
  raise newException(TimeoutError, "timeout waiting for " & $substrings)

proc expectPrompt*(p: Stm32Protocol; substrings: seq[string]; timeoutMs: int): Future[seq[byte]] {.async.} =
  return await p.expectReply(substrings, timeoutMs)

proc flushRx*(p: Stm32Protocol): Future[void] {.async.} =
  ## Flush any power-on UART glitch bytes in the STM32's 8-byte RX buffer.
  p.log("=> * (flush RX)")
  await p.transport.write(Abf1, @[byte('*')], p.transport.supportsWriteResponse(Abf1))
  await sleepMs(60)
  p.clearBuffer()

proc enableDebugMode*(p: Stm32Protocol; timeoutMs = 3000): Future[void] {.async.} =
  ## Switch STM32 into MOD03 debug mode so wired huart2 prints verbose status.
  ## v1.0.1 does not implement MOD03* and replies Unknown OTA request (ignored).
  ## If reader is in status 11 (CMD97), switch_mode replies "Cannot switch mode now" / ACK03.
  p.clearBuffer()
  await p.sendCommand(CmdModeDebug)
  try:
    discard await p.expectReply(
      @[MatchModeSwitched, "Current Mode:", "Cannot switch mode now",
        MatchUnknownCmd, AckOk, AckUnknown, AckFlashErr],
      timeoutMs, allowUnknown = true)
  except UpdaterError:
    discard
  p.clearBuffer()

proc sanitizeVersionField*(s: string): string =
  if '\xff' in s:
    return "Erased (needs update)"
  s

proc parseVersionReport*(raw: string): JsonNode =
  ## Parse JSON, v2.0.0 caret-delimited CMD17*, or 16-line CMD10* reports into
  ## a uniform JsonNode containing `mcu_firmware_version` and sibling fields.
  if raw.contains("mcu_firmware_version"):
    let firstBrace = raw.find('{')
    let lastBrace = raw.rfind('}')
    if firstBrace >= 0 and lastBrace >= firstBrace:
      return parseJson(raw[firstBrace .. lastBrace])
    var s = raw.strip()
    s.removeSuffix("*")
    return parseJson(s)

  result = newJObject()
  let c1 = raw.find('^')
  if c1 >= 0:
    let c2 = raw.find('^', c1 + 1)
    if c2 > c1:
      let inner = raw[c1 + 1 ..< c2].replace("\r", "").replace("\n", "")
      let parts = inner.split('/')
      if parts.len >= 5:
        result["reader_sn"] = %parts[0].strip()
        result["mcu_firmware_version"] = %parts[1].strip()
        result["aducm355_version"] = %parts[2].strip()
        result["chip_config_version"] = %sanitizeVersionField(parts[3].strip())
        result["assay_manager_version"] = %sanitizeVersionField(parts[4].strip())
        result["firmware_part_number"] = %(if parts.len > 5: parts[5].strip() else: "")
        return result

  for line in raw.splitLines():
    let cleanLine = line.strip()
    if cleanLine.len == 0: continue
    let colon = cleanLine.find(':')
    if colon > 0:
      let k = cleanLine[0 ..< colon].strip()
      let v = cleanLine[colon + 1 .. ^1].strip()
      case k
      of "MCU Firmware Version": result["mcu_firmware_version"] = %v
      of "Chip Config Version": result["chip_config_version"] = %sanitizeVersionField(v)
      of "Assay Manager Version": result["assay_manager_version"] = %sanitizeVersionField(v)
      of "355 Firmware Version": result["aducm355_version"] = %v
      of "Reader - SN": result["reader_sn"] = %v
      of "PCBA - SN": result["pcba_sn"] = %v
      of "Firmware Part Number": result["firmware_part_number"] = %v
      of "Device Name": result["device_name"] = %v
      of "FCC": result["fcc"] = %v
      else: discard

proc isGen2ReaderReport*(v: JsonNode): bool =
  ## True when CMD17* / CMD10* metadata identifies a Metrix Reader Gen 2.
  if v.kind != JObject: return false
  let sn = v{"reader_sn"}.getStr("").toUpperAscii()
  let fcc = v{"fcc"}.getStr("").toUpperAscii()
  let dev = v{"device_name"}.getStr("").toLowerAscii()
  let mcu = v{"mcu_firmware_version"}.getStr("")
  let s355 = v{"aducm355_version"}.getStr("")
  if sn.startsWith("R2"): return true
  if fcc.contains("ESPS3"): return true
  if dev.contains("metrix reader") and (s355.len > 0 or mcu.len > 0): return true
  false

proc version*(p: Stm32Protocol; timeoutMs = 15000): Future[JsonNode] {.async.} =
  p.clearBuffer()
  await p.sendCommand(CmdAppVersion)         # CMD17
  let msg = await p.expectReply(
    @["mcu_firmware_version", "^...", "MCU Firmware Version:", MatchUnknownCmd, AckUnknown],
    timeoutMs, allowUnknown = true)
  let s = asStr(msg)
  let combined = if p.accum.len >= s.len: p.accum else: s
  if combined.contains("mcu_firmware_version") or
     combined.contains("MCU Firmware Version:") or
     (combined.contains('^') and combined.contains('/')):
    if combined.contains('^') and combined.find('^', combined.find('^') + 1) < 0:
      await sleepMs(80)
    let finalRaw = if p.accum.len >= combined.len: p.accum else: combined
    p.clearBuffer()
    return parseVersionReport(finalRaw)

  # Fallback for v1.0.1 readers where CMD17* is unknown -> query CMD10*
  p.clearBuffer()
  await p.sendCommand(CmdMetaReport)         # CMD10
  discard await p.expectReply(@[MatchMetaDone, AckOk], timeoutMs, allowUnknown = true)
  let reportRaw = p.accum
  p.clearBuffer()
  return parseVersionReport(reportRaw)

proc espVersion*(p: Stm32Protocol; timeoutMs = 5000): Future[string] {.async.} =
  p.clearBuffer()
  p.log("=> " & CmdEspVersion & "* (ABF3)")
  await p.transport.write(Abf3, toBytes(CmdEspVersion & "*"), false)
  let reply = await p.expectReply(@["v0.", "v1.", "v2.", "1.", "2."], timeoutMs)
  var ver = asStr(reply).strip()
  ver.removeSuffix("*")
  p.clearBuffer()
  return ver

proc unlock*(p: Stm32Protocol; timeoutMs = 15000): Future[void] {.async.} =
  p.clearBuffer()
  await p.sendCommand(CmdUnlock)             # CMD98 — acknowledge-or-abort
  try:
    discard await p.expectReply(
      @[AckOk, "Unlocked", "nlock", AckUnknown, MatchUnknownCmd],
      timeoutMs, allowUnknown = true)
    p.clearBuffer()
  except TimeoutError:
    raise newException(UnexpectedReply, "CMD98 not acknowledged")

proc lock*(p: Stm32Protocol; timeoutMs = 3000): Future[void] {.async.} =
  p.clearBuffer()
  await p.sendCommand(CmdLock)
  try:
    discard await p.expectReply(
      @[AckOk, "Locked", "locked", AckUnknown, MatchUnknownCmd],
      timeoutMs, allowUnknown = true)
    p.clearBuffer()
  except TimeoutError:
    discard

proc reboot*(p: Stm32Protocol; timeoutMs = 2000): Future[void] {.async.} =
  p.clearBuffer()
  await p.sendCommand(CmdReboot)
  try:
    discard await p.expectReply(
      @[AckOk, "Command received: CMD04", "Starting Firmware"],
      timeoutMs, allowUnknown = true)
    p.clearBuffer()
  except TimeoutError:
    discard

proc readReceivedSize*(p: Stm32Protocol; timeoutMs = 10000): Future[int] {.async.} =
  let msg = await p.expectReply(@[MatchSizeEcho], timeoutMs)
  let s = asStr(msg)
  let idx = s.find("size ")
  if idx < 0: raise newException(UnexpectedReply, "unparseable size echo: " & s)
  var j = idx + 5
  var digits = ""
  while j < s.len and s[j] in {'0'..'9'}: digits.add s[j]; inc j
  if digits.len == 0: raise newException(UnexpectedReply, "no digits in size echo: " & s)
  return parseInt(digits)
