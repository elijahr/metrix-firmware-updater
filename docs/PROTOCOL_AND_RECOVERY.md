# Metrix Reader Gen 2 protocol, firmware slots, and recovery notes

> These are informal interoperability observations and recovery notes for the Metrix Reader Gen 2. This is not an official technical manual, may contain inaccuracies or become outdated with future hardware or firmware revisions, and is for informational reference only.

## 1. Multi-processor architecture and firmware slots

The Metrix Reader Gen 2 has three microcontrollers and six non-volatile storage regions:

| Subsystem | Chip / ID | Role | Updateable via web updater? |
|---|---|---|---|
| Main MCU | STM32L4 (ARM Cortex-M4F, 512 KB internal flash, 2 KB pages) | State machine, UI/LEDs, heaters, USB-C UART (`huart2`), BLE bridge UART (`huart6`), sensor UART (`huart3`) | Yes (`CMD03`, `CMD02`, `CMD01`) |
| BLE bridge | ESP32-S3-WROOM-1 (`FCC: 2AC7Z-ESPS3WROOM1`) | BLE GATT SPP bridge (`0xABF0`..`0xABF6`) + self-OTA (`ABF5`/`ABF6`) | Yes, over BLE only (`ABF5`/`ABF6`) |
| Sensor MCU | Analog Devices ADuCM355 (`355 Firmware Version: 2.2.0`) | Electrochemical sweep measurements over `USART3` (`huart3` at `115200 8N1`) | No (not exposed in field OTA) |
| USB-C bridge | WCH CH340 (`VID 0x1A86`, `PID 0x7523`) | Hardware USB-to-UART connected directly to STM32 `USART2` (`huart2`) | Hardware bridge IC (no firmware) |

### 1.1 STM32L4 512 KB internal flash map (`0x08000000`..`0x0807FFFF`)

The internal flash layout below maps across flash erase and program handlers (`0x0801d234`, `0x0801d2c4`, `0x0801d458`, `0x0801d5ec`, `0x0801d7c8`) and `Reset_Handler` (`0x08021d50` at file offset `0x11d50`):

| Address range | Pages (2 KB) | Size | Purpose and owner | Write trigger |
|---|---|---|---|---|
| `0x08000000`..`0x0800F7FF` | 0..30 | 62 KB | Immutable STM32 bootloader | Factory SWD only (never erased by app) |
| `0x0800F800`..`0x0800FFFF` | 31 | 2 KB | Boot-request flag (`uint64_t = 1` at `0x0800F800`) | Written by `0x0801d234` only after `CMD03` receives all 196,608 B |
| `0x08010000`..`0x0803FFFF` | 32..127 | 192 KB | Active application slot (link base `0x08010000`) | Bootloader copies from `0x08040000` on `CMD04*` reboot |
| `0x08040000`..`0x0806FFFF` | 128..223 | 192 KB | Staging application slot | `CMD03*` (`0x0801d5ec`, exact 196,608 B = 768 x 256 B) |
| `0x08070000`..`0x08077FFF` | 224..239 | 32 KB | Assay configuration slot | `CMD02*` (`0x0801d2c4`, exact 32,768 B = 128 x 256 B) |
| `0x08078000`..`0x0807FFFF` | 240..255 | 32 KB | Chip selection configuration slot | `CMD01*` (`0x0801d458`, exact 32,768 B = 128 x 256 B) |

> **Proof of the `0x08010000` link base:** In `STM32_Application-v2.0.0-gen2.2-main.bin`, `Reset_Handler` (`vec[1] = 0x08021d51`) sits at file offset `0x11d50` (`0x08021d50 - 0x11d50 = 0x08010000`), `SCB->VTOR = 0x08010000` sits at file offset `0x10e88`, and string literal pool pointers satisfy `VMA - file_offset == 0x08010000` (for example, `"CMD01"` at file offset `0x2684c` is referenced as `0x0803684c`). The 192 KB active slot (`0x08010000`..`0x0803FFFF`) and 192 KB staging slot (`0x08040000`..`0x0806FFFF`) are contiguous across the 512 KB flash with zero overlap.

### 1.2 Storage split: internal flash, I2C EEPROM, and external 16 MB QSPI flash

Metadata and configuration live in three separate stores (`0x08011e34`, `0x080124b4`, `0x080183f8`..`0x0801885c`, `0x08016844`):

1. **Internal flash config slots (`Chip Config Version` and `Assay Manager Version`):**
   - `getChipConfigVersion` (`0x080124b4`) reads the NUL-terminated ASCII version string directly from internal flash at `0x08078700` (`0x08078000 + 0x0700`, holding `"v2.0.0-gen2.2"` in `STM32_Config_Chip`).
   - `getAssayManagerVersion` (`0x08011e34`) reads the NUL-terminated ASCII version string directly from internal flash at `0x08070041` (`0x08070000 + 0x0041`, right after `stage_cnt` at `0x08070040`, holding `"v2.0.0-gen2.2"` in `STM32_Config_Assay`).
   - Flashing `CMD01*` and `CMD02*` updates both version strings directly because neither is stored in I2C EEPROM.
   - Remove any cartridge or sensor before updating (`0x0801e1c6`): at boot (`0x0801dfec`), `main` zeroes the config RAM structs (`0x08011e88`, `0x08011848`) and skips parsing `0x08070000` or `0x08078000` until a physical sensor is inserted (`0x080120c8 != 0`), at which point `loadSensorConfig` (`0x08012504`) and `loadAssayManager` (`0x08011870`, which calls `__assert_func` if `stage_cnt == 0 || stage_cnt > 12`) run.

