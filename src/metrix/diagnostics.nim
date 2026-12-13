## Privacy scrubber & GitHub issue diagnostic report builder (C + JS compatible).
import std/[strutils, uri]

const
  AllowedMetrixUuids = [
    "0000abf0-0000-1000-8000-00805f9b34fb",
    "0000abf1-0000-1000-8000-00805f9b34fb",
    "0000abf2-0000-1000-8000-00805f9b34fb",
    "0000abf3-0000-1000-8000-00805f9b34fb",
    "0000abf4-0000-1000-8000-00805f9b34fb",
    "00000000-0000-0000-0000-00000000abf5",
    "00000000-0000-0000-0000-00000000abf6"
  ]

proc isAsciiDigit(c: char): bool {.inline.} = c in '0' .. '9'
proc isAsciiUpper(c: char): bool {.inline.} = c in 'A' .. 'Z'
proc isAsciiAlnum(c: char): bool {.inline.} = c in '0' .. '9' or c in 'A' .. 'Z' or c in 'a' .. 'z'
proc isHex(c: char): bool {.inline.} = c in '0' .. '9' or c in 'a' .. 'f' or c in 'A' .. 'F'
proc isEmailLocal(c: char): bool {.inline.} = c in '0' .. '9' or c in 'a' .. 'z' or c in 'A' .. 'Z' or c in {'.', '_', '+', '-'}
proc isEmailDom(c: char): bool {.inline.} = c in '0' .. '9' or c in 'a' .. 'z' or c in 'A' .. 'Z' or c in {'.', '-'}

proc scrubReaderSerials(s: string): string =
  result = newStringOfCap(s.len)
  var i = 0
  while i < s.len:
    if i + 14 <= s.len and s[i] == 'R' and
       (i == 0 or not isAsciiAlnum(s[i - 1])) and
       (i + 14 == s.len or not isAsciiAlnum(s[i + 14])) and
       isAsciiUpper(s[i + 7]):
      var ok = true
      for k in 1 .. 6:
        if not isAsciiDigit(s[i + k]): ok = false; break
      if ok:
        for k in 8 .. 13:
          if not isAsciiDigit(s[i + k]): ok = false; break
      if ok:
        result.add('R')
        result.add(s[i + 1])
        result.add("xxxxxx")
        result.add(s[i + 7])
        result.add("xxxxxx")
        i += 14
        continue
    if i + 12 <= s.len and s[i] == 'R' and isAsciiDigit(s[i + 1]) and
       (i == 0 or not isAsciiAlnum(s[i - 1])):
      var j = i + 1
      var digits = 0
      var uppersAfterR = 0
      while j < s.len and (j - i) < 18 and (isAsciiDigit(s[j]) or isAsciiUpper(s[j])):
        if isAsciiDigit(s[j]): inc digits
        else: inc uppersAfterR
        inc j
      if (j - i) in 12 .. 18 and (j == s.len or not isAsciiAlnum(s[j])) and
         digits >= 6 and uppersAfterR >= 1:
        result.add('R')
        result.add(s[i + 1])
        result.add("xxxxxxxxxxxx")
        i = j
        continue
    result.add(s[i])
    inc i

proc scrubPcbaSerials(s: string): string =
  # First redact explicit "PCBA - SN: <token>" values
  var lines = s.splitLines()
  for idx, ln in lines:
    let tag = "PCBA - SN:"
    let pos = ln.find(tag)
    if pos >= 0:
      lines[idx] = ln[0 ..< pos + tag.len] & " [REDACTED]"
  let step1 = lines.join("\n")

  # Then redact standalone B + 12..16 digit serials
  result = newStringOfCap(step1.len)
  var i = 0
  while i < step1.len:
    if step1[i] == 'B' and (i == 0 or not isAsciiAlnum(step1[i - 1])):
      var j = i + 1
      while j < step1.len and isAsciiDigit(step1[j]):
        inc j
      let digits = j - (i + 1)
      if digits >= 12 and (j == step1.len or not isAsciiAlnum(step1[j])):
        result.add("Bxxxxxxxxxxxx")
        i = j
        continue
    result.add(step1[i])
    inc i

