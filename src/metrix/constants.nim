## Single source of truth for protocol constants (design v3 §2.3, §3, §9.1).
## All values [CARRIED from design doc, unverified]. UUIDs MUST stay lowercase.
const
  Abf0* = "0000abf0-0000-1000-8000-00805f9b34fb"  ## primary service
  Abf1* = "0000abf1-0000-1000-8000-00805f9b34fb"  ## SPP in  -> STM32 (write-no-response)
  Abf2* = "0000abf2-0000-1000-8000-00805f9b34fb"  ## SPP out <- STM32 (notify, ## fragmented)
  Abf3* = "0000abf3-0000-1000-8000-00805f9b34fb"  ## command (BLE01*)
  Abf5* = "00000000-0000-0000-0000-00000000abf5"  ## ESP OTA control (non-base UUID)
  Abf6* = "00000000-0000-0000-0000-00000000abf6"  ## ESP OTA data   (non-base UUID)

  CmdAppVersion* = "CMD17"   ## STM32 version JSON (NOT BLE01)
  CmdEspVersion* = "BLE01"
  CmdUnlock*     = "CMD98"
  CmdLock*       = "CMD97"
  CmdFirmware*   = "CMD03"   ## STM32 app
  CmdAssay*      = "CMD02"
  CmdChip*       = "CMD01"

  Stm32AppSize*    = 196608
  Stm32ConfigSize* = 32768
  EspMagic*        = 0xE9'u8
  EspOtaBegin*     = 0x00'u8
  EspOtaEnd*       = 0x03'u8
  EspOtaChunk*     = 128
  EspOtaHardMax*   = 255
  Abf1ChunkDefault* = 180
  ChunkFloor*       = 20

  # Substring matches against the reassembled ABF2 message (design §3.1, §3.2).
  MatchCleanup*        = "Clean up old firmware"
  MatchPromptFirmware* = "Please send new firmware file"
  MatchPromptAssay*    = "Please send assay manager configuration file"
  MatchPromptChip*     = "Please send chip selection configuration file"
  MatchSizeEcho*       = "Received"
  MatchSuccess*        = "updated successfully!"
  MatchBootInfo*       = "Boot info updated successfully!"
  MatchIncomplete*     = "is incomplete"
  MatchOversizeFw*     = "exceeds 192KB"
  MatchOversizeCfg*    = "exceeds 32KB"
  MatchFlashError*     = "Failed to write to MCU FLASH"