2. **I2C EEPROM (`0x080183f8` / `0x0801843c`, `"I2C write mem error!"`):**
   - `0x00`..`0x90`: Factory ID strings (`PCBA - SN`, `PCBA - LOT`, `PCBA - REF`, `Reader - SN`, `Reader - LOT`, `Reader - REF`, `Device Name`, `Manufacturer`, `FCC`).
   - `0xA8` (`16` B): `MCU Firmware Version`, checked and overwritten with `"v2.0.0"` on first boot by `0x0801885c` (`"New MCU firmware version: v2.0.0"`).
   - `0xB8` (`16` B): `Firmware Part Number` (`CMD14*`, read by `0x08018704`).
   - `0xC8` (`16` B): `Reserved Two` (`CMD15*`, read by `0x08018732`).
   - `0xD8` (`16` B): `Reserved Three` (`CMD16*`, read by `0x08018760`).
   - `0xFC` (`4` B LE): Diagnostic test counter (`0x0801878e` / `0x080187d8`).
   - None of `CMD01`..`CMD04` touch EEPROM `0x00..0x90`. Diagnostic results and traces (`CMD05*` / `CMD06*` / `CMD08*` / `CMD12*`) live in external 16 MB QSPI flash (`QUADSPI @ 0xA0001000`).

### 1.3 STM32 bootloader integrity trailer (`0x2A000` and `0x2FFFC`)

Although the STM32 application does not hash the incoming UART stream itself (counting only exact byte counts), `STM32_Application-v2.0.0-gen2.2-main.bin` carries a cryptographic trailer checked by the `0x08000000` bootloader:
- Offset `0x2FFFC..0x30000` (4 B LE): `0x0002A000` (length of hashed image body `L`).
- Offset `L .. L + 32` (`0x2A000..0x2A020`, 32 B): `SHA-256(image[0 : 0x2A000])` = `e232a0ffba9e12ec877b0b6b2fe7aba1cfdf631b4b13d20ec0bd9607660edea7`.
- Offset `L + 32 .. L + 160` (`0x2A020..0x2A0A0`, 128 B): High-entropy 128-byte (1024-bit) signature block (`6f6ee348...0b15a044`), followed by `0x00` padding up to `0x2FFFC`.

If the immutable `0x08000000` bootloader validates that 128-byte signature (for example, RSA-1024) in addition to the SHA-256 digest, custom STM32 application builds flashed via `CMD03*` will be rejected by the bootloader without SWD key or bootloader replacement. Official vendor images carry both. Neither `STM32_Config_Assay` nor `STM32_Config_Chip` contains a hash or signature trailer.

Pre-flight checks in [payloads.nim](../src/metrix/payloads.nim) verify both the Cortex-M4F vector table and this `0x2A000`/`0x2FFFC` SHA-256 trailer before transmitting any bytes.

### 1.4 Config slot binary layouts

- Assay Config (`CMD02*`, `0x08070000`, `STM32_Config_Assay-v2.0.0-gen2.2-main.bin`): Array of `0x800`-byte (2 KB) assay records (`bs1-2heater_4stage` at `0x0000`, `bs3-2heater_1stage` at `0x0800`, `bs6-2heater_4stage` at `0x1000`, `bs7-2heater_4stage` at `0x1800`). Offset `+0x40` holds stage count (`1..16`), and `+0x41` (`0x08070041`) holds `'v2.0.0-gen2.2'`, reported as `Assay Manager Version`.
- Chip Selection Config (`CMD01*`, `0x08078000`, `STM32_Config_Chip-v2.0.0-gen2.2-main.bin`): Array of `0x400`-byte (1 KB) chip profiles (slot 0 at `0x0000` is all `0x00`; slots at `0x0400`, `0x0C00`, `0x1800`, `0x1C00` contain `COVID FLU`, `DEMO`, `COVID 510K`, `COVID`). Offset `0x0700` (`0x08078700`) holds `'v2.0.0-gen2.2'`, reported as `Chip Config Version`.

### 1.5 Acquiring the vendor `.ipa` and extracting firmware payloads

Apple FairPlay DRM inside the vendor iOS app (`com.aptitudemedical.metrix-reader-firmware-updater`) only encrypts the Mach-O executable (`Payload/MetrixReaderFirmwareUpdater.app/MetrixReaderFirmwareUpdater`). The four firmware `.bin` payloads are plain ZIP entries inside the `.ipa`.

Download the `.ipa` via `ipatool` on Windows, macOS, or Linux. Your Apple ID must have accepted Apple's store terms (sign in once in iTunes, Apple Music, or Apple TV on Windows or Mac for a new account). If you run into sign-in errors, check the [`ipatool` GitHub issues](https://github.com/majd/ipatool/issues).

```bash
brew install ipatool   # or download from https://github.com/majd/ipatool/releases
ipatool auth login
ipatool search "Metrix" --platform iphone
ipatool download --purchase --platform iphone -b com.aptitudemedical.metrix-reader-firmware-updater -o metrix.ipa
```

Split the 4 firmware files out of `metrix.ipa`:

```bash
# Automated script (downloads or reads a local .ipa and validates exact byte counts)
bash scripts/fetch_payloads.sh metrix.ipa

# Or extract directly with unzip
mkdir -p payloads
unzip -j metrix.ipa "Payload/MetrixReaderFirmwareUpdater.app/*.bin" -d payloads/
```

For manual GUI extraction, rename `metrix.ipa` to `metrix.zip`, unpack it, open `Payload/MetrixReaderFirmwareUpdater.app` (in macOS Finder, right-click and choose Show Package Contents), and copy the four files below (ignoring `META-INF/com.apple.FixedZipMetadata.bin`).

