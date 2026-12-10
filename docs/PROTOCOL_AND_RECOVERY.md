# Metrix Reader Gen 2 — Protocol Architecture, Firmware Slots, and Recovery Reference

> This document records empirical findings obtained from static disassembly + Unicorn ARM Cortex-M4F emulation of `STM32_Application-v2.0.0-gen2.2-main.bin`, static RE of `esp32_ble_ota-v1.0.6.bin`, and read-only serial/BLE observation of a live unit (`Reader SN: R211123B001425`, PCBA `801-00009_RevA`, MCU `v1.0.1`).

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

> **Important correction over early notes:** Static tools initially guessed `0x08020000` as the link base because `0x08010000` contains no code in the `v2.0.0` binary's first bytes—Wait: `Reset_Handler` (`vec[1] = 0x08021d51`) lies at file offset `0x11d50`, proving `0x08021d50 - 0x11d50 = 0x08010000`, and `_sidata = 0x080391a8` lies at file offset `0x291a8`. There is zero overlap between the active app (`0x08010000`–`0x0803FFFF`) and the staging slot (`0x08040000`–`0x0806FFFF`).

### 1.2 External 16 MB QSPI Flash (`QUADSPI @ 0xA0001000`)

The external QSPI chip holds:
- **Factory metadata (`CMD10*` / `CMD07*` / `CMD11*` / `CMD14*`):** `PCBA - SN`, `PCBA - LOT`, `PCBA - REF`, `Reader - SN`, `Reader - LOT`, `Reader - REF`, `Device Name`, `Manufacturer`, `FCC`, `Firmware Part Number`, and reserved slots. It is NOT overwritten by `CMD01`–`CMD04`.
- **Saved diagnostic test results (`CMD05*` / `CMD06*` / `CMD08*`).**

### 1.3 STM32 Bootloader Integrity Trailer (`0x2A000` and `0x2FFFC`)

Although the STM32 application does not hash the incoming UART stream itself (counting only exact byte counts), `STM32_Application-v2.0.0-gen2.2-main.bin` carries a cryptographic trailer verified by the `0x08000000` bootloader:
- **Offset `0x2FFFC..0x30000` (4 B LE):** `0x0002A000` (length of hashed image body `L`).
- **Offset `L .. L + 32` (`0x2A000..0x2A020`, 32 B):** `SHA-256(image[0 : 0x2A000])` = `e232a0ffba9e12ec877b0b6b2fe7aba1cfdf631b4b13d20ec0bd9607660edea7`.
- **Offset `L + 32 .. L + 160` (`0x2A020..0x2A0A0`, 128 B):** 128-byte signature block.

