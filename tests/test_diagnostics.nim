import std/[unittest, strutils, uri]
import "../src/metrix/diagnostics"

suite "diagnostics scrubber and issue report":
  test "scrubDiagnostics redacts serials, BLE unit numbers, MACs, device UUIDs, home paths, and emails":
    let sample =
      "Connected to Metrix Reader 1234 at /Users/alice/Downloads/metrix.ipa\n" &
      "<= ^R200000B001234/v2.0.0/2.2.0/v2.0.0-gen2.2/v2.0.0-gen2.2/^\n" &
      "Reader - SN: R100000A009876\n" &
      "PCBA - SN: B2000000001234\n" &
      "Addr: AA:BB:CC:DD:EE:FF uuid=462177F8-4FE8-4834-1788-9D69ACC16D9E\n" &
      "Allowed: 0000abf0-0000-1000-8000-00805f9b34fb 00000000-0000-0000-0000-00000000abf5\n" &
      "Contact: tester@example.com on C:\\Users\\bob\\Desktop\\metrix.ipa\n"
    let cleaned = scrubDiagnostics(sample)
    check not cleaned.contains("001234")
    check not cleaned.contains("009876")
    check not cleaned.contains("B2000000001234")
    check not cleaned.contains("1234")
    check not cleaned.contains("alice")
    check not cleaned.contains("bob")
    check not cleaned.contains("tester@example.com")
    check not cleaned.contains("AA:BB:CC:DD:EE:FF")
    check not cleaned.contains("462177F8-4FE8-4834-1788-9D69ACC16D9E")
    check cleaned.contains("R2xxxxxxBxxxxxx")
    check cleaned.contains("R1xxxxxxAxxxxxx")
    check cleaned.contains("PCBA - SN: [REDACTED]")
    check cleaned.contains("Metrix Reader XXXX")
    check cleaned.contains("XX:XX:XX:XX:XX:XX")
    check cleaned.contains("<device-uuid>")
    check cleaned.contains("0000abf0-0000-1000-8000-00805f9b34fb")
    check cleaned.contains("00000000-0000-0000-0000-00000000abf5")
    check cleaned.contains("/Users/<redacted>/Downloads/metrix.ipa")
    check cleaned.contains("C:\\Users\\<redacted>\\Desktop\\metrix.ipa")
    check cleaned.contains("<redacted-email>")
    check cleaned.contains("v2.0.0-gen2.2")
    let newSn = scrubDiagnostics("<= ^R21112BS001910/v1.1.2/2.2.0/^\n")
    check not newSn.contains("R21112BS001910")
    check not newSn.contains("001910")
    check newSn.contains("R2xxxxxxxxxxxx")

  test "buildIssueReport tail-trims long logs when maxLogChars is set":
    var longLog = ""
    for i in 1 .. 100:
      longLog.add("line-" & $i & ": R200000B001234 ok\n")
    let full = buildIssueReport("Bluetooth", "https://example.test", "Chrome", "v2.0.0", "v2.0.0-gen2.2", "v2.0.0-gen2.2", "v1.0.1", "Timeout", longLog, true, maxLogChars = 0)
    let trimmed = buildIssueReport("Bluetooth", "https://example.test", "Chrome", "v2.0.0", "v2.0.0-gen2.2", "v2.0.0-gen2.2", "v1.0.1", "Timeout", longLog, true, maxLogChars = 300)
    check full.contains("line-1:")
    check full.contains("line-100:")
    check not full.contains("001234")
    check trimmed.len < full.len
    check trimmed.contains("trimmed for URL length")
    check trimmed.contains("line-100:")
    check trimmed.contains("legacy BLE behavior detected")

  test "suggestIssueTitle uses errorText or latest log [ERROR]/[WARN] and scrubs/truncates":
    check suggestIssueTitle("[ProbeError] R200000B001234 failed", "") == "Bug: [ProbeError] R2xxxxxxBxxxxxx failed"
    check suggestIssueTitle("", "[INFO] ok\n[ERROR:Bundle] Missing chip config for Metrix Reader 1234\n") ==
      "Bug: Missing chip config for Metrix Reader XXXX"
    check suggestIssueTitle("", "[INFO] ok\n[WARN] Initial probe timed out\n") == "Bug: Initial probe timed out"
    check suggestIssueTitle("", "[INFO] all good\n") == "Bug report"
    check suggestIssueTitle("", "[ERROR] User cancelled the requestDevice() chooser.\n[INFO] connected\n") == "Bug report"
    check suggestIssueTitle("", "[ERROR] No port selected by the user.\n[WARN] Real warning\n") == "Bug: Real warning"
    let longErr = "x".repeat(120)
    let longTitle = suggestIssueTitle(longErr, "")
    check longTitle.len == 85 # "Bug: " + 77 + "..."
    check longTitle.endsWith("...")

  test "buildGitHubIssueUrl URL-encodes title and body with %20 and labels=bug":
    let u = buildGitHubIssueUrl("https://github.com/elijahr/metrix-firmware-updater/", "Bug: CMD01 timeout", "Line 1\nLine 2")
    check u.startsWith("https://github.com/elijahr/metrix-firmware-updater/issues/new?labels=bug&title=")
    check u.contains(encodeUrl("Bug: CMD01 timeout", usePlus = false))
    check u.contains(encodeUrl("Line 1\nLine 2", usePlus = false))
    check not u.contains("+")