| File inside `Payload/MetrixReaderFirmwareUpdater.app/` | Command / flash target | Size | Verified SHA-256 |
|---|---|---|---|
| `STM32_Application-v2.0.0-gen2.2-main.bin` | `CMD03` (`0x08040000` to `0x08010000`) | `196,608` B | `4ef0e7da9dd563a3fae3fe742efe7ecd04154b6bcd011974f53f9eba3f505b6d` |
| `STM32_Config_Assay-v2.0.0-gen2.2-main.bin` | `CMD02` (`0x08070000`) | `32,768` B | `bf381443e98de3892d982638b2bf7bb60bec59711d7a6bda3026e9a5b0e94cb9` |
| `STM32_Config_Chip-v2.0.0-gen2.2-main.bin` | `CMD01` (`0x08078000`) | `32,768` B | `4de69430d02e5a54921e7ea519e598b45cd09e7de2eb9c34997051879cea1187` |
| `esp32_ble_ota-v1.0.6.bin` | `ABF5`/`ABF6` (ESP32 OTA partition) | `796,592` B | `dd69c33c9cd4dd9116251e7df6cc5bbbf88a99af5861159bdd32901f6d30b9ba` |

## 2. Dual-UART protocol (`huart2` USB-C and `huart6` BLE)

The STM32 command parser (`0x0801c698`, `flag` in `r1`) behaves differently depending on which UART delivered the command:

| Path | STM32 peripheral | Baud / framing | TX helper | Response style |
|---|---|---|---|---|
| USB-C (CH340) | `USART2` (`huart2 @ 0x200064f4`) | `460800 8N1` on `v1.0.1`; `115200 8N1` on `v2.0.0` (`0x08021a40`, `SYSCLK=64MHz`) | `0x0801c34c` (`flag = 0`) | Verbose ASCII lines (`\r\n`), gated in `v2.0.0` by `[0x200005b4]` until `MOD03*`/`MOD01*` |
| BLE bridge (ESP32) | `USART1` (`0x20006464 @ 0x40013800`, labeled `huart6` in earlier notes) | `115200 8N1` (`0x080219a8`, `GPIO17`/`GPIO18` on ESP32 `UART_NUM_1` `0x4200dc44`) | `0x0801c3a0` (`flag = 1`) | Compact tokens (`ACK01`..`ACK05`) + `^...^` for `CMD17*` (always active) |

### 2.1 Framing rules and quirks

1. **8-byte command buffer (`0x20006064` / `0x20006070`):** Commands accumulate byte-by-byte until `'*'` (`0x2A`). Sending `> 7` non-`*` characters resets the buffer and prints `"Command too long, please re-send!\r\n"`.
2. **Never append `\r` or `\n`:** Trailing `\r\n` stays in the buffer and prefixes the next command. Send a bare `'*'` first after opening a port to flush CH340 power-up line noise (`b'\x88\x04\xffD\xfe'`).
3. **`v2.0.0` wired serial gate `[0x200005b4]` (`0x0801e116`, `0x0801c6ca`):** On `v2.0.0`, `debug_print_enable` (`0x200005b4`) resets to `0` at the end of `main` boot init (`0x0801e114`..`0x0801e118`), causing `huart2` (`flag = 0`) to ignore all non-`MOD` commands (`0x0801c6ae`..`0x0801c6ca`) until `MOD03*` or `MOD01*` arrives. Because this resets on every reboot, `pollVersion` and the flash sequencers in [sequencers.nim](../src/metrix/sequencers.nim) send `MOD03*` (`enableDebugMode`) both on connect and on each post-reboot poll iteration.
4. **USB-C baud transition from `v1.0.1` (`460800`) to `v2.0.0` (`115200`):** Live `v1.0.1` readers use `460800 8N1` over `huart2`. In `STM32_Application-v2.0.0-gen2.2-main.bin`, `SystemClock_Config` (`0x0802086c`) runs internal `HSI = 16 MHz` through `PLL M=1, N=8, R=2` (`SYSCLK = PCLK1 = PCLK2 = 64 MHz`), with `MX_USART1_UART_Init` (`0x0802199c`), `MX_USART2_UART_Init` (`0x08021a34`), and `MX_USART3_UART_Init` (`0x08021acc`) all initializing `BaudRate = 0x1c200` (`115,200` baud), matching `esp32_ble_ota-v1.0.6.bin` `uart_init` (`0x4200dc44`) on `UART_NUM_1`. `WebSerialTransport` ([transport_webserial.nim](../src/metrix/transport_webserial.nim)) probes `460800` then `115200` on initial connect, and `pollVersion` calls `cycleBaud()` on timeout to follow the baud switch across reboot.

### 2.2 Firmware version differences (`v1.0.1` hardware and `v2.0.0` image)

