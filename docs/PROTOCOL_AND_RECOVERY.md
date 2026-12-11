# Metrix Reader Gen 2 — Protocol Architecture, Firmware Slots, and Recovery Reference

> **Note:** This document records informal interoperability observations and recovery notes for the Metrix Reader Gen 2. It is not an official or authoritative technical manual, may contain inaccuracies or become outdated with future hardware or firmware revisions, and is provided for informational reference only.

---

## 1. Multi-Processor Architecture & Firmware/Config Slots

The Metrix Reader Gen 2 contains **three microcontrollers** and **six distinct non-volatile storage regions**:

| Subsystem | Chip / ID | Role | Updateable via Web Updater? |
|---|---|---|---|
| **Main MCU** | **STM32L4** (ARM Cortex-M4F, 512 KB internal Flash, 2 KB pages) | State machine, UI/LEDs, heaters, USB-C UART (`huart2`), BLE bridge UART (`huart6`), sensor UART (`huart3`) | **Yes** (`CMD03`, `CMD02`, `CMD01`) |
| **BLE Bridge** | **ESP32-S3-WROOM-1** (`FCC: 2AC7Z-ESPS3WROOM1`) | BLE GATT SPP bridge (`0xABF0`..`0xABF6`) + self-OTA (`ABF5`/`ABF6`) | **Yes, over BLE only** (`ABF5`/`ABF6`) |
| **Sensor MCU** | **Analog Devices ADuCM355** (`355 Firmware Version: 2.2.0`) | Electrochemical sweep measurements over `USART3` (`huart3` at `115200 8N1`) | **No** (not exposed in field OTA) |
| **USB-C Bridge** | **WCH CH340** (`VID 0x1A86`, `PID 0x7523`) | Hardware USB-to-UART connected directly to STM32 `USART2` (`huart2`) | Hardware bridge IC (no firmware) |

### 1.1 STM32L4 512 KB Internal Flash Map (`0x08000000`–`0x0807FFFF`)

Every internal flash address below was verified by tracing flash erase/program call sites (`0x0801d234`, `0x0801d2c4`, `0x0801d458`, `0x0801d5ec`, `0x0801d7c8`) and `Reset_Handler` (`0x08021d50` at file offset `0x11d50`):

| Address Range | Pages (2 KB) | Size | Purpose & Owner | Write Trigger |
|---|---|---|---|---|
| `0x08000000`–`0x0800F7FF` | 0–30 | 62 KB | **Immutable STM32 Bootloader** | Factory SWD only (never erased by app) |
| `0x0800F800`–`0x0800FFFF` | 31 | 2 KB | **Boot-Request Flag** (`uint64_t = 1` at `0x0800F800`) | Written by `0x0801d234` only after `CMD03` receives all 196,608 B |
| `0x08010000`–`0x0803FFFF` | 32–127 | 192 KB | **Active Application Slot** (true link base `0x08010000`) | Bootloader copies from `0x08040000` on `CMD04*` reboot |
| `0x08040000`–`0x0806FFFF` | 128–223 | 192 KB | **Staging Application Slot** | `CMD03*` (`0x0801d5ec`, exact 196,608 B = 768 × 256 B) |
| `0x08070000`–`0x08077FFF` | 224–239 | 32 KB | **Assay Configuration Slot** | `CMD02*` (`0x0801d2c4`, exact 32,768 B = 128 × 256 B) |
| `0x08078000`–`0x0807FFFF` | 240–255 | 32 KB | **Chip Selection Configuration Slot** | `CMD01*` (`0x0801d458`, exact 32,768 B = 128 × 256 B) |

> **Verification proof of `0x08010000` link base:** In `STM32_Application-v2.0.0-gen2.2-main.bin`, `Reset_Handler` (`vec[1] = 0x08021d51`) resides at file offset `0x11d50` (`0x08021d50 - 0x11d50 = 0x08010000`), `SCB->VTOR = 0x08010000` at file offset `0x10e88`, and string literal pool pointers satisfy `VMA - file_offset == 0x08010000` (e.g., `"CMD01"` at file offset `0x2684c` is referenced as `0x0803684c`). The 192 KB active slot (`0x08010000`–`0x0803FFFF`) and 192 KB staging slot (`0x08040000`–`0x0806FFFF`) are contiguous across the 512 KB flash with zero overlap.

### 1.2 Storage Split: Internal Flash vs. I2C EEPROM vs. External 16 MB QSPI Flash

Empirical disassembly (`0x08011e34`, `0x080124b4`, `0x080183f8`–`0x0801885c`, `0x08016844`) shows **three distinct non-volatile metadata stores**:

1. **Internal Flash Config Slots (`Chip Config Version` & `Assay Manager Version`):**
   - `getChipConfigVersion` (`0x080124b4`) reads the NUL-terminated ASCII version string directly from internal flash at **`0x08078700`** (`0x08078000 + 0x0700`, holding `"v2.0.0-gen2.2"` in `STM32_Config_Chip`).
   - `getAssayManagerVersion` (`0x08011e34`) reads the NUL-terminated ASCII version string directly from internal flash at **`0x08070041`** (`0x08070000 + 0x0041`, right after `stage_cnt` at `0x08070040`, holding `"v2.0.0-gen2.2"` in `STM32_Config_Assay`).
   - These two version strings are **never** stored in I2C EEPROM; flashing `CMD01*` and `CMD02*` updates them immediately.
   - **Critical operational rule (`0x0801e1c6`):** At boot (`0x0801dfec`), `main` zeroes the config RAM structs (`0x08011e88`, `0x08011848`) and does **not** parse `0x08070000` or `0x08078000` until a physical test sensor/cartridge is inserted (`0x080120c8 != 0`), at which point `loadSensorConfig` (`0x08012504`) and `loadAssayManager` (`0x08011870`, which calls `__assert_func` if `stage_cnt == 0 || stage_cnt > 12`) execute. **Never leave a cartridge/sensor inserted during a firmware update.**

