import std/[unittest, strutils]
import "../src/metrix/constants"

suite "constants":
  test "UUIDs are lowercase (Web Bluetooth rejects uppercase)":
    for u in [Abf0, Abf1, Abf2, Abf3, Abf5, Abf6]:
      check u == u.toLowerAscii
  test "base vs non-base UUID forms":
    check Abf0 == "0000abf0-0000-1000-8000-00805f9b34fb"
    check Abf2 == "0000abf2-0000-1000-8000-00805f9b34fb"
    check Abf5 == "00000000-0000-0000-0000-00000000abf5"
    check Abf6 == "00000000-0000-0000-0000-00000000abf6"
  test "sizes and magic":
    check Stm32AppSize == 196608
    check Stm32ConfigSize == 32768
    check EspMagic == 0xE9'u8
  test "commands carry no terminator":
    check CmdAppVersion == "CMD17"
    check CmdUnlock == "CMD98"
    check CmdLock == "CMD97"
    check CmdFirmware == "CMD03"
    check CmdAssay == "CMD02"
    check CmdChip == "CMD01"
    check CmdEspVersion == "BLE01"