| Command | `v1.0.1` (`huart2`) | `v2.0.0` (`flag = 0` USB-C) | `v2.0.0` (`flag = 1` BLE) |
|---|---|---|---|
| `MOD03*` | `Unknown OTA request` | `Current Mode: debug. Mode switched successfully!` (`status == 4`, `[0x200005b4]=1`); or `Cannot switch mode now...` if `status != 4` | Silent on success (`status == 4`, logs only to `huart2`); `ACK03` if `status != 4` (`0x0801c63c`) |
| `CMD98*` | `Unknown OTA request` | `^^^^^Reader unlocked...` (`status 11` to `4`); returns only `Command received: CMD98` with no unlock reply in `status 6/7/8` | `ACK01` in `status 4/11`; silent (`b''`) in `status 6/7/8` |
| `CMD97*` | `Unknown OTA request` | `^^^^^Reader locked...` (`status 4` to `11`) | `ACK01` |
| `CMD17*` | `Unknown OTA request` | `^<SN>/<mcu>/<355>/<chip>/<assay>/<pn>^...\r\n` | `^...^...\r\n` + `ACK01` |
| `CMD10*` | 16-line key/value report + `Device meta data report done!` | Same 16-line key/value report | Same 16-line report + `ACK01` |
| `CMD01*`/`CMD02*`/`CMD03*` (erase prompt) | Verbose `Clean up ...` + `Please send ...` | Verbose `Clean up ...` + `Please send ...` | `ACK05` |
| Raw stream completion | `Received ...` + `... updated successfully!` (+ `Boot info ...` for `CMD03`) | Same verbose completion lines | `ACK01` (`ACK03` on flash error) |
| `CMD04*` | Resets (`__NVIC_SystemReset`); `v1.0.1` updates require physical power cycle per iOS app logs | Resets (`__NVIC_SystemReset`) | `ACK01` then resets |

> **Why `CMD98*` is optional for OTA, and why `CMD97*` blocks clinical tests (`0x0801c6de..0x0801c6fc`, `0x0801e1a0`):**
>
> In `v2.0.0`, OTA commands (`CMD01*`..`CMD04*`, `CMD10*`, `CMD17*`) run in `status = 4, 6, 7, 8, 11` without sending `CMD98*` first; they are only blocked when `_reader_status` is in `{1, 2, 3, 5}` (`BOOTING`, `SENSOR_LOADED`, `TESTING`, `BOOT_FAILED`).
>
> `CMD98*` only replies (`ACK01` / `Reader unlocked`) in `status = 4` (`READY`) or `status = 11` (`STATION_LOCKED`) and stays silent (`b''`) on BLE `huart6` in `status = 6, 7, 8` (for instance after a clinical test completes while a cartridge sits in the slot). `stm32FlashPhase` in [sequencers.nim](../src/metrix/sequencers.nim) treats `CMD98*` as best effort with a 1.5 s timeout and continues to `CMD01*`/`CMD02*`/`CMD03*` if `CMD98*` is silent.
>
> Leaving `_reader_status == 11` blocks starting any clinical cartridge test (`0x0801e1a0`), and `MOD03*`/`MOD00*` also fail with `"Cannot switch mode now"` or `ACK03` while `status == 11`. Unless cleared by `CMD98*` or a power cycle (reboot resets status to `4`), a re-locked reader ignores cartridge insertion, so `#chk-relock` defaults to unchecked in [index.html](../public/index.html).
>
> Because `switch_mode` (`0x0801c5f8..0x0801c66a`) emits no BLE reply on success and `ACK03` if `status != 4` (while BLE `flag = 1` bypasses `[0x200005b4]`), `sequencers.nim` calls `enableDebugMode` (`MOD03*`) only on wired serial transports (`transport.isSerial()`).

### 2.3 `_reader_status` state machine (`0x0801dfec`, `0x08011ecc`, `0x0801e160`)

| `_reader_status` | Meaning | Source addresses and transitions |
|---|---|---|
| `1` | `BOOTING` | Set at start of `bootInit` (`0x0801e00a`) |
| `2` | `TESTING` | Set when `loadSensorConfig` (`0x08012504`) + `loadAssayManager` (`0x08011870`) succeed (`0x0801e204`) |
| `3` | `SENSOR_LOADED` | Set after 3 debounce ticks reading non-zero sensor GPIO (`0x08011ecc` when `status == 4`, or `CMD98*` with cartridge inserted at `0x0801d0e0`) |
| `4` | `READY` (Idle) | Set on boot once cartridge slot reads `0` (`0x0801e10e`), after cartridge removal (`0x08011f84..0x08011fe8`), or on `CMD98*` (`0x0801d0d8`) |
| `5` | `BOOT_FAILED` | Hardware self-check `0x0801e418` failed (`0x0801e080`) |
| `6` | `TEST_FAILED` | Assay stage or result calling failed (`0x0801e744`, `0x0801eabe`) |
| `7` | `ERROR` | Booted with cartridge inserted (`0x0801e0f8`), unrecognized sensor GPIO (`0x0801e328`), or missing/corrupt Chip/Assay config (`0x0801e1e2`, `0x0801e1fc`); clears to `4` on cartridge removal |
| `8` | `TEST_FINISHED_SUCCESS` | Set at `0x0801e6ce`; waits at `0x0801e374` (`0x0801dfa8`) until cartridge removed (`8` to `4`) |
| `10` | `SENSOR_ERROR` | Sensor fault during debounce (`0x08011f76`) |
| `11` | `STATION_LOCKED` | Set by `CMD97*` (`0x0801d082`) or `MOD01*`; blocks test loop (`0x0801e1a0`) until `CMD98*` or reboot |

### 2.4 Binary streaming pacing and 256-byte boundary clamping

During `CMD01`/`CMD02`/`CMD03`, `dispatch_cmd` (`0x0801c698`) runs inside `HAL_UART_RxCpltCallback` (UART IRQ context) and calls `HAL_UART_Receive(huart, &b, 1, 0xFFFFFFFF)` (`0x08028484`), ignoring return codes and `USART_ISR_ORE` (overrun error). Every 256 bytes, the STM32 pauses UART polling to run `0x0801d7c8` (`FLASH_Program` for 32 x 64-bit doublewords, ~2.8 ms on STM32L4). Any write crossing a 256-byte boundary sends bytes `256+` while the CPU is stalled in flash programming, which can drop bytes via `USART_ISR_ORE` and leave the ISR hung waiting (`[updateStuck]`). On `v2.0.0`, USB-C `huart2` also runs at `115200` baud (~22.2 ms wire time per 256 B), so USB-C pacing needs at least `38 ms` per 256 B (`22 ms` over BLE).