2. **I2C EEPROM (`0x080183f8` / `0x0801843c`, `"I2C write mem error!"`):**
   - `0x00`–`0x90`: Factory ID strings (`PCBA - SN`, `PCBA - LOT`, `PCBA - REF`, `Reader - SN`, `Reader - LOT`, `Reader - REF`, `Device Name`, `Manufacturer`, `FCC`).
   - `0xA8` (`16` B): `MCU Firmware Version` — automatically checked and overwritten with `"v2.0.0"` on first boot by `0x0801885c` (`"New MCU firmware version: v2.0.0"`).
   - `0xB8` (`16` B): `Firmware Part Number` (`CMD14*`, read by `0x08018704`).
   - `0xC8` (`16` B): `Reserved Two` (`CMD15*`, read by `0x08018732`).
   - `0xD8` (`16` B): `Reserved Three` (`CMD16*`, read by `0x08018760`).
   - `0xFC` (`4` B LE): Diagnostic test counter (`0x0801878e` / `0x080187d8`).
   - None of `CMD01`–`CMD04` overwrite EEPROM `0x00..0x90`, and diagnostic results/traces (`CMD05*` / `CMD06*` / `CMD08*` / `CMD12*`) live in **External 16 MB QSPI Flash (`QUADSPI @ 0xA0001000`)**.

### 1.3 STM32 Bootloader Integrity Trailer (`0x2A000` and `0x2FFFC`)

Although the STM32 application does not hash the incoming UART stream itself (counting only exact byte counts), `STM32_Application-v2.0.0-gen2.2-main.bin` carries a cryptographic trailer verified by the `0x08000000` bootloader:
- **Offset `0x2FFFC..0x30000` (4 B LE):** `0x0002A000` (length of hashed image body `L`).
- **Offset `L .. L + 32` (`0x2A000..0x2A020`, 32 B):** `SHA-256(image[0 : 0x2A000])` = `e232a0ffba9e12ec877b0b6b2fe7aba1cfdf631b4b13d20ec0bd9607660edea7`.
- **Offset `L + 32 .. L + 160` (`0x2A020..0x2A0A0`, 128 B):** High-entropy 128-byte (1024-bit) cryptographic signature block (`6f6ee348...0b15a044`), followed by `0x00` padding up to `0x2FFFC`.

**Custom-firmware implication:** Official vendor images pass because they carry this valid digest and 128-byte signature. If the immutable `0x08000000` bootloader validates that 128-byte signature (e.g., RSA-1024) in addition to the SHA-256 digest, custom/modified STM32 application builds flashed over `CMD03*` will be rejected by the bootloader without SWD key/bootloader replacement. Neither `STM32_Config_Assay` nor `STM32_Config_Chip` contains a hash or signature trailer.

Our pre-flight validator in [payloads.nim](../src/metrix/payloads.nim) verifies both the Cortex-M4F vector table and this `0x2A000`/`0x2FFFC` SHA-256 trailer before transmitting any bytes.

### 1.4 Config Slot Binary Layouts

- **Assay Config (`CMD02*`, `0x08070000`, `STM32_Config_Assay-v2.0.0-gen2.2-main.bin`):**
  Array of `0x800`-byte (2 KB) assay records (`bs1-2heater_4stage` at `0x0000`, `bs3-2heater_1stage` at `0x0800`, `bs6-2heater_4stage` at `0x1000`, `bs7-2heater_4stage` at `0x1800`). Offset `+0x40` holds stage count (`1..16`), and `+0x41` (`0x08070041`) holds `'v2.0.0-gen2.2'` reported as `Assay Manager Version`.
- **Chip Selection Config (`CMD01*`, `0x08078000`, `STM32_Config_Chip-v2.0.0-gen2.2-main.bin`):**
  Array of `0x400`-byte (1 KB) chip profiles (slot 0 at `0x0000` is all `0x00`; slots at `0x0400`, `0x0C00`, `0x1800`, `0x1C00` contain `COVID FLU`, `DEMO`, `COVID 510K`, `COVID`). Offset `0x0700` (`0x08078700`) holds `'v2.0.0-gen2.2'` reported as `Chip Config Version`.

### 1.5 Acquiring the Vendor `.ipa` & Extracting the Firmware Payloads

Apple FairPlay DRM inside the vendor iOS app (`com.aptitudemedical.metrix-reader-firmware-updater`) only encrypts the native Mach-O executable (`Payload/MetrixReaderFirmwareUpdater.app/MetrixReaderFirmwareUpdater`). The four firmware `.bin` payloads are plain, unencrypted assets bundled directly inside the standard ZIP container of the `.ipa`.