proc scrubBleNames(s: string): string =
  const prefix = "Metrix Reader "
  result = newStringOfCap(s.len)
  var i = 0
  while i < s.len:
    if i + prefix.len + 4 <= s.len and s[i ..< i + prefix.len] == prefix and
       isAsciiDigit(s[i + prefix.len]) and
       isAsciiDigit(s[i + prefix.len + 1]) and
       isAsciiDigit(s[i + prefix.len + 2]) and
       isAsciiDigit(s[i + prefix.len + 3]) and
       (i + prefix.len + 4 == s.len or not isAsciiAlnum(s[i + prefix.len + 4])):
      result.add(prefix)
      result.add("XXXX")
      i += prefix.len + 4
      continue
    result.add(s[i])
    inc i

proc isUuidAt(s: string; i: int): bool =
  if i + 36 > s.len: return false
  if i > 0 and (isHex(s[i - 1]) or s[i - 1] == '-'): return false
  if i + 36 < s.len and (isHex(s[i + 36]) or s[i + 36] == '-'): return false
  for k in 0 ..< 36:
    if k in [8, 13, 18, 23]:
      if s[i + k] != '-': return false
    else:
      if not isHex(s[i + k]): return false
  true

proc scrubUuids(s: string): string =
  result = newStringOfCap(s.len)
  var i = 0
  while i < s.len:
    if isUuidAt(s, i):
      let u = s[i ..< i + 36]
      if u.toLowerAscii() in AllowedMetrixUuids:
        result.add(u)
      else:
        result.add("<device-uuid>")
      i += 36
      continue
    result.add(s[i])
    inc i

proc isMacAt(s: string; i: int): bool =
  if i + 17 > s.len: return false
  let sep = s[i + 2]
  if sep != ':' and sep != '-': return false
  if i > 0 and (isHex(s[i - 1]) or s[i - 1] == sep): return false
  if i + 17 < s.len and (isHex(s[i + 17]) or s[i + 17] == sep): return false
  for grp in 0 ..< 6:
    let base = i + grp * 3
    if not isHex(s[base]) or not isHex(s[base + 1]): return false
    if grp < 5 and s[base + 2] != sep: return false
  true

proc scrubMacs(s: string): string =
  result = newStringOfCap(s.len)
  var i = 0
  while i < s.len:
    if isMacAt(s, i):
      result.add("XX:XX:XX:XX:XX:XX")
      i += 17
      continue
    result.add(s[i])
    inc i

proc scrubHomePaths(s: string): string =
  const prefixes = ["/Users/", "/home/", "C:\\Users\\", "C:/Users/"]
  result = newStringOfCap(s.len)
  var i = 0
  while i < s.len:
    var matched = ""
    for p in prefixes:
      if i + p.len <= s.len and s[i ..< i + p.len] == p:
        matched = p
        break
    if matched.len > 0:
      result.add(matched)
      var j = i + matched.len
      if j < s.len and not (s[j] in {'/', '\\', ' ', '\t', '\r', '\n', '"', '\''}):
        while j < s.len and not (s[j] in {'/', '\\', ' ', '\t', '\r', '\n', '"', '\''}):
          inc j
        result.add("<redacted>")
      i = j
      continue
    result.add(s[i])
    inc i

proc scrubEmails(s: string): string =
  result = newStringOfCap(s.len)
  var i = 0
  while i < s.len:
    if s[i] == '@' and result.len > 0 and isEmailLocal(result[^1]):
      var localStart = result.len - 1
      while localStart > 0 and isEmailLocal(result[localStart - 1]):
        dec localStart
      var j = i + 1
      var hasDot = false
      while j < s.len and isEmailDom(s[j]):
        if s[j] == '.': hasDot = true
        inc j
      if hasDot and j > i + 3 and s[j - 1] != '.' and s[i + 1] != '.':
        result.setLen(localStart)
        result.add("<redacted-email>")
        i = j
        continue
    result.add(s[i])
    inc i

proc scrubDiagnostics*(text: string): string =
  result = text
  result = scrubReaderSerials(result)
  result = scrubPcbaSerials(result)
  result = scrubBleNames(result)
  result = scrubUuids(result)
  result = scrubMacs(result)
  result = scrubHomePaths(result)
  result = scrubEmails(result)