`streamAbf1` in [sequencers.nim](../src/metrix/sequencers.nim) clamps every write slice to the next 256-byte boundary (`min(off + chunk, ((off div 256) + 1) * 256)`) and enforces a pause (`>= 10 ms` for normal pacing, `>= 14 ms` when `pace256Ms >= 30`) at every 256-byte boundary, preventing straddling even when dynamic MTU halving drops to non-divisors (`45`, `22`, `20`).

### 2.5 Update order and power-cycle requirement

Both the iOS app's static plan table (`0x0EE2F8..0x0EE408`) and `OSLOG` (`[0x0e0800]`, `[0x0e0940]`) enforce a fixed update order (matched in [ui.nim](../src/metrix/ui.nim)):
1. `CMD01*` (`STM32_Config_Chip`, `0x08078000`, 32 KB)
2. `CMD02*` (`STM32_Config_Assay`, `0x08070000`, 32 KB)
3. `CMD03*` (`STM32_Application`, `0x08040000`, 192 KB). In `v2.0.0`, `CMD03*` calls `0x0801d234` to write Page 31 (`0x0800F800 = 1`) before reporting `"Boot info updated successfully!"` / `ACK01`.
4. `CMD04*` sends `ACK01` (on `huart6`) and invokes `__NVIC_SystemReset()` (`0x0801d22c` -> `0x0801c44c`). When upgrading from `v1.0.1`, `OSLOG` `[0x0e0800]` / `[0x0e0940]` note a physical USB-C power cycle is needed to activate the staged image and re-sync the ESP32-S3 BLE bridge (whose `uTask` does not reset on an STM32 software reset).
5. ESP32 BLE OTA (`ABF5`/`ABF6`, skipped over USB-C).

## 3. ESP32-S3 BLE bridge (`esp32_ble_ota-v1.0.6.bin`) and quirks

### 3.1 GATT table (`0xABF0`)

| Char UUID | Direction and props | Notes |
|---|---|---|
| `0000abf1-0000-1000-8000-00805f9b34fb` | Client -> STM32 (`read`, `write-no-rsp`) | Forwards raw bytes to ESP32 `UART_NUM_1` (`GPIO17/18`, `115200 8N1`) |
| `0000abf2-0000-1000-8000-00805f9b34fb` | STM32/ESP -> Client (`read`, `notify`) | Large payloads use `## <N> <idx> <data>` fragmentation (`mtu - 7` per fragment) |
| `0000abf3-0000-1000-8000-00805f9b34fb` | Client -> ESP32 (`read`, `write-no-rsp`) | `BLE01*` -> notifies `"v1.0.6"` on `ABF2` |
| `0000abf4-0000-1000-8000-00805f9b34fb` | Unused (`read`, `notify`) | Present in GATT DB, never emitted |
| `00000000-0000-0000-0000-00000000abf5` | ESP32 OTA Ctrl (`read`, `write-no-rsp`) | Non-base 128-bit UUID; `0x00` = Begin, `0x03` = End + Reboot |
| `00000000-0000-0000-0000-00000000abf6` | ESP32 OTA Data (`read`, `write-no-rsp`) | Non-base 128-bit UUID; write length is truncated to `len & 0xFF` (`<= 255` B mandatory) |

### 3.2 BLE pairing passkey derivation

On boot, the STM32 (`0x0801c4c8`) sends `{"s":1}*` followed by `Reader - SN` over `huart6` (`UART_NUM_1` on ESP32):
- Advertised name: `"Metrix Reader " + sn[10..13]` (for example, `R000000B001234` becomes `Metrix Reader 1234`).
- Static BLE passkey: 6-digit integer formed from `sn[8..13]` (`SC + MITM + BOND`, `DisplayOnly`). For example, `R000000B001234` uses `001234`, and emulator serial `R211123B123456` advertises as `Metrix Reader 3456` with passkey `123456`.

### 3.3 Known defects and OTA timing in `esp32_ble_ota-v1.0.6.bin`

- `D1` (`0x4200daa8`): `ABF6` casts write length to `uint8_t` (`len & 0xFF`). Writes of `256` bytes or more corrupt the ESP32 OTA image. [sequencers.nim](../src/metrix/sequencers.nim) sends `128` B (`EspOtaChunk`) and asserts `<= 255` B.
- `D2` (`0x3fc99c20`): Advertising declares a 2-byte UUID (`0xABF0`) while Bluedroid reads 16 bytes, broadcasting a shifting 128-bit UUID in the primary adv packet (`uuids=[]` in CoreBluetooth). Clients must filter scans by name prefix `"Metrix Reader"`, not service UUID.
- `D7` (`0x4200d780`, `0x4200d9b3`): `esp_ota_begin` passes `OTA_WITH_SEQUENTIAL_WRITES` (`-2`), so the ESP32 erases each 4 KB SPI flash sector on demand when the first `ABF6` write enters that sector. Outrunning the flash erase or CoreBluetooth `Write-Without-Response` interval (~30 ms) drops packets cleanly without partial validation: `esp_ota_end()` fails over UART and `esp_restart()` rolls back to the healthy partition. Accordingly, `runEsp32Ota` pauses `25 ms` per 128 B chunk, `80 ms` after the first chunk of each 4 KB sector, and `2000 ms` before `ABF5 = 0x03`.
- Dropped `0x03` (`EspOtaEnd`) on `ABF5` (`OSLOG [0x0e0470]`): Because `ABF5` uses `Write-Without-Response`, `0x03` can drop if sent while `ABF6` buffers are still draining. `runEsp32Ota` waits up to `3 s` for disconnect and re-sends `0x03` up to 3 attempts.

