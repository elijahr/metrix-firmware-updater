# Metrix Reader Gen 2 Firmware Updater

## 1. Platform Limits (Read First)

This web app uses **Web Bluetooth**, which runs **only on Chromium browsers**.

| Platform / Browser | Supported |
|---|---|
| Google Chrome (macOS, Windows, Linux, ChromeOS, Android) | Yes |
| Microsoft Edge (desktop) | Yes |
| Safari (macOS, iOS, iPadOS) | **No** |
| All browsers on iOS / iPadOS | **No** |
| Firefox | **No** |

- You MUST open the page over **HTTPS** (for example, GitHub Pages) or `http://localhost`.
- You MUST click a button on the page to start device selection.
- The app never bundles, stores, or downloads vendor firmware. You must select local `.bin` files from your computer.

## 2. Safety Rules and Residual Risk

- **Residual brick risk:** The STM32 bootloader is a separate image that was not analyzed. Static analysis cannot prove that the bootloader verifies the staged 192 KB image before it copies that image to the active slot. The STM32 updater sets the boot flag based on exact byte count alone.
- **Spare unit first (D-4):** Always test on a **spare or verified unit** first. Do not run an unproven image on a production reader.
- **Confirm before apply (D-3):** `CMD98` unlocks the reader first. A modal dialog then asks you to confirm before the irreversible firmware or config transfer starts.
- **Confirm config region mapping (D-5):** `STM32_Config_Assay-*.bin` -> `CMD02` (`0x08070000`) and `STM32_Config_Chip-*.bin` -> `CMD01` (`0x08078000`) are inferred from string adjacency. Confirm this mapping on a spare reader before flashing a production reader.
- **Re-lock after success (D-7):** Keep re-lock (`CMD97`) enabled so the reader returns to the locked state after a successful STM32 update.
- **ESP32 OTA is optional and runs last (D-1):** The ESP32 OTA (`ABF5`/`ABF6`) resets the BLE chip on both success and failure. Always run it last.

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

The ESP32-S3 emulator implements the real GATT service (`0xABF0`, `ABF1`–`ABF6`), `##` ABF2 fragmentation, Security Manager pairing, STM32 byte counting, and the ESP32 `ABF6` `uint8_t` length truncation defect (`D1`) without touching real STM32 flash.

- **Advertised BLE name:** `Metrix Reader 3456`
- **Static test passkey:** `123456` (type this passkey once if your OS shows a Bluetooth pairing dialog on the first connect)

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
| **Tier 1** | Native Nim + `FakeDevice` | `##` codec, payload size/magic gates, CMD/ACK machine, `streamAbf1` halving/pacing, negative error cases | `nimble test` (CI on every push) |
| **Tier 2** | Flashed ESP32-S3 emulator | Real Web Bluetooth (`transport_webble.nim`), OS passkey pairing, negotiated MTU, notifications, negative tests, USB-serial log match | Chrome + `idf.py monitor` |
| **Tier 3** | Real Metrix Reader (spare) | `CMD01`/`CMD02` region verification (D-5), bootloader verification behavior, full update + re-lock | Manual run on spare unit only |