proc buildIssueReport*(mode, pageUrl, userAgent, mcu, chip, assay, esp, errorText, rawLog: string;
                       legacyEsp: bool; maxLogChars = 0): string =
  let cleanErr = scrubDiagnostics(errorText.strip())
  var cleanLog = scrubDiagnostics(rawLog.strip())
  var truncatedNote = ""
  if maxLogChars > 0 and cleanLog.len > maxLogChars:
    let cut = cleanLog.len - maxLogChars
    let nl = cleanLog.find('\n', cut)
    let startIdx = if nl >= 0 and nl + 1 < cleanLog.len: nl + 1 else: cut
    cleanLog = cleanLog[startIdx .. ^1]
    truncatedNote = "\n_(Older log lines trimmed for URL length. Click **Copy Scrubbed Report** in the updater to paste the full scrubbed log if needed.)_\n"

  let modeStr = if mode.len > 0: mode else: "Not connected"
  let mcuStr = if mcu.len > 0: mcu else: "Unknown"
  let chipStr = if chip.len > 0: chip else: "Unknown"
  let assayStr = if assay.len > 0: assay else: "Unknown"
  let espStr = if esp.len > 0: esp else: "Unknown"
  let errStr = if cleanErr.len > 0: cleanErr else: "None"

  var md = ""
  md.add("> **Privacy & Reminder:** Reader serial numbers, Bluetooth unit IDs, MAC addresses, and local home paths were automatically scrubbed. Please review before posting, and do **not** attach official `.ipa` or `.bin` firmware files.\n\n")
  md.add("### What happened?\n")
  md.add("<!-- Describe what you were doing and what you expected to see. -->\n\n")
  md.add("### Steps to reproduce\n")
  md.add("1. \n2. \n3. \n\n")
  md.add("### Reader & Browser Info (auto-filled)\n")
  md.add("- **Connection:** " & modeStr & "\n")
  md.add("- **Page:** " & (if pageUrl.len > 0: pageUrl else: "Unknown") & "\n")
  md.add("- **Browser / OS:** " & (if userAgent.len > 0: userAgent else: "Unknown") & "\n")
  md.add("- **Main Firmware (MCU):** " & mcuStr & "\n")
  md.add("- **Test Types (Chip Config):** " & chipStr & "\n")
  md.add("- **Test Procedures (Assay Manager):** " & assayStr & "\n")
  md.add("- **Bluetooth Radio (ESP32):** " & espStr & (if legacyEsp: " (legacy BLE behavior detected)" else: "") & "\n")
  md.add("- **Latest Error:** `" & errStr.replace("\n", " ") & "`\n\n")
  md.add("### Scrubbed Terminal Log\n")
  if truncatedNote.len > 0:
    md.add(truncatedNote)
  md.add("```text\n")
  md.add(if cleanLog.len > 0: cleanLog else: "(empty)")
  md.add("\n```\n")
  result = scrubDiagnostics(md)

proc suggestIssueTitle*(errorText, rawLog: string): string =
  var raw = errorText.strip()
  if raw.len == 0 and rawLog.len > 0:
    let lines = rawLog.splitLines()
    for tag in ["[ERROR", "[WARN"]:
      for idx in countdown(lines.len - 1, 0):
        let ln = lines[idx].strip()
        if ln.startsWith(tag):
          if ln.contains("User cancelled") or ln.contains("No port selected by the user"):
            continue
          let rb = ln.find(']')
          let msg = if rb >= 0 and rb + 1 < ln.len: ln[rb + 1 .. ^1].strip() else: ln
          raw = if msg.len > 0: msg else: ln
          break
      if raw.len > 0:
        break
  var clean = scrubDiagnostics(raw).replace("\r", " ").replace("\n", " ").strip()
  if clean.len == 0:
    return "Bug report"
  if clean.len > 80:
    clean = clean[0 ..< 77] & "..."
  "Bug: " & clean

proc buildGitHubIssueUrl*(repoUrl, title, body: string): string =
  var base = repoUrl.strip()
  base.removeSuffix("/")
  base & "/issues/new?labels=bug&title=" & encodeUrl(title, usePlus = false) & "&body=" & encodeUrl(body, usePlus = false)