### 3.4 Vendor iOS app (`metrix.ipa`) unencrypted sections and legacy `ESP v1.0.1` handling

FairPlay (`LC_ENCRYPTION_INFO_64`) encrypts file offsets `0x004000..0x0E0000` of `MetrixReaderFirmwareUpdater`, leaving `0x0E0000..0x119670` (`235,120` B) unencrypted:
- `__LINKEDIT` (`934` symbols): imports only `CryptoKit.SHA256` (for checking bundled `.bin` digests) and `CoreBluetooth`, with zero wire encryption, signing, HMAC, or network calls.
- `__DATA.__data` (`0x0EE2F8..0x0EE408`, `0x0EEF88..0x0EEFD8`): static 4-image update table (`STM32_Config_Chip`, `STM32_Config_Assay`, `STM32_Application`, `esp32_ble_ota`) and 5-command table (`CMD01*`, `CMD02*`, `CMD03*`, `CMD04*`, `CMD17*`).
- `__TEXT.__oslogstring` (`0x0E0000..0x0E0CA3`): contains a `"Rev B 老栈 / legacy stack (ESP v1.0.1)"` branch (`[0x0e02d0]..[0x0e0a70]`) with `CMD17*` round-based legacy detection, `BLE01*` withholding (because `ESP v1.0.1` drops BLE if sent `BLE01*`), and `ABF2` handling. In our web updater, if the first `CMD17*` round stalls on `ABF2` while `ABF5`/`ABF6` are present, Step 2 flags legacy Bluetooth firmware, skips `BLE01*`, and makes Step 3 update Bluetooth via `ABF5`/`ABF6` before sending STM32 commands.
- `faq-content.md` (unencrypted in IPA bundle): documents last-6-digit SN pairing (`[pairingCode]`), mid-update disconnects when unpaired or using stale bonds (`[keepsDisconnecting]`), and power-cycle recovery (`[updateStuck]`).

## 4. Failure assessment and recovery playbook

Because the STM32 isolates the bootloader, staging slot, active slot, and configuration slots across separate internal flash pages, most failed updates are recoverable without opening the enclosure. The Gen 2 housing also has a hardware reset pinhole next to the USB-C port: tapping it once while powered resets the reader and triggers immediate BLE advertising (`"Metrix Reader XXXX"`).

### Scenario A: Interrupted STM32 application update (`CMD03`)
- **What happens:** Cable unplugged or BLE drops before `196,608` bytes finish.
- **Why it is safe:** `CMD03` only erases and writes staging pages `128..223` (`0x08040000`..`0x0806FFFF`). Page 31 (`0x0800F800` boot flag) and pages `32..127` (`0x08010000` active app) stay untouched, so after ~4 seconds or a power cycle the reader boots the previous active application.
- **Recovery:** Power-cycle the reader, reconnect (USB-C recommended), and re-run `CMD03` -> `CMD04`.

### Scenario B: Complete-but-corrupt `CMD03` transfer
- **Risk level:** Low when pre-flight checks run; high if bypassed. The `v2.0.0` application sets `0x0800F800 = 1` from byte count (`196,608`) alone without hashing in application code; the `0x08000000` bootloader checks the `0x2A000`/`0x2FFFC` trailer before copying `0x08040000` to `0x08010000`.
- **Mitigation:** Always verify `CMD03` binaries with `validatePayload(pkStm32App, ...)` before flashing, and keep 256-byte boundary pacing active (`>= 10 ms` / `38 ms` for USB-C `115200`) to avoid UART `ORE` drops.

### Scenario C: Interrupted config update (`CMD01` / `CMD02`)
- **What happens:** Transfer stops mid-way or drops bytes, leaving `0x08070000` (`CMD02`) or `0x08078000` (`CMD01`) erased (`0xFF`). Because an erased slot lacks a `0x00` terminator, `CMD17*` / `CMD10*` overflows 64 `0xFF` bytes into the adjacent version string until re-flashed (which `sanitizeVersionField` in [protocol.nim](../src/metrix/protocol.nim) displays as `"Erased (needs update)"`).
- **Recovery (`0x0801dfec` / `0x0801e418` / `0x0801e1c6`):** Boot checks ADuCM355/sensor peripherals and EEPROM/QSPI metadata, and does not parse `0x08070000` or `0x08078000` until a physical test cartridge is inserted (`0x0801e1c6`). With the cartridge slot empty, the reader still boots to `_reader_status = 4`/`11`, initializes BLE (`{"s":1}*`), and accepts fresh `CMD01*` / `CMD02*` uploads over USB-C or working BLE. Note: on `ESP v1.0.1`, a long `0xFF`-filled `CMD17*` reply over BLE can stall/disconnect `ABF2`, in which case restoring Chip Config over USB-C recovers BLE `CMD17*` immediately.

