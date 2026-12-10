# Metrix Reader Gen 2 Firmware Updater

See [docs/PROTOCOL_AND_RECOVERY.md](docs/PROTOCOL_AND_RECOVERY.md) for the complete hardware slot map, UART/BLE protocol specification, BLE passkey formula, and failure recovery procedures.

## 1. Platform Limits (Read First)

This web app supports **Web Bluetooth** (BLE) and **Web Serial** (USB-C), both of which run **only on Chromium browsers**.

| Platform / Browser | Supported |
|---|---|
| Google Chrome (macOS, Windows, Linux, ChromeOS, Android) | Yes (Web Serial desktop only) |
| Microsoft Edge (desktop) | Yes |
| Safari (macOS, iOS, iPadOS) | **No** |
| All browsers on iOS / iPadOS | **No** |
| Firefox | **No** |

- You MUST open the page over **HTTPS** (for example, GitHub Pages) or `http://localhost`.
- You MUST click a button on the page to start device selection.
- The app never bundles, stores, or downloads vendor firmware. You must select local `.bin` files from your computer.

## 2. Verified Flash Layout & Safety Rules

- **Verified flash map (`0x08010000` link base):** The bootloader lives at `0x08000000` (never erased), `CMD03` writes to the `0x08040000` staging slot (zero overlap with the active `0x08010000` slot), `CMD02` writes Assay Config (`0x08070000`), and `CMD01` writes Chip Config (`0x08078000`).
- **Pre-flight cryptographic & structure gates:** Before transmitting any bytes, `validatePayload` verifies exact sizes, Cortex-M4F vectors, the `0x2A000`/`0x2FFFC` SHA-256 bootloader trailer, and `CMD01` Chip vs. `CMD02` Assay config headers.
- **USB-C direct path (`460800` / `115200` 8N1):** Connecting via USB-C uses the onboard WCH CH340 bridge directly to STM32 `USART2` (`huart2`), bypassing the ESP32 with no BLE passkey required.
- **BLE passkey derivation (`sn[8..13]`):** On real hardware, the static 6-digit BLE passkey is the last 6 digits of `Reader - SN` (for example, `R211123B001425` -> name `Metrix Reader 1425`, passkey `001425`).
- **Spare unit first (D-4):** Always test on a **spare or verified unit** first.
- **Confirm before apply (D-3) & Re-lock (D-7):** `CMD98` unlocks (`v2.0.0`) before the modal confirmation prompt; keep re-lock (`CMD97`) enabled. `CMD04*` triggers `__NVIC_SystemReset()` after `CMD03`.
- **ESP32 OTA is optional and runs last over BLE only (D-1):** The ESP32 OTA (`ABF5`/`ABF6`) resets the BLE chip and is not available over USB-C.

## 3. Build and Tier-1 Tests (Nim 2.2.12)

Requirements: **Nim 2.2.12** and **nimble** (zero external Nimble packages required; standard library only).

Run the native Tier-1 unit test suite:

```bash
nimble test
```

Compile the static browser application (`public/app.js`, gitignored):

```bash
nim js -d:release --hints:off -o:public/app.js src/main.nim
```

Serve `public/` locally for browser testing:

```bash
python3 -m http.server 8080 --directory public
```

Open `http://localhost:8080` in Google Chrome.

## 4. Extract Payloads From the Vendor App

The repo never contains vendor `.ipa` or `.bin` files. Run `scripts/fetch_payloads.sh` to extract the four firmware payloads into `./payloads/` (gitignored):

```bash
bash scripts/fetch_payloads.sh --help
bash scripts/fetch_payloads.sh
```

Prerequisites and known `ipatool` issues:

1. Install `ipatool` (for example, `brew install ipatool`).
2. Sign in with an Apple account that owns (or can acquire) the free app `com.aptitudemedical.metrix-reader-firmware-updater`:
   ```bash
   ipatool auth login
   ```
3. Approve the two-factor authentication (2FA / MFA) prompt on an Apple device.
4. Apple's store API frequently returns transient `502` or `504` errors. `scripts/fetch_payloads.sh` retries transient `5xx` errors automatically and verifies exact filenames and byte sizes (`196608`, `32768`, `32768`, `796592`).

## 5. ESP32-S3 Emulator (Tier-2 Test Target)

The ESP32-S3 emulator implements the real GATT service (`0xABF0`, `ABF1`–`ABF6`, `"AMS"` manufacturer data), `##` ABF2 fragmentation, Security Manager pairing (`SC + MITM + BOND`), STM32 `huart6` BLE tokens (`ACK01`..`ACK05`, caret-delimited `CMD17*`, `CMD10*` metadata report, `CMD04*` reboot, `MOD00`–`MOD03`), and the ESP32 `ABF6` `uint8_t` length truncation defect (`D1`) without touching real STM32 flash.

- **Simulated serial number:** `R211123B123456`
- **Advertised BLE name:** `Metrix Reader 3456`
- **Static test passkey:** `123456` (last 6 digits `sn[8..13]`; enter this passkey once if your OS shows a Bluetooth pairing dialog on first connect)

### Flash Path A: Web Serial Browser Flasher (No Local Toolchain)

1. Open `/emulator/` on the deployed GitHub Pages site in Chrome or Edge on desktop.
2. Connect the ESP32-S3 board over USB.
3. Click **Connect & Flash Emulator** and select the serial port.

### Flash Path B: Prebuilt Binaries + `esptool.py`

Flash the ESP32-S3 binaries at the standard offsets:

```bash
esptool.py --chip esp32s3 write_flash \
  0x0 bootloader.bin \
  0x8000 partition-table.bin \
  0x10000 metrix_emulator.bin
```

### Flash Path C: Build and Flash From Source (`ESP-IDF v5.3.1`)

```bash
source ~/esp/esp-idf/export.sh
cd emulator/firmware
idf.py set-target esp32s3
idf.py build
idf.py flash monitor
```

## 6. Three Test Tiers

| Tier | Target | Scope | Command / Action |
|---|---|---|---|
| **Tier 1** | Native Nim + `FakeDevice` | `##` codec, SHA-256 trailer + Assay/Chip header gates, `ACK0x` + `v1.0.1` fallback state machine, `streamAbf1` halving/pacing | `nimble test` (CI on every push) |
| **Tier 2** | Flashed ESP32-S3 emulator | Real Web Bluetooth (`transport_webble.nim`), OS passkey pairing, negotiated MTU, `ACK0x` notifications, USB-serial log match | Chrome + `idf.py monitor` |
| **Tier 3** | Real Metrix Reader (spare) | End-to-end USB-C (`Web Serial`) or BLE update + re-lock | Manual run on spare unit only |