Our pre-flight validator in [payloads.nim](file:///Users/eek/Development/metrix-firmware-updater/src/metrix/payloads.nim) verifies both the Cortex-M4F vector table and this `0x2A000`/`0x2FFFC` SHA-256 trailer before transmitting any bytes.

### 1.4 Config Slot Binary Layouts

- **Assay Config (`CMD02*`, `0x08070000`, `STM32_Config_Assay-v2.0.0-gen2.2-main.bin`):**
  Array of `0x800`-byte (2 KB) assay records (`bs1-2heater_4stage` at `0x0000`, `bs3-2heater_1stage` at `0x0800`, `bs6-2heater_4stage` at `0x1000`, `bs7-2heater_4stage` at `0x1800`). Offset `+0x40` holds stage count (`1..16`), and `+0x41` (`0x08070041`) holds `'v2.0.0-gen2.2'` reported as `Assay Manager Version`.
- **Chip Selection Config (`CMD01*`, `0x08078000`, `STM32_Config_Chip-v2.0.0-gen2.2-main.bin`):**
  Array of `0x400`-byte (1 KB) chip profiles (slot 0 at `0x0000` is all `0x00`; slots at `0x0400`, `0x0C00`, `0x1800`, `0x1C00` contain `COVID FLU`, `DEMO`, `COVID 510K`, `COVID`). Offset `0x0700` (`0x08078700`) holds `'v2.0.0-gen2.2'` reported as `Chip Config Version`.

---

## 2. Dual-UART Protocol (`huart2` USB-C vs. `huart6` BLE)

The STM32 command parser (`0x0801c698`, `flag` in `r1`) behaves differently depending on which UART delivered the command:

| Path | STM32 Peripheral | Observed Baud / Framing | TX Helper | Response Style |
|---|---|---|---|---|
| **USB-C (CH340)** | `USART2` (`huart2 @ 0x200064f4`) | **`460800 8N1`** on live hardware (`115200` nominal in `0x08021a34`) | `0x0801c34c` (`flag = 0`) | Verbose ASCII lines (`\r\n`), gated in `v2.0.0` by `[0x200005b4]` until `MOD03*`/`MOD01*` |
| **BLE Bridge (ESP32)** | `USART6` (`huart6 @ 0x20006464`) | `115200 8N1` (`GPIO17`/`GPIO18` on ESP32) | `0x0801c3a0` (`flag = 1`) | Compact tokens (`ACK01`..`ACK05`) + `^...^` for `CMD17*` (always active) |

### 2.1 Framing Rules & Quirks
1. **8-byte command buffer (`0x20006064` / `0x20006070`):** Commands accumulate byte-by-byte until `'*'` (`0x2A`). Sending `> 7` non-`*` characters resets the buffer and prints `"Command too long, please re-send!\r\n"`.
2. **Never append `\r` or `\n`:** Trailing `\r\n` stays in the buffer and prefixes the next command! Always send a bare `'*'` first after opening a serial port to flush any line noise (`b'\x88\x04\xffD\xfe'` observed on CH340 power-up).
3. **`v2.0.0` wired serial gate `[0x200005b4]`:** On `v2.0.0`, `debug_print_enable` (`0x200005b4`) is cleared to `0` at the end of boot (`0x0801e114`), causing `huart2` (`flag = 0`) to ignore non-`MOD` commands until `MOD03*` or `MOD01*` is received.
4. **Why `460800` baud on live `v1.0.1` `/dev/cu.usbserial-10`:** Empirically measured on `/dev/cu.usbserial-10`: `460800 8N1` yields clean ASCII, while `115200` yields 6-byte bit-misframed garbage. Our Web Serial transport auto-probes `460800` first (`*MOD03*`), falling back to `115200` if needed.

### 2.2 Firmware Version Differences (`v1.0.1` Live Unit vs. `v2.0.0` IPA Binary)

| Command | `v1.0.1` Live Hardware (`huart2`) | `v2.0.0` (`flag = 0` USB-C) | `v2.0.0` (`flag = 1` BLE) |
|---|---|---|---|
| `MOD03*` | `Unknown OTA request` | `Current Mode: debug. Mode switched successfully!` (`status=4`, `[0x200005b4]=1`) | `ACK01` (logs mode switch to `huart2` if enabled) |
| `CMD98*` | `Unknown OTA request` (no lock gate) | `^^^^^Reader unlocked...` (`status 11 -> 4`) | `ACK01` |
| `CMD97*` | `Unknown OTA request` | `^^^^^Reader locked...` (`status 4 -> 11`) | `ACK01` |
| `CMD17*` | `Unknown OTA request` | `^<SN>/<mcu>/<355>/<chip>/<assay>/<pn>^...\r\n` | `^...^...\r\n` + `ACK01` |
| `CMD10*` | 16-line key/value report + `Device meta data report done!` | Same 16-line key/value report | Same 16-line report + `ACK01` |
| `CMD01*`/`CMD02*`/`CMD03*` (erase prompt) | Verbose `Clean up ...` + `Please send ...` | Verbose `Clean up ...` + `Please send ...` | `ACK05` |
| Raw stream completion | `Received ...` + `... updated successfully!` (+ `Boot info ...` for `CMD03`) | Same verbose completion lines | `ACK01` (`ACK03` on flash error) |
| `CMD04*` | Applies staged image & resets (`__NVIC_SystemReset`) | Resets (`__NVIC_SystemReset`) | `ACK01` then resets |

### 2.3 Binary Streaming Pacing (256-Byte Flash Write Window)

During `CMD01`/`CMD02`/`CMD03`, `HAL_UART_Receive(huart, &b, 1, 0xFFFFFFFF)` polls single bytes into a 256-byte stack buffer (`0x0801d2c4`, `0x0801d458`, `0x0801d5ec`). Every 256 bytes, the STM32 halts UART polling to execute `0x0801d7c8` (`FLASH_Program` for 32 × 64-bit doublewords ≈ 2.8 ms on STM32L4). Unpaced writes over 256-byte boundaries risk `USART_ISR_ORE` overrun, causing a silent byte drop (`"file is incomplete"`). Writing **128-byte chunks** with a mandatory **>= 10 ms pause at every 256-byte boundary** (`sequencers.nim`) keeps the receiver synchronized without overrun.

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
- **Advertised Name:** `"Metrix Reader " + sn[10..13]` (e.g., `R211123B001425` → **`Metrix Reader 1425`**).
- **Static BLE Passkey:** 6-digit integer formed from `sn[8..13]` (`SC + MITM + BOND`, `DisplayOnly`):
  - Example: `R211123B001425` → chars `8..13` = **`001425`**.
  - Emulator: `R211123B123456` → name **`Metrix Reader 3456`**, passkey **`123456`**.

### 3.3 Known Defects in `esp32_ble_ota-v1.0.6.bin`
- **`D1` (`0x4200daa8`):** `ABF6` write length cast to `uint8_t` (`len & 0xFF`). Writes `>= 256` bytes silently corrupt the ESP32 OTA image. Our updater uses `128` B (`EspOtaChunk`) and asserts `<= 255` B.
- **`D2` (`0x3fc99c20`):** Advertising packet declares a 2-byte UUID (`0xABF0`) while Bluedroid reads 16 bytes, broadcasting a shifting 128-bit UUID in the primary adv packet (`uuids=[]` in CoreBluetooth for primary service). Scan-filter by name prefix `"Metrix Reader"`, not service UUID.
- **`D7` (`0x4200d780`):** On `ABF5 = 0x03`, `esp_ota_end()` validation failures are logged only over UART and the ESP32 still calls `esp_restart()`, returning to the previous healthy OTA slot if rollback is enabled.

---

## 4. Failure Assessment & Recovery Playbook

Because the STM32 separates **bootloader**, **staging slot**, **active slot**, and **configuration slots** across isolated internal Flash pages, nearly all field failure scenarios are recoverable without opening the enclosure:

### Scenario A: Interrupted STM32 Application Update (`CMD03`)
- **What happens:** Cable unplugged or BLE drops before `196,608` bytes finish.
- **Why it is safe:** `CMD03` only erases and writes staging pages `128..223` (`0x08040000`–`0x0806FFFF`). Page 31 (`0x0800F800` boot flag) and pages `32..127` (`0x08010000` active app) are untouched. After ~4 seconds or power-cycle, the reader boots into the previous active application.
- **Recovery:** Power-cycle the reader, reconnect (USB-C recommended for speed/reliability), and re-run `CMD03` -> `CMD04`.

### Scenario B: Complete-but-Corrupt `CMD03` Transfer
- **Risk level:** **Low if pre-flight checks pass; High if bypassed.** The `v2.0.0` application sets `0x0800F800 = 1` on byte count (`196,608`) alone without hashing in application code; the `0x08000000` bootloader verifies the `0x2A000`/`0x2FFFC` SHA-256 + 128 B signature before copying `0x08040000` → `0x08010000` (though bootloader fallback behavior on an invalid staged image has not been executed).
- **Mitigation:** Never flash a `CMD03` binary unless `validatePayload(pkStm32App, ...)` confirms both the `0x2A000` SHA-256 trailer and Cortex-M4F vector table, and keep 256-byte boundary pacing active (`>= 10 ms`) to prevent UART `ORE` drops.

### Scenario C: Interrupted Config Update (`CMD01` / `CMD02`)
- **What happens:** Transfer stops mid-way, leaving `0x08070000` (`CMD02`) or `0x08078000` (`CMD01`) partially erased.
- **Recovery (verified in `0x0801dfec` / `0x0801e418`):** Boot validation (`0x0801e418`) checks ADuCM355/sensor peripherals and QSPI metadata—it does **not** check `0x08070000` or `0x08078000`. The reader still boots to `_reader_status = 4`/`11`, initializes ESP32 BLE (`{"s":1}*`), and accepts fresh `CMD02*` / `CMD01*` uploads over either BLE or USB-C.

### Scenario D: Failed or Unresponsive ESP32 BLE Update (`ABF5`/`ABF6`)
- **What happens:** Bad `esp32_ble_ota` flash or corrupt BLE configuration prevents Bluetooth connection.
- **Recovery Path 1 (Automatic Partition Fallback):** ESP-IDF OTA switches back to the previous working factory/OTA partition if the new image fails image validation (`esp_ota_end`) or resets before `esp_ota_mark_app_valid_cancel_rollback()`.
- **Recovery Path 2 (Direct USB-C Bypass):** Plug the reader into USB-C (`/dev/cu.usbserial-10`). The onboard CH340 wires directly to STM32 `USART2` (`huart2`), completely bypassing the ESP32-S3, so all STM32 recovery and updates (`CMD01`–`CMD04`, `CMD10`, `CMD17`) remain operational even with an unbootable ESP32.

### Scenario E: STM32 Status Stuck at `5` ("Reader booting failed!")
- **What happens:** If hardware self-checks in `0x0801e418` (e.g., ADuCM355 not responding on `huart3`) fail during boot, the STM32 sets `_reader_status = 5`.
- **Observed behavior (`0x0801c6de`..`0x802c700`):** While `_reader_status == 5`, `huart6` returns `ACK02` (busy) and `huart2` prints the `^^^^^^^^^^...` diagnostic status string for every `CMD`/`MOD` command, blocking OTA commands.
- **Recovery:** Power-cycle the reader completely (unplug USB and remove battery/power for 10s) so the ADuCM355 and sensors reset cleanly. If a hardware sensor fault keeps status at `5`, only factory SWD/DFU on PCB `801-00009_RevA` can bypass application boot.

### Scenario F: Last-Resort Physical PCB Recovery (Unresponsive Bootloader/App)
If both application and bootloader fail to enumerate:
1. Open the enclosure to access PCBA **`801-00009_RevA`**.
2. **STM32L4 Recovery:** Connect an ST-Link to the STM32 **SWD** header (`SWDIO`, `SWCLK`, `NRST`, `GND`) or assert `BOOT0` high during reset to enter the immutable ST ROM DFU/UART bootloader (`AN2606`, USB DFU / `USART1` `0x08000000`). Note: read protection (`RDP` Level 1/2) may lock SWD readout; mass erase recovers the chip only if RDP Level 2 is not set.
3. **ESP32-S3-WROOM-1 Recovery:** Pull `GPIO0` low during reset to enter the ESP32-S3 ROM download mode and re-flash `esp32_ble_ota-v1.0.6.bin` over `UART0` (`TXD0`/`RXD0`).
