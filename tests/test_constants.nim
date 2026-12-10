import std/[unittest, strutils]
import "../src/metrix/constants"

suite "constants":
  test "UUIDs are lowercase (Web Bluetooth rejects uppercase)":
    for u in [Abf0, Abf1, Abf2, Abf3, Abf4, Abf5, Abf6]:
      check u == u.toLowerAscii
  test "base vs non-base UUID forms":
    check Abf0 == "0000abf0-0000-1000-8000-00805f9b34fb"
    check Abf2 == "0000abf2-0000-1000-8000-00805f9b34fb"
    check Abf4 == "0000abf4-0000-1000-8000-00805f9b34fb"
    check Abf5 == "00000000-0000-0000-0000-00000000abf5"
    check Abf6 == "00000000-0000-0000-0000-00000000abf6"
  test "sizes, chunking, USB bauds, and magic":
    check Stm32AppSize == 196608
    check Stm32ConfigSize == 32768
    check EspMagic == 0xE9'u8
    check Abf1ChunkDefault == 128
    check Abf1ChunkDefault <= 244
    check (256 mod Abf1ChunkDefault) == 0
    check (Stm32ConfigSize mod Abf1ChunkDefault) == 0
    check (Stm32AppSize mod Abf1ChunkDefault) == 0
    check UsbBaudPrimary == 460800
    check UsbBaudFallback == 115200
  test "commands and ACK tokens":
    check CmdAppVersion == "CMD17"
    check CmdMetaReport == "CMD10"
    check CmdUnlock == "CMD98"
    check CmdLock == "CMD97"
    check CmdFirmware == "CMD03"
    check CmdReboot == "CMD04"
    check CmdAssay == "CMD02"
    check CmdChip == "CMD01"
    check CmdEspVersion == "BLE01"
    check CmdModeDebug == "MOD03"
    check AckOk == "ACK01"
    check AckBusy == "ACK02"
    check AckFlashErr == "ACK03"
    check AckUnknown == "ACK04"
    check AckPrompt == "ACK05"
