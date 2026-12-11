# Metrix Reader Gen 2 Firmware Updater (Gen 2 Only)

**[Open the Web Updater](https://elijahr.github.io/metrix-firmware-updater/)**

Update your **Metrix Reader Gen 2** from macOS, Windows, Linux, ChromeOS, or Android using Google Chrome or Microsoft Edge. **This tool is for the Generation 2 reader only** (look on the bottom label for `Generation 2`, a serial number starting with `R2`, `FCC: 2AC7Z-ESPS3WROOM1`, and a USB-C port with a small reset pinhole next to it). Everything runs locally inside your browser—nothing leaves your computer or phone.

> **Disclaimer & Legal Notice**
> - **Official iOS app strongly recommended:** The only manufacturer-supported and recommended way to update a Metrix Reader Gen 2 is Aptitude Medical Systems' official iOS app ([aptitudemedical.com/reader/app](https://www.aptitudemedical.com/reader/app)). If you own or can borrow an iPhone or iPad, we strongly advise using the official app to preserve manufacturer support, warranty coverage, and validated operation.
> - **Experimental personal project (no guaranteed outcome):** This software was created for personal use and is shared with the community in case others find it useful. Outcomes are **not guaranteed**.
> - **Not associated with Aptitude:** This independent project is **not** associated with, affiliated with, endorsed by, sponsored by, or supported by Aptitude Medical Systems, Inc. "Metrix" and "Aptitude Medical Systems" are trademarks of their respective owners and are used solely to identify compatible hardware.
> - **No vendor firmware included:** This repository and its web page contain **only** open-source updater code and documentation. No proprietary firmware files or vendor apps are hosted or distributed here. You download the official firmware package directly from Apple using your own Apple ID.
> - **No warranty & may void your device warranty:** This software is provided **"AS IS"** with **no warranty of any kind**, express or implied, under the [MIT License and Supplemental Rider](LICENSE). Using this unofficial tool **may void your reader's manufacturer warranty**.
> - **Use at your own risk / No liability:** By using this tool, you accept all risk. The author and contributors are **not responsible or liable** for any damage or loss. Realistic worst-case scenarios include:
>   - **Permanent device failure ("bricking"):** Your reader could become unresponsive or permanently unusable, requiring replacement at your own expense.
>   - **Voided warranty or loss of support:** Aptitude Medical Systems may refuse warranty coverage, support, or replacement for a reader updated with unofficial software.
>   - **Hardware or connectivity faults:** A failed or interrupted update could disable Bluetooth, prevent cartridge detection, or leave the reader stuck in an error state.
>   - **Failed, invalid, or inaccurate test results:** Corrupted or mismatched firmware/config slots could waste test cartridges or produce invalid, false-negative, or false-positive results.
> - **Not a medical device:** This project has not been reviewed or cleared by any regulatory agency, does not perform diagnostic tests, and does not provide medical advice.

---

## Before You Start

You need four things:

1. **Google Chrome or Microsoft Edge** (Safari, Firefox, and iPhone/iPad browsers cannot talk to USB or Bluetooth devices from web pages; in Brave, open `brave://flags`, enable **Web Bluetooth API**, and relaunch).
   - **Desktop (Mac, Windows, Linux, ChromeOS):** Chrome or Edge supports both USB-C and Bluetooth.
   - **Android:** Chrome supports Bluetooth.
2. **A connection method:**
   - **USB-C data cable (recommended on desktop):** Fastest and most reliable. Make sure it transfers data, not just power.
   - **Bluetooth:** Works on desktop and Android. Keep the reader powered on with its USB power adapter or cable.
3. **An empty reader:** Make sure **no test cartridge** is inserted during the update.
4. **An Apple ID** (free) to download the official Metrix firmware app file (`app.ipa`) once.

---

## How to Update Your Reader (3 Steps)

### Step 1: Download the official firmware file (`app.ipa`)

Open a terminal window (**Terminal** on Mac/Linux, or **PowerShell** / **Command Prompt** on Windows):

1. Make sure your Apple ID has accepted Apple's App Store terms. If it is a new Apple ID, sign in once inside **iTunes**, **Apple Music**, or **Apple TV** on Windows or Mac first.
2. Install [`ipatool`](https://github.com/majd/ipatool/releases):
   - **Mac (with Homebrew):** run `brew install ipatool`
   - **Windows / Linux / Mac (manual):** download the zip for your system from the [`ipatool` releases page](https://github.com/majd/ipatool/releases) and extract it.
3. Sign in to Apple and download the official updater app (`app.ipa`):

```bash
ipatool auth login
ipatool search "Metrix" --platform iphone
ipatool download --purchase --platform iphone -b com.aptitudemedical.metrix-reader-firmware-updater -o app.ipa
```

- Approve the two-factor verification prompt when Apple asks.
- If `ipatool` gives you a sign-in error, check the [`ipatool` GitHub issues](https://github.com/majd/ipatool/issues) for fixes from other users.
- **Select the file in your browser:** Open **[the Web Updater](https://elijahr.github.io/metrix-firmware-updater/)** and pick `app.ipa` directly in Step 1. Your browser unpacks and checks the firmware files locally before enabling Step 2.

---

### Step 2: Connect your reader

1. Keep your reader powered on with **no cartridge inserted**.
2. Click **Connect with USB-C Cable** (recommended on desktop) or **Connect with Bluetooth**.
3. Pick your reader in the browser popup:
   - **USB-C:** Choose the USB serial port (often labeled `USB Serial` or `CH340`).
   - **Bluetooth:** Choose **`Metrix Reader XXXX`**. If your computer or phone asks for a pairing PIN, enter the **last 6 digits** of the serial number printed on the bottom label of your reader (for example, `R200000B001234` uses `001234`).
   - Once connected, the updater reads all installed firmware versions (Main Firmware, Test Types, Test Procedures, and Bluetooth over Bluetooth) and verifies it is a Gen 2 reader before allowing updates.

---

### Step 3: Update and wait

1. Read the risk notice, check the agreement box, and click **Start Update** (usually 1–3 minutes). You can update even if slots already match the target version, or install another version.
2. If the screen asks you to restart the reader, unplug power for 5 seconds and plug it back in.
3. Wait for the center light on the reader to turn steady white, or click **Check Current Version** on Step 3 to confirm the new versions.

---

## Troubleshooting & Common Questions

**What if the update stops halfway or loses connection?**
Your reader downloads main firmware into a separate staging bank first, so an interrupted update will **not** overwrite your working firmware. Unplug power for 5 seconds, plug it back in, and retry using a USB-C data cable.

**Bluetooth scanning never finds the reader / asks for a PIN**
1. While the reader is plugged into power (with no cartridge inserted), gently tap the **small reset pinhole next to the USB-C port** once with a paperclip or SIM tool—it should appear in the Bluetooth scan right away.
2. If it still does not appear, open your computer or phone's **Bluetooth settings**, **Forget / Remove** `Metrix Reader` if already paired, and tap the reset pinhole again.
3. If your device asks for a pairing PIN, enter the **last 6 digits** of the serial number on the bottom of your reader (`R200000B001234` uses `001234`). On macOS, the first connection may drop right as you enter the PIN and reconnect automatically; if it stays disconnected, click **Connect with Bluetooth** again.

**Does the reader have a reset button?**
Yes. There is a **small reset pinhole right next to the USB-C port**. Remove any cartridge, keep the reader plugged into power, and tap inside the pinhole once with a paperclip or SIM tool (or unplug the USB-C power cable for 5–10 seconds and plug it back in), then wait for the center light to turn steady white.

**Brave says "Web Bluetooth API globally disabled"**
Brave turns off Web Bluetooth by default. Open `brave://flags`, search for **Web Bluetooth API**, set it to **Enabled**, and click **Relaunch** (or open this page in Chrome or Edge).

**My computer does not show a USB device**
Many USB-C charging cables only carry power wires. Try a different USB-C cable that supports data transfer. On macOS/Windows/Linux, the reader's CH340 USB chip usually works with built-in drivers; if needed, check that your cable is plugged directly into your computer.

**What is the difference between updating over USB-C vs. Bluetooth?**
- **USB-C** updates all three files needed to run tests (main reader firmware, test types, and test procedures).
- **Bluetooth** updates those same three files **plus** the reader's Bluetooth chip (`v1.0.6`). Updating the Bluetooth chip does not change how tests run; you only need it if you want the Bluetooth radio updated as well.

---

## For Developers

### Build & Run Tests (Nim 2.2.12)

Requirements: **Nim 2.2.12** and **nimble** (standard library only; zero external Nimble dependencies).

```bash
# Run native unit and protocol tests
nimble test

# Compile the browser app (public/app.js is gitignored; GitHub Actions builds it for Pages)
nim js -d:release --hints:off -o:public/app.js src/main.nim

# Serve locally in Chrome/Edge
python3 -m http.server 8080 --directory public
```

### Real-Binary ARM Cortex-M4F Emulator

Toggle **Developer Mode** in the web updater, open the **Emulator** tab, and start the local Unicorn Engine bridge (`STM32_Application-v2.0.0-gen2.2-main.bin` in ARM Cortex-M4F emulation with live heater, SWV/LAMP waveform, PWM LED, and UART output):

```bash
# Extract payloads into ./payloads/ (gitignored)
bash scripts/fetch_payloads.sh app.ipa

# Run automated Unicorn E2E test suite
uv run --with unicorn python3 scripts/e2e_unicorn_harness.py

# Or start the web UI emulator server on http://127.0.0.1:8676
uv run --with unicorn python3 scripts/e2e_unicorn_harness.py --serve --port 8676
```

### ESP32-S3 BLE Bridge Emulator (`emulator/`)

[emulator/](emulator/) contains an ESP-IDF v5.3 firmware scaffold implementing GATT service `0xABF0` (`ABF1`–`ABF6`), static passkey pairing (`Metrix Reader 3456` / `123456`), `##` fragmentation, and `huart6` `ACK0x` tokens. Build and flash with `ESP-IDF v5.3.1` (`cd emulator/firmware && idf.py set-target esp32s3 && idf.py build flash monitor`) or use the browser flasher deployed under `/emulator/` on GitHub Pages.

### Protocol & Recovery Reference

See [docs/PROTOCOL_AND_RECOVERY.md](docs/PROTOCOL_AND_RECOVERY.md) for the STM32L4 flash layout, dual-UART `huart2`/`huart6` protocol spec, SHA-256 bootloader trailer validation, `esp32_ble_ota` quirks, LED PWM timer table, and recovery playbook.
