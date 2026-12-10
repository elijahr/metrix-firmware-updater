## Single source of truth for protocol constants (verified against STM32_Application
## v2.0.0-gen2.2 at link base 0x08010000, esp32_ble_ota-v1.0.6, and live hardware).
## UUIDs MUST stay lowercase (Web Bluetooth rejects uppercase).
const
  Abf0* = "0000abf0-0000-1000-8000-00805f9b34fb"  ## primary service
  Abf1* = "0000abf1-0000-1000-8000-00805f9b34fb"  ## SPP in  -> STM32 (read + write-no-response)
  Abf2* = "0000abf2-0000-1000-8000-00805f9b34fb"  ## SPP out <- STM32 (read + notify, ## fragmented)
  Abf3* = "0000abf3-0000-1000-8000-00805f9b34fb"  ## command (BLE01*)
  Abf4* = "0000abf4-0000-1000-8000-00805f9b34fb"  ## unused notify characteristic in GATT table
  Abf5* = "00000000-0000-0000-0000-00000000abf5"  ## ESP OTA control (non-base UUID)
  Abf6* = "00000000-0000-0000-0000-00000000abf6"  ## ESP OTA data   (non-base UUID)

  CmdAppVersion*     = "CMD17"   ## STM32 v2.0.0 version query (^...^ over BLE; text over USB)
  CmdMetaReport*     = "CMD10"   ## 16-line metadata/version report (v1.0.1 & v2.0.0)
  CmdEspVersion*     = "BLE01"   ## ESP32 BLE firmware version query on ABF3
  CmdUnlock*         = "CMD98"   ## unlock reader (_reader_status 11 -> 4 in v2.0.0)
  CmdLock*           = "CMD97"   ## lock reader (_reader_status 4 -> 11 in v2.0.0)
  CmdFirmware*       = "CMD03"   ## STM32 app (staging slot 0x08040000, 192 KB)
  CmdReboot*         = "CMD04"   ## STM32 __NVIC_SystemReset() to apply staged app
  CmdAssay*          = "CMD02"   ## STM32 assay config (0x08070000, 32 KB)
  CmdChip*           = "CMD01"   ## STM32 chip selection config (0x08078000, 32 KB)
  CmdModeStandalone* = "MOD00"
  CmdModeStation*    = "MOD01"
  CmdModeNormal*     = "MOD02"
  CmdModeDebug*      = "MOD03"   ## enables huart2 output ([0x200005b4]=1) & status=4

  Stm32AppSize*     = 196608
  Stm32ConfigSize*  = 32768
  EspMagic*         = 0xE9'u8
  EspOtaBegin*      = 0x00'u8
  EspOtaEnd*        = 0x03'u8
  EspOtaChunk*      = 128
  EspOtaHardMax*    = 255
  Abf1ChunkDefault* = 128        ## evenly divides 256-byte flash write block, 32768, 196608
  ChunkFloor*       = 20

  # USB-C Web Serial constants (WCH CH340 bridge to STM32 USART2 / huart2)
  UsbBaudPrimary*   = 460800     ## measured on live Metrix Reader Gen 2 (/dev/cu.usbserial-10)
  UsbBaudFallback*  = 115200     ## nominal huart2.Init.BaudRate at 0x08021a34
  UsbCh340Vid*      = 0x1A86
  UsbCh340Pid*      = 0x7523

  # BLE huart6 (flag = 1) compact reply tokens (0x0801c3a0)
  AckOk*       = "ACK01"         ## command / flash complete ACK
  AckBusy*     = "ACK02"         ## reader busy (_reader_status in {1,2,3,5})
  AckFlashErr* = "ACK03"         ## erase/program failure
  AckUnknown*  = "ACK04"         ## unknown/unsupported OTA request
  AckPrompt*   = "ACK05"         ## erase complete; ready for raw binary stream

  # Wired huart2 (flag = 0) verbose substring matches (0x0801c34c)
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
  MatchUnknownCmd*     = "Unknown OTA request"
  MatchModeSwitched*   = "Mode switched successfully"
  MatchMetaDone*       = "Device meta data report done"
  MatchUpdateFailed*   = "update failed"
  MatchBootInfoFailed* = "Boot info update failed"