- **Download `.ipa` via `ipatool` (Windows, macOS, Linux — no iOS device required):**
  *(Note: Your Apple ID must have accepted Apple's store terms — if using a new Apple ID, sign in once in iTunes, Apple Music, or Apple TV on Windows or Mac first. If you have trouble authenticating, search the [`ipatool` GitHub issues](https://github.com/majd/ipatool/issues) for users facing similar issues and suggested solutions.)*
  ```bash
  brew install ipatool   # or download from https://github.com/majd/ipatool/releases
  ipatool auth login
  ipatool search "Metrix" --platform iphone
  ipatool download --purchase --platform iphone -b com.aptitudemedical.metrix-reader-firmware-updater -o metrix.ipa
  ```
- **Split the 4 firmware files out of the `.ipa`:**
  - Automated script (downloads or reads a local `.ipa` and validates exact byte counts):
    ```bash
    bash scripts/fetch_payloads.sh metrix.ipa
    ```
  - Direct `unzip`:
    ```bash
    mkdir -p payloads
    unzip -j metrix.ipa "Payload/MetrixReaderFirmwareUpdater.app/*.bin" -d payloads/
    ```
  - Manual GUI: rename `metrix.ipa` to `metrix.zip`, extract, open `Payload/MetrixReaderFirmwareUpdater.app` (on macOS Finder: right-click → **Show Package Contents**), and copy the four payloads below (ignoring the 23-byte `META-INF/com.apple.FixedZipMetadata.bin`).

| File inside `Payload/MetrixReaderFirmwareUpdater.app/` | Command / Flash Target | Size | Verified SHA-256 |
|---|---|---|---|
| `STM32_Application-v2.0.0-gen2.2-main.bin` | `CMD03` (`0x08040000` → `0x08010000`) | `196,608` B | `4ef0e7da9dd563a3fae3fe742efe7ecd04154b6bcd011974f53f9eba3f505b6d` |
| `STM32_Config_Assay-v2.0.0-gen2.2-main.bin` | `CMD02` (`0x08070000`) | `32,768` B | `bf381443e98de3892d982638b2bf7bb60bec59711d7a6bda3026e9a5b0e94cb9` |
| `STM32_Config_Chip-v2.0.0-gen2.2-main.bin` | `CMD01` (`0x08078000`) | `32,768` B | `4de69430d02e5a54921e7ea519e598b45cd09e7de2eb9c34997051879cea1187` |
| `esp32_ble_ota-v1.0.6.bin` | `ABF5`/`ABF6` (ESP32 OTA partition) | `796,592` B | `dd69c33c9cd4dd9116251e7df6cc5bbbf88a99af5861159bdd32901f6d30b9ba` |

---

## 2. Dual-UART Protocol (`huart2` USB-C vs. `huart6` BLE)

The STM32 command parser (`0x0801c698`, `flag` in `r1`) behaves differently depending on which UART delivered the command:

| Path | STM32 Peripheral | Observed Baud / Framing | TX Helper | Response Style |
|---|---|---|---|---|
| **USB-C (CH340)** | `USART2` (`huart2 @ 0x200064f4`) | `460800 8N1` on `v1.0.1`; `115200 8N1` on `v2.0.0` (`0x08021a40`, `SYSCLK=64MHz`) | `0x0801c34c` (`flag = 0`) | Verbose ASCII lines (`\r\n`), gated in `v2.0.0` by `[0x200005b4]` until `MOD03*`/`MOD01*` |
| **BLE Bridge (ESP32)** | `USART1` (`0x20006464 @ 0x40013800`, labeled `huart6` in earlier notes) | `115200 8N1` (`0x080219a8`, `GPIO17`/`GPIO18` on ESP32 `UART_NUM_1` `0x4200dc44`) | `0x0801c3a0` (`flag = 1`) | Compact tokens (`ACK01`..`ACK05`) + `^...^` for `CMD17*` (always active) |

### 2.1 Framing Rules & Quirks
1. **8-byte command buffer (`0x20006064` / `0x20006070`):** Commands accumulate byte-by-byte until `'*'` (`0x2A`). Sending `> 7` non-`*` characters resets the buffer and prints `"Command too long, please re-send!\r\n"`.
2. **Never append `\r` or `\n`:** Trailing `\r\n` stays in the buffer and prefixes the next command! Always send a bare `'*'` first after opening a serial port to flush any line noise (`b'\x88\x04\xffD\xfe'` observed on CH340 power-up).
3. **`v2.0.0` wired serial gate `[0x200005b4]` (`0x0801e116` & `0x0801c6ca`):** On `v2.0.0`, `debug_print_enable` (`0x200005b4`) is cleared to `0` at the end of `main` boot init (`0x0801e114`–`0x0801e118`), causing `huart2` (`flag = 0`) to silently ignore all non-`MOD` commands (`0x0801c6ae`–`0x0801c6ca`) until `MOD03*` or `MOD01*` is received. Because this reset happens on **every reboot**, `pollVersion` and `runApp`/`runConfig` ([sequencers.nim](../src/metrix/sequencers.nim)) send `MOD03*` (`enableDebugMode`) both initially and inside every post-reboot poll iteration before `CMD17*` / `CMD97*`.
4. **`v1.0.1` (`460800`) -> `v2.0.0` (`115200`) USB-C baud transition (`0x0802086c` / `0x08021a34`):** Empirically measured on live `v1.0.1` hardware over USB-C: `460800 8N1` yields clean ASCII while `115200` yields 6-byte misframed data. By contrast, disassembly of `STM32_Application-v2.0.0-gen2.2-main.bin` shows `SystemClock_Config` (`0x0802086c`) running internal `HSI = 16 MHz` through `PLL M=1, N=8, R=2` (`SYSCLK = PCLK1 = PCLK2 = 64 MHz`), with `MX_USART1_UART_Init` (`0x0802199c`), `MX_USART2_UART_Init` (`0x08021a34`), and `MX_USART3_UART_Init` (`0x08021acc`) all initializing `BaudRate = 0x1c200` (`115,200` baud) — matching `esp32_ble_ota-v1.0.6.bin` `uart_init` (`0x4200dc44`) on `UART_NUM_1` (`115,200` baud). Accordingly, `WebSerialTransport` ([transport_webserial.nim](../src/metrix/transport_webserial.nim)) probes `460800` then `115200` on initial connect, and `pollVersion` calls `cycleBaud()` on timeout so a USB-C upgrade from `v1.0.1` to `v2.0.0` automatically follows the baud switch across reboot.

### 2.2 Firmware Version Differences (`v1.0.1` Live Unit vs. `v2.0.0` IPA Binary)

| Command | `v1.0.1` Live Hardware (`huart2`) | `v2.0.0` (`flag = 0` USB-C) | `v2.0.0` (`flag = 1` BLE) |
|---|---|---|---|
| `MOD03*` | `Unknown OTA request` | `Current Mode: debug. Mode switched successfully!` (`status == 4`, `[0x200005b4]=1`); or `Cannot switch mode now...` if `status != 4` | Silent on success (`status == 4`, logs only to `huart2`); **`ACK03`** if `status != 4` (`0x0801c63c`) |
| `CMD98*` | `Unknown OTA request` | `^^^^^Reader unlocked...` (`status 11 -> 4`); returns only `Command received: CMD98` with no unlock reply in `status 6/7/8` | `ACK01` in `status 4/11`; **silent (`b''`) in `status 6/7/8`** |
| `CMD97*` | `Unknown OTA request` | `^^^^^Reader locked...` (`status 4 -> 11`) | `ACK01` |
| `CMD17*` | `Unknown OTA request` | `^<SN>/<mcu>/<355>/<chip>/<assay>/<pn>^...\r\n` | `^...^...\r\n` + `ACK01` |
| `CMD10*` | 16-line key/value report + `Device meta data report done!` | Same 16-line key/value report | Same 16-line report + `ACK01` |
| `CMD01*`/`CMD02*`/`CMD03*` (erase prompt) | Verbose `Clean up ...` + `Please send ...` | Verbose `Clean up ...` + `Please send ...` | `ACK05` |
| Raw stream completion | `Received ...` + `... updated successfully!` (+ `Boot info ...` for `CMD03`) | Same verbose completion lines | `ACK01` (`ACK03` on flash error) |
| `CMD04*` | Resets (`__NVIC_SystemReset`); `v1.0.1` updates require physical power cycle per iOS app logs | Resets (`__NVIC_SystemReset`) | `ACK01` then resets |

> **Why `CMD98*` is optional for OTA — and why `CMD97*` blocks clinical tests (`0x0801c6de..0x0801c6fc`, `0x0801e1a0`):**
> - In `v2.0.0`, OTA commands (`CMD01*`..`CMD04*`, `CMD10*`, `CMD17*`) succeed directly in `status = 4, 6, 7, 8, 11` without sending `CMD98*` first; they are only blocked when `_reader_status` is in `{1, 2, 3, 5}` (`BOOTING`, `SENSOR_LOADED`, `TESTING`, `BOOT_FAILED`).
> - By contrast, `CMD98*` only replies (`ACK01` / `Reader unlocked`) in `status = 4` (`READY`) or `status = 11` (`STATION_LOCKED`) and is completely silent (`b''`) on BLE `huart6` in `status = 6, 7, 8` (for example right after a clinical test completes before cartridge removal). Accordingly, `stm32FlashPhase` in [sequencers.nim](../src/metrix/sequencers.nim) treats `CMD98*` as best-effort with a 1.5 s cap and proceeds to `CMD01*`/`CMD02*`/`CMD03*` even if `CMD98*` is silent.
> - However, `_reader_status == 11` **blocks starting any clinical cartridge test** (`0x0801e1a0`, and `MOD03*`/`MOD00*` also fail with `"Cannot switch mode now"` / `ACK03` while `status == 11`). Unless cleared by `CMD98*` or a power-cycle (reboot resets status to `4`), a reader left re-locked via `CMD97*` appears dead to cartridge insertion. For bench/standalone workflows, `#chk-relock` defaults to unchecked in [index.html](../public/index.html).
> - Because `switch_mode` (`0x0801c5f8..0x0801c66a`) emits **no** BLE reply on success and `ACK03` if status `!= 4` (while BLE `flag = 1` bypasses `[0x200005b4]` anyway), `sequencers.nim` calls `enableDebugMode` (`MOD03*`) strictly on wired serial transports (`transport.isSerial()`).

### 2.2b `_reader_status` State Machine & Clinical Test Execution (`0x0801dfec`, `0x08011ecc`, `0x0801e160`)

| `_reader_status` | Meaning | Source Addresses & Transitions |
|---|---|---|
| `1` | `BOOTING` | Set at start of `bootInit` (`0x0801e00a`) |
| `2` | `TESTING` | Set when `loadSensorConfig` (`0x08012504`) + `loadAssayManager` (`0x08011870`) succeed (`0x0801e204`) |
| `3` | `SENSOR_LOADED` | Set after 3 debounce ticks reading non-zero sensor GPIO (`0x08011ecc` when `status == 4`, or `CMD98*` with cartridge inserted at `0x0801d0e0`) |
| `4` | `READY` (Idle) | Set on boot once cartridge slot reads `0` (`0x0801e10e`), after cartridge removal (`0x08011f84..0x08011fe8`), or on `CMD98*` (`0x0801d0d8`) |
| `5` | `BOOT_FAILED` | Hardware self-check `0x0801e418` failed (`0x0801e080`) |
| `6` | `TEST_FAILED` | Assay stage or result calling failed (`0x0801e744`, `0x0801eabe`) |
| `7` | `ERROR` | Booted with cartridge inserted (`0x0801e0f8`), unrecognized sensor GPIO (`0x0801e328`), or missing/corrupt Chip/Assay config (`0x0801e1e2`, `0x0801e1fc`); clears to `4` on cartridge removal |
| `8` | `TEST_FINISHED_SUCCESS` | Set at `0x0801e6ce`; waits at `0x0801e374` (`0x0801dfa8`) until cartridge removed (`8 -> 4`) |
| `10` | `SENSOR_ERROR` | Sensor fault during debounce (`0x08011f76`) |
| `11` | `STATION_LOCKED` | Set by `CMD97*` (`0x0801d082`) or `MOD01*`; blocks test loop (`0x0801e1a0`) until `CMD98*` or reboot |

### 2.3 Binary Streaming Pacing & 256-Byte Boundary Clamping

During `CMD01`/`CMD02`/`CMD03`, `dispatch_cmd` (`0x0801c698`) executes **inside `HAL_UART_RxCpltCallback` (UART IRQ context)** and calls `HAL_UART_Receive(huart, &b, 1, 0xFFFFFFFF)` (`0x08028484`), ignoring return codes and `USART_ISR_ORE` (overrun error). Every 256 bytes, the STM32 halts UART polling to execute `0x0801d7c8` (`FLASH_Program` for 32 × 64-bit doublewords ≈ 2.8 ms on STM32L4). Any write slice crossing a 256-byte boundary transmits byte `256+` while the CPU is stalled in internal flash programming, risking `USART_ISR_ORE` byte loss and leaving the ISR hung forever waiting for the missing byte (`[updateStuck]`).

Accordingly, `streamAbf1` in [sequencers.nim](../src/metrix/sequencers.nim) **always clamps every write slice to the next 256-byte boundary** (`min(off + chunk, ((off div 256) + 1) * 256)`) and enforces a `>= 10 ms` pause at every 256-byte boundary, preventing straddling even when dynamic MTU halving selects non-divisors (`45`, `22`, `20`).

### 2.4 Vendor Execution Order & Power-Cycle Requirement

Both the vendor iOS app's static plan table (`0x0EE2F8..0x0EE408`) and `OSLOG` (`[0x0e0800]`, `[0x0e0940]`) enforce a strict update order (matched in [ui.nim](../src/metrix/ui.nim)):
1. **`CMD01*`** (`STM32_Config_Chip`, `0x08078000`, 32 KB)
2. **`CMD02*`** (`STM32_Config_Assay`, `0x08070000`, 32 KB)
3. **`CMD03*`** (`STM32_Application`, `0x08040000`, 192 KB) — in `v2.0.0`, `CMD03*` itself calls `0x0801d234` to write Page 31 (`0x0800F800 = 1`) before reporting `"Boot info updated successfully!"` / `ACK01`.
4. **`CMD04*`** — sends `ACK01` (on `huart6`) and invokes `__NVIC_SystemReset()` (`0x0801d22c` -> `0x0801c44c`). When upgrading from `v1.0.1`, `OSLOG` `[0x0e0800]` / `[0x0e0940]` confirm a **physical USB-C power cycle** is required to activate the staged `v2.0.0` image and cleanly synchronize the ESP32-S3 BLE bridge (whose `uTask` does not reset on an STM32 software reset).
5. **ESP32 BLE OTA** (`ABF5`/`ABF6` → `esp32_ble_ota-v1.0.6.bin`).

---

## 3. ESP32-S3 BLE Bridge (`esp32_ble_ota-v1.0.6.bin`) & Quirks

### 3.1 GATT Table (`0xABF0`)

| Char UUID | Direction & Props | Notes |
|---|---|---|
| `0000abf1-0000-1000-8000-00805f9b34fb` | Client -> STM32 (`read`, `write-no-rsp`) | Forwards raw bytes to ESP32 `UART_NUM_1` (`GPIO17/18`, `115200 8N1`) |
| `0000abf2-0000-1000-8000-00805f9b34fb` | STM32/ESP -> Client (`read`, `notify`) | Large payloads use `## <N> <idx> <data>` fragmentation (`mtu - 7` per fragment) |
| `0000abf3-0000-1000-8000-00805f9b34fb` | Client -> ESP32 (`read`, `write-no-rsp`) | `BLE01*` -> notifies `"v1.0.6"` on `ABF2` |
| `0000abf4-0000-1000-8000-00805f9b34fb` | Unused (`read`, `notify`) | Present in GATT DB, never emitted |
| `00000000-0000-0000-0000-00000000abf5` | ESP32 OTA Ctrl (`read`, `write-no-rsp`) | Non-base 128-bit UUID! `0x00` = Begin, `0x03` = End + Reboot |
| `00000000-0000-0000-0000-00000000abf6` | ESP32 OTA Data (`read`, `write-no-rsp`) | Non-base 128-bit UUID! Write length is truncated to **`len & 0xFF`** (`<= 255` B mandatory) |

### 3.2 BLE Pairing Passkey Derivation
On boot, the STM32 (`0x0801c4c8`) sends `{"s":1}*` followed by the `Reader - SN` string over `huart6` (`UART_NUM_1` on ESP32):
- **Advertised Name:** `"Metrix Reader " + sn[10..13]` (e.g., `R000000B001234` → **`Metrix Reader 1234`**).
- **Static BLE Passkey:** 6-digit integer formed from `sn[8..13]` (`SC + MITM + BOND`, `DisplayOnly`):
  - Example: `R000000B001234` → chars `8..13` = **`001234`**.
  - Emulator: `R211123B123456` → name **`Metrix Reader 3456`**, passkey **`123456`**.

### 3.3 Known Defects in `esp32_ble_ota-v1.0.6.bin`
- **`D1` (`0x4200daa8`):** `ABF6` write length cast to `uint8_t` (`len & 0xFF`). Writes `>= 256` bytes silently corrupt the ESP32 OTA image. Our updater uses `128` B (`EspOtaChunk`) and asserts `<= 255` B.
- **`D2` (`0x3fc99c20`):** Advertising packet declares a 2-byte UUID (`0xABF0`) while Bluedroid reads 16 bytes, broadcasting a shifting 128-bit UUID in the primary adv packet (`uuids=[]` in CoreBluetooth for primary service). Scan-filter by name prefix `"Metrix Reader"`, not service UUID.
- **`D7` (`0x4200d780`):** On `ABF5 = 0x03`, `esp_ota_end()` validation failures are logged only over UART and the ESP32 still calls `esp_restart()`, returning to the previous healthy OTA slot if rollback is enabled.
- **Dropped `0x03` (`EspOtaEnd`) on `ABF5` (`OSLOG [0x0e0470]`):** Because `ABF5` uses `Write-Without-Response`, writing `0x03` immediately after streaming `ABF6` can drop the control byte. Following the vendor iOS app (`[0x0e0470]` + `3.0`s timer at `0x0f0b88`), [sequencers.nim](../src/metrix/sequencers.nim) waits 3 s for disconnect after `0x03` and re-sends `0x03` up to 3 attempts.

### 3.4 Vendor iOS App (`metrix.ipa`) Mach-O & Legacy Stack (`Rev B 老栈`) Findings

Although FairPlay (`LC_ENCRYPTION_INFO_64`) encrypts file offsets `0x004000..0x0E0000` of `MetrixReaderFirmwareUpdater`, offsets `0x0E0000..0x119670` (`235,120` B) are unencrypted:
- **`__LINKEDIT` symbols (`934` total):** Imports only `CryptoKit.SHA256` (to check bundled `.bin` digests) and `CoreBluetooth` — **zero** wire encryption, signing, HMAC, or network calls.
- **`__DATA.__data` (`0x0EE2F8..0x0EE408`, `0x0EEF88..0x0EEFD8`):** Static 4-image update table (`STM32_Config_Chip`, `STM32_Config_Assay`, `STM32_Application`, `esp32_ble_ota`) and 5-command table (`CMD01*`, `CMD02*`, `CMD03*`, `CMD04*`, `CMD17*`).
- **`__TEXT.__oslogstring` (`0x0E0000..0x0E0CA3`):** Exposes a dedicated `"Rev B 老栈 / legacy stack (ESP v1.0.1)"` branch (`[0x0e02d0]..[0x0e0a70]`): sequence-numbered `ABF1` `Write-Without-Response` (`带序号传输`), `CMD17*` round-based `ESP v1.0.1` detection with `"uplink parity"`, `BLE01*` withholding, and disabling `ABF2` notifications for the session.
- **`faq-content.md` (unencrypted in IPA bundle):** Confirms last-6-digit SN pairing (`[pairingCode]`), mid-update disconnection when unpaired or using stale bonds (`[keepsDisconnecting]`), and power-cycle recovery (`[updateStuck]`).
- **Zero-risk capture procedure (no jailbreak needed):** With the real reader unplugged, run our ESP32-S3 emulator in `v1.0.1` mode (`CMD17*` -> `"Unknown OTA request"`) and let the official iOS app connect over BLE; the iOS app will log and transmit its exact plaintext `Rev B` BLE packets to the emulator serial console. All `ESP v1.0.1` BLE bridge quirks are also completely bypassed when updating STM32 images directly over **USB-C (`huart2`)**.

---

## 4. Failure Assessment & Recovery Playbook

Because the STM32 separates **bootloader**, **staging slot**, **active slot**, and **configuration slots** across isolated internal Flash pages, nearly all field failure scenarios are recoverable without opening the enclosure. The Gen 2 housing also exposes a **hardware reset pinhole directly adjacent to the USB-C port**: tapping it once while powered resets the reader and triggers immediate BLE advertising (`"Metrix Reader XXXX"`).

### Scenario A: Interrupted STM32 Application Update (`CMD03`)
- **What happens:** Cable unplugged or BLE drops before `196,608` bytes finish.
- **Why it is safe:** `CMD03` only erases and writes staging pages `128..223` (`0x08040000`–`0x0806FFFF`). Page 31 (`0x0800F800` boot flag) and pages `32..127` (`0x08010000` active app) are untouched. After ~4 seconds or power-cycle, the reader boots into the previous active application.
- **Recovery:** Power-cycle the reader, reconnect (USB-C recommended for speed/reliability), and re-run `CMD03` -> `CMD04`.

### Scenario B: Complete-but-Corrupt `CMD03` Transfer
- **Risk level:** **Low if pre-flight checks pass; High if bypassed.** The `v2.0.0` application sets `0x0800F800 = 1` on byte count (`196,608`) alone without hashing in application code; the `0x08000000` bootloader verifies the `0x2A000`/`0x2FFFC` SHA-256 + 128 B signature before copying `0x08040000` → `0x08010000` (though bootloader fallback behavior on an invalid staged image has not been executed).
- **Mitigation:** Never flash a `CMD03` binary unless `validatePayload(pkStm32App, ...)` confirms both the `0x2A000` SHA-256 trailer and Cortex-M4F vector table, and keep 256-byte boundary pacing active (`>= 10 ms`) to prevent UART `ORE` drops.

### Scenario C: Interrupted Config Update (`CMD01` / `CMD02`)
- **What happens:** Transfer stops mid-way, leaving `0x08070000` (`CMD02`) or `0x08078000` (`CMD01`) partially erased.
- **Recovery (verified in `0x0801dfec` / `0x0801e418` / `0x0801e1c6`):** Boot validation (`0x0801e418`) checks ADuCM355/sensor peripherals and I2C EEPROM/QSPI metadata—it does **not** parse `0x08070000` or `0x08078000` unless a physical test cartridge is inserted (`0x0801e1c6`, where `stage_cnt == 0 || stage_cnt > 12` hits `__assert_func`). With the cartridge slot empty, the reader boots cleanly to `_reader_status = 4`/`11`, initializes ESP32 BLE (`{"s":1}*`), and accepts fresh `CMD01*` / `CMD02*` uploads over either BLE or USB-C.

### Scenario D: Failed or Unresponsive ESP32 BLE Update (`ABF5`/`ABF6`)
- **What happens:** Bad `esp32_ble_ota` flash or corrupt BLE configuration prevents Bluetooth connection.
- **Recovery Path 1 (Automatic Partition Fallback):** ESP-IDF OTA switches back to the previous working factory/OTA partition if the new image fails image validation (`esp_ota_end`) or resets before `esp_ota_mark_app_valid_cancel_rollback()`.
- **Recovery Path 2 (Direct USB-C Bypass):** Plug the reader into USB-C (`/dev/cu.usbserial-10`). The onboard CH340 wires directly to STM32 `USART2` (`huart2`), completely bypassing the ESP32-S3, so all STM32 recovery and updates (`CMD01`–`CMD04`, `CMD10`, `CMD17`) remain operational even with an unbootable ESP32.

### Scenario E: STM32 Status Stuck at `5` ("Reader booting failed!")
- **What happens:** If hardware self-checks in `0x0801e418` (e.g., ADuCM355 not responding on `huart3`) fail during boot, the STM32 sets `_reader_status = 5`.
- **Observed behavior (`0x0801c6de`..`0x0801c700`):** While `_reader_status == 5`, `huart6` returns `ACK02` (busy) and `huart2` prints the `^^^^^^^^^^...` diagnostic status string for every `CMD`/`MOD` command, blocking OTA commands.
- **Recovery:** Power-cycle the reader completely (unplug USB and remove battery/power for 10s) so the ADuCM355 and sensors reset cleanly. If a hardware sensor fault keeps status at `5`, only factory SWD/DFU on PCB `801-00009_RevA` can bypass application boot.

### Scenario F: Last-Resort Physical PCB Recovery (Unresponsive Bootloader/App)
If both application and bootloader fail to enumerate:
1. Open the enclosure to access PCBA **`801-00009_RevA`**.
2. **STM32L4 Recovery:** Connect an ST-Link to the STM32 **SWD** header (`SWDIO`, `SWCLK`, `NRST`, `GND`) or assert `BOOT0` high during reset to enter the immutable ST ROM DFU/UART bootloader (`AN2606`, USB DFU / `USART1` `0x08000000`). Note: read protection (`RDP` Level 1/2) may lock SWD readout; mass erase recovers the chip only if RDP Level 2 is not set.
3. **ESP32-S3-WROOM-1 Recovery:** Pull `GPIO0` low during reset to enter the ESP32-S3 ROM download mode and re-flash `esp32_ble_ota-v1.0.6.bin` over `UART0` (`TXD0`/`RXD0`).

---

## 5. End-to-End Emulated Verification (No Physical Hardware Touched)

Two complementary automated E2E suites verify the full update lifecycle, post-flash version/checksum verification, clinical cartridge test execution across all four shipped assay profiles (`1: COVID FLU`, `3: DEMO`, `6: COVID 510K`, `7: COVID`), and error/lock recovery without touching real hardware:

1. **Nim Emulator E2E Suite ([test_e2e_emulator.nim](../tests/test_e2e_emulator.nim)):** Drives the production Nim `runConfig`, `runApp`, and `runEsp32Ota` sequencers against [fake_device.nim](../src/metrix/fake_device.nim) (`bleMode` and `v101Mode` USB-C), verifying byte-for-byte `chipSlot`, `assaySlot`, `activeSlot`, cleared Page 31 `bootFlagPage31`, `CMD17*`/`CMD10*`/`BLE01*` version readbacks, `CMD97*`/`CMD98*` station-lock behavior, corrupt-config `status = 7` handling, and post-update clinical cartridge completion (`status 4 -> 3 -> 2 -> 8 -> 4`). Run via `nimble test`.
2. **ARM Cortex-M4F Real-Binary Unicorn Harness ([e2e_unicorn_harness.py](../scripts/e2e_unicorn_harness.py)):** Loads the actual `STM32_Application-v2.0.0-gen2.2-main.bin` binary into Unicorn Engine with erased flash slots, executes real `CMD01*`/`CMD02*`/`CMD03*` flash programming (`0x0801d458`, `0x0801d2c4`, `0x0801d5ec`, `0x0801d234`, `0x0801d7c8`) and `CMD04*` reset across both `flag=1` (BLE) and `flag=0` (USB-C), verifies `0x2A000`/`0x2FFFC` SHA-256 + staging copy, cold-boots `0x0801dfec`, verifies `MOD03*` `[0x200005b4]` gating, runs all four clinical profiles un-stubbed through `0x08011ecc` + `0x0801e160` + `0x0801e790` + `0x0801507c` + `0x0801f378` + `0x0801c32c`, checks all PWM LED outcomes and sensor faults, tests `CMD97*` (`ACK03` on `MOD03*` + blocked test until `CMD98*`), and checks `status = 7 -> 4` recovery on invalid sensor slots. Runs standalone via `uv run --with unicorn python3 scripts/e2e_unicorn_harness.py` and automatically inside `nimble test` when local payloads are present.

---

## 6. Hardware 3-LED RGB PWM Timer Map (`0x0801A2C4` / `0x0801C32C`)

Although the firmware binary includes an unused WS2812B bit-bang helper (`0x0801A204`, `PA5`), the reader faceplate's active status display is driven by **three hardware RGB PWM LEDs** updated by `LED_Update()` (`0x0801C32C` → `0x0801C0EC` → `0x0801A2C4`) using STM32 timer CCR registers (`0..1000` scale, with a `0.75` blue multiplier `0..750`):

| LED Position | Role | Red CCR | Green CCR | Blue CCR (`×0.75`) |
| --- | --- | --- | --- | --- |
| **LED 0 (Left)** | IC / Negative indicator | `0x40013434` | `0x40000838` | `0x40000834` |
| **LED 1 (Center)** | Standby / OTA pulse | `0x40015034` | `0x40000438` | `0x40000434` |
| **LED 2 (Right)** | Positive target callouts | `0x40012C3C` | `0x40012C38` | `0x40012C34` (`0x40000C34`) |

### Verified PWM Outputs by Reader Status & Clinical Bitmask (Unicorn Measured)
- **`status = 2` (`TESTING`) / `3` (`SENSOR_LOADED`):** 3-LED trailing white chase wave (`[v, v, 0.75*v]` across LEDs `0 → 1 → 2`; brighter during `status = 2`).
- **`status = 4` (`STANDBY`):** Center LED 1 steady dim white `[200, 200, 150]`; LED 0 & LED 2 off.
- **`status = 6` (`TEST_FAILED`):** LED 0 & LED 2 blink Red `[1000, 0, 0]` (`25/50` tick duty).
- **`status = 7` (`ERROR`):** LED 0 Red `[1000, 0, 0]` + LED 2 Magenta `[1000, 0, 750]` blink alternating on/off.
- **`status = 9` (`OTA_UPDATING`):** Center LED 1 blinks Magenta `[1000, 0, 750]`.
- **`status = 11` (`STATION_LOCKED`):** All 3 LEDs `[0, 0, 0]` (dark).
- **`status = 8` (`TEST_FINISHED`), decoded via `_result_bitmask` (`0x2000607D`) & `ic_ch` (`0x20005C59`, normally `3`):**
  - `0x08` (IC only, Negative) → LED 0 Green `[0, 1000, 0]`
  - `0x09` (COVID+ + IC) → LED 2 Red `[1000, 0, 0]`
  - `0x0A` (Flu A+ + IC) → LED 2 Blue `[0, 0, 750]`
  - `0x0C` (Flu B+ + IC) → LED 2 Orange `[1000, 500, 0]`
  - Multiple target bits set → LED 2 cycles active target colors every `25` ticks
  - `0x00` (Invalid / No IC) → LED 0 & LED 2 Magenta `[1000, 0, 750]`

---

## 7. 3-Zone Thermal Controller & ADuCM355 Electrochemical Front-End

- **3-Zone Heaters (SRAM floats):**
  - Current temps: `0x20005B88` (Left), `0x20005B8C` (Right), `0x20005B90` (Top Lid)
  - Targets: `0x20005BA0` (Left target), `0x20005BA4` (Right target), `0x20005BA8` (Top target)
  - Thermal lock flag: `0x20005C22` (`!= 0` when zones reach target within stage tolerance)
- **ADuCM355 Interface (`huart3`):**
  - `0x080110F8` (`send355ScanCmd`), `0x08011264` (`wait355ScanDone`), `0x080112EC` (`read355ScanData`), `0x080114F4` (`clear355RxBuf`).
  - **Fluidic Fill Detection (`method = 2`):** Reads 13 samples per channel; threshold `>= 0.05 uA` confirms fluidic fill (`stage1-FF`).
  - **Square-Wave Voltammetry (`method = 1`):** Sweeps `-500 mV` to `+100 mV` in `5 mV` steps (`121` float samples per channel per scan). Peak currents `> 140 uA` flag out-of-range error (`_reader_status = 7`).

---

## 8. 4-Stage Assay Engine (`0x0801E790`), Peak Finder (`0x0801507C`), & `callResults` (`0x0801F378`)

- **Standard 4-Stage Profile (`sid = 1, 6, 7`):**
  1. `stage1-FF` (Fluidic Fill Detection)
  2. `stage2-preheat` (`57.5°C`)
  3. `stage3-prescan` (`57.5°C`)
  4. `stage4-main` (`67.5°C` chamber, up to `52` periodic SWV scans stored in `0x200018D0` currents / `0x200038D0` timestamps / `0x200058D0` scan counts).
- **1-Stage DEMO Profile (`sid = 3`, `bs3-2heater_1stage`):** Executes only `stage1-FF` (`ch_mask = 0x00`, 0 SWV scans); real `callResults` (`0x0801F378`) subsequently reports `"Ch 3 does not have enough measure data"` and finishes in `_reader_status = 6`.
- **Result Calling (`hyperCT4` / `Early Drop Analysis`):** `0x0801507C` extracts each 121-point SWV peak current (`Pc`), `0x0801F378` computes `PR`, `CT`, and `SD` across each enabled channel (`0..3`), writes `_result_bitmask` (`0x2000607D`), and sets `_reader_status = 8`.

---

## 9. Web Updater Developer Mode & Live Emulator GUI

Open [public/index.html](../public/index.html) (served over localhost/HTTP after compiling `nim js -d:release -o:public/app.js src/main.nim`) and toggle **Developer Mode**. With Developer Mode off, only the clean 3-step Firmware wizard is shown (no mode tabs). Whenever Developer Mode is on, top-level **Firmware** and **Emulator** tabs appear to switch between the full-width views:

1. **Firmware tab (`#view-firmware`, works with real readers and the emulator):**
   - Contains the 3-step update wizard, **Serial & Protocol Terminal Output**, and **Troubleshooting & Recovery**, plus the developer-only cards below it:
   - **Connected Reader** — read-only identity/version report (`CMD17*`, falling back to `CMD10*`; `BLE01*` for ESP32 over Bluetooth). **Re-read Info** never writes flash or changes reader state.
   - **Firmware Slots** — the four slot inputs (pre-filled and verified from the Step 1 `.ipa`), ESP32 BLE OTA toggle (default on, matching the iOS app; auto-skipped over USB-C), station-lock toggle (default off, matching the iOS app), and **Flash Selected Slots** (all three STM32 slots are required together).
2. **Emulator tab (`#view-emulator`, shown in Developer Mode; controls enable when connected to **Connect Emulator**; never talks to a real reader):**
   - Two-column full-page workspace with **Reader Simulation**, **Emulator Controls**, and **Live Telemetry** on the left, and **Run Tests** on the right:
   - **Reader Simulation** — 2D reader housing with the three PWM-driven LEDs (`−` / `●` / `+`) and an animated cartridge that seats/ejects with the emulated sensor GPIO state.
   - **Emulator Controls** — BLE vs. USB wire mode (`huart6` / `huart2`), `CMD98*` / `CMD97*`, cold reset.
   - **Live Telemetry** — heater temperatures/targets and flash slot layout read from emulator SRAM/flash.
   - **Run Tests** — cartridge profile, result presets, sensor-fault injection, channel calling table, and live SWV/kinetics plots.

The emulator backend is the real `STM32_Application-v2.0.0-gen2.2-main.bin` running in Unicorn: start it with `uv run --with unicorn python3 scripts/e2e_unicorn_harness.py --serve --port 8676` (`transport_unicorn.nim` → `/api/state`, `/api/cmd`, `/api/cartridge`, `/api/reset`). STM32 UART output (`huart2` / `huart6`) from every command and cartridge run streams into **Serial & Protocol Terminal Output**.

> [!NOTE]
> The in-browser `FakeDevice` mock has been removed from the web UI. [fake_device.nim](../src/metrix/fake_device.nim) remains only as a fast protocol double for the Nim unit/E2E test suites (`nimble test`).