### Scenario D: Failed ESP32 BLE update (`ABF5`/`ABF6`)
- **What happens:** Dropped packets during `ABF6` fail `esp_ota_end()` validation, or bad BLE config prevents connection.
- **Automatic rollback:** ESP-IDF OTA switches back to the previous working factory/OTA partition when image validation fails (`esp_ota_end`) or resets before `esp_ota_mark_app_valid_cancel_rollback()`.
- **Direct USB-C bypass:** Plugging in USB-C (`/dev/cu.usbserial-10`) routes CH340 straight to STM32 `USART2` (`huart2`), bypassing the ESP32-S3 completely so all STM32 updates (`CMD01`..`CMD04`, `CMD10`, `CMD17`) still work.

### Scenario E: STM32 status stuck at `5` ("Reader booting failed!")
- **What happens:** If hardware self-checks in `0x0801e418` (for example, ADuCM355 not answering on `huart3`) fail on boot, the STM32 sets `_reader_status = 5`.
- **Behavior (`0x0801c6de..0x0801c700`):** While `_reader_status == 5`, `huart6` returns `ACK02` (busy) and `huart2` prints the `^^^^^^^^^^...` diagnostic status string for every `CMD`/`MOD` command, blocking OTA commands.
- **Recovery:** Power-cycle the reader completely (unplug USB and remove power for 10 s) so the ADuCM355 and sensors reset. If a hardware sensor fault keeps status at `5`, only factory SWD/DFU on PCB `801-00009_RevA` bypasses application boot.

### Scenario F: Last-resort physical PCB recovery
If both application and bootloader stop enumerating:
1. Open the enclosure to access PCBA `801-00009_RevA`.
2. STM32L4 recovery: connect an ST-Link to the STM32 SWD header (`SWDIO`, `SWCLK`, `NRST`, `GND`) or assert `BOOT0` high during reset to enter the ST ROM DFU/UART bootloader (`AN2606`, USB DFU / `USART1` `0x08000000`). Read protection (`RDP` Level 1/2) may lock SWD readout; mass erase recovers the chip only if RDP Level 2 is not set.
3. ESP32-S3-WROOM-1 recovery: pull `GPIO0` low during reset to enter ESP32-S3 ROM download mode and re-flash `esp32_ble_ota-v1.0.6.bin` over `UART0` (`TXD0`/`RXD0`).

## 5. End-to-end emulated testing (no physical hardware touched)

Two automated test suites cover the full update lifecycle, post-flash version/checksum checks, clinical cartridge execution across all four shipped assay profiles (`1: COVID FLU`, `3: DEMO`, `6: COVID 510K`, `7: COVID`), and error/lock recovery without touching real hardware:

1. **Nim emulator E2E suite ([test_e2e_emulator.nim](../tests/test_e2e_emulator.nim)):** Drives the production Nim `runConfig`, `runApp`, and `runEsp32Ota` sequencers against [fake_device.nim](../src/metrix/fake_device.nim) (`bleMode` and `v101Mode` USB-C), checking `chipSlot`, `assaySlot`, `activeSlot`, cleared Page 31 `bootFlagPage31`, `CMD17*`/`CMD10*`/`BLE01*` version readbacks, `CMD97*`/`CMD98*` station-lock behavior, corrupt-config `status = 7` handling, and post-update clinical cartridge completion (`status 4 -> 3 -> 2 -> 8 -> 4`). Run with `nimble test`.
2. **ARM Cortex-M4F real-binary Unicorn harness ([e2e_unicorn_harness.py](../scripts/e2e_unicorn_harness.py)):** Loads `STM32_Application-v2.0.0-gen2.2-main.bin` into Unicorn Engine with erased flash slots, runs `CMD01*`/`CMD02*`/`CMD03*` flash programming (`0x0801d458`, `0x0801d2c4`, `0x0801d5ec`, `0x0801d234`, `0x0801d7c8`) and `CMD04*` reset across `flag=1` (BLE) and `flag=0` (USB-C), checks `0x2A000`/`0x2FFFC` SHA-256 and staging copy, cold-boots `0x0801dfec`, checks `MOD03*` `[0x200005b4]` gating, runs all four clinical profiles through `0x08011ecc` + `0x0801e160` + `0x0801e790` + `0x0801507c` + `0x0801f378` + `0x0801c32c`, checks PWM LED outputs and sensor faults, tests `CMD97*` (`ACK03` on `MOD03*` and blocked tests until `CMD98*`), and checks `status = 7 -> 4` recovery on invalid sensor slots. Run standalone via `uv run --with unicorn python3 scripts/e2e_unicorn_harness.py`, or via `nimble test` when local payloads are present.

## 6. Hardware 3-LED RGB PWM timer map (`0x0801A2C4` / `0x0801C32C`)

Although the firmware binary contains an unused WS2812B bit-bang helper (`0x0801A204`, `PA5`), the reader faceplate's three status LEDs are driven directly by hardware RGB PWM timer CCR registers (`0..1000` scale, with a `0.75` blue scale factor `0..750`) updated inside `LED_Update()` (`0x0801C32C` -> `0x0801C0EC` -> `0x0801A2C4`):

| LED position | Role | Red CCR | Green CCR | Blue CCR (`x0.75`) |
|---|---|---|---|---|
| LED 0 (Left) | IC / negative indicator | `0x40013434` | `0x40000838` | `0x40000834` |
| LED 1 (Center) | Standby / OTA pulse | `0x40015034` | `0x40000438` | `0x40000434` |
| LED 2 (Right) | Positive target callouts | `0x40012C3C` | `0x40012C38` | `0x40012C34` (`0x40000C34`) |

### PWM outputs by reader status and clinical bitmask
- `status = 2` (`TESTING`) / `3` (`SENSOR_LOADED`): 3-LED trailing white chase wave (`[v, v, 0.75*v]` across LEDs `0 -> 1 -> 2`; brighter during `status = 2`).
- `status = 4` (`STANDBY`): Center LED 1 steady dim white `[200, 200, 150]`; LED 0 and LED 2 off.
- `status = 6` (`TEST_FAILED`): LED 0 and LED 2 blink Red `[1000, 0, 0]` (`25/50` tick duty).
- `status = 7` (`ERROR`): LED 0 Red `[1000, 0, 0]` and LED 2 Magenta `[1000, 0, 750]` blink alternating on/off.
- `status = 9` (`OTA_UPDATING`): Center LED 1 blinks Magenta `[1000, 0, 750]`.
- `status = 11` (`STATION_LOCKED`): All 3 LEDs `[0, 0, 0]` (dark).
- `status = 8` (`TEST_FINISHED`), decoded via `_result_bitmask` (`0x2000607D`) and `ic_ch` (`0x20005C59`, normally `3`):
  - `0x08` (IC only, Negative): LED 0 Green `[0, 1000, 0]`
  - `0x09` (COVID+ and IC): LED 2 Red `[1000, 0, 0]`
  - `0x0A` (Flu A+ and IC): LED 2 Blue `[0, 0, 750]`
  - `0x0C` (Flu B+ and IC): LED 2 Orange `[1000, 500, 0]`
  - Multiple target bits set: LED 2 cycles active target colors every `25` ticks
  - `0x00` (Invalid / No IC): LED 0 and LED 2 Magenta `[1000, 0, 750]`

## 7. 3-zone thermal controller and ADuCM355 front-end

- **3-zone heaters (SRAM floats):**
  - Current temperatures: `0x20005B88` (Left), `0x20005B8C` (Right), `0x20005B90` (Top Lid)
  - Targets: `0x20005BA0` (Left target), `0x20005BA4` (Right target), `0x20005BA8` (Top target)
  - Thermal lock flag: `0x20005C22` (`!= 0` when zones reach target within stage tolerance)
- **ADuCM355 interface (`huart3`):**
  - `0x080110F8` (`send355ScanCmd`), `0x08011264` (`wait355ScanDone`), `0x080112EC` (`read355ScanData`), `0x080114F4` (`clear355RxBuf`).
  - Fluidic fill detection (`method = 2`): reads 13 samples per channel; threshold `>= 0.05 uA` confirms fluidic fill (`stage1-FF`).
  - Square-wave voltammetry (`method = 1`): sweeps `-500 mV` to `+100 mV` in `5 mV` steps (`121` float samples per channel per scan). Peak currents `> 140 uA` flag an out-of-range error (`_reader_status = 7`).

## 8. 4-stage assay engine (`0x0801E790`), peak finder (`0x0801507C`), and `callResults` (`0x0801F378`)

- **Standard 4-stage profile (`sid = 1, 6, 7`):**
  1. `stage1-FF` (fluidic fill detection)
  2. `stage2-preheat` (`57.5°C`)
  3. `stage3-prescan` (`57.5°C`)
  4. `stage4-main` (`67.5°C` chamber, up to `52` periodic SWV scans stored in `0x200018D0` currents / `0x200038D0` timestamps / `0x200058D0` scan counts).
- **1-stage DEMO profile (`sid = 3`, `bs3-2heater_1stage`):** Executes only `stage1-FF` (`ch_mask = 0x00`, 0 SWV scans); `callResults` (`0x0801F378`) then reports `"Ch 3 does not have enough measure data"` and ends in `_reader_status = 6`.
- **Result calling (`hyperCT4` / `Early Drop Analysis`):** `0x0801507C` extracts each 121-point SWV peak current (`Pc`), `0x0801F378` computes `PR`, `CT`, and `SD` across each enabled channel (`0..3`), writes `_result_bitmask` (`0x2000607D`), and sets `_reader_status = 8`.

## 9. Web updater Developer Mode and live emulator GUI

Open [public/index.html](../public/index.html) (served over localhost/HTTP after compiling `nim js -d:release -o:public/app.js src/main.nim`) and toggle Developer Mode. With Developer Mode off, only the 3-step Firmware wizard renders (no mode tabs). Turning Developer Mode on reveals Firmware and Emulator tabs across the top:

1. **Firmware tab (`#view-firmware`, real readers and emulator):** Includes the 3-step update wizard, terminal log (with privacy-scrubbed GitHub issue prefill and clipboard report), troubleshooting disclosure, and two developer panels:
   - Connected reader: read-only identity/version report (`CMD17*`, `CMD10*` fallback, `BLE01*` over Bluetooth when `CMD17*` succeeds cleanly). Re-read Info never writes flash or alters reader state.
   - Firmware slots: four individual slot inputs (auto-filled from the Step 1 `.ipa`), ESP32 BLE OTA toggle (on by default, skipped over USB-C), station-lock toggle (off by default), and Flash Selected Slots (all three STM32 slots required together).
2. **Emulator tab (`#view-emulator`, active in Developer Mode):** Connects to the local Unicorn ARM Cortex-M4F bridge (`uv run --with unicorn python3 scripts/e2e_unicorn_harness.py --serve --port 8676` on `http://127.0.0.1:8676`) and displays a 2D faceplate with live PWM-driven LEDs (`-`, status dot, `+`), animated cartridge insertion, BLE vs. USB wire mode toggle (`huart6`/`huart2`), `CMD98*`/`CMD97*` lock controls, live heater temperatures and flash slot usage, cartridge profile/preset runners, channel calling table, and live SWV/kinetics plots.

> Note: [fake_device.nim](../src/metrix/fake_device.nim) is used solely by the headless Nim unit/E2E test suites (`nimble test`).
