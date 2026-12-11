# Metrix Reader Gen 2 Firmware Updater

**[Open the Web Updater](https://elijahr.github.io/metrix-firmware-updater/)**

Browser-based updater for **Metrix Reader Gen 2** hardware on macOS, Windows, Linux, ChromeOS, and Android using **Google Chrome** or **Microsoft Edge**. Everything runs locally in your browser—open the updater link above for step-by-step instructions on downloading `metrix.ipa`, connecting over USB-C or Bluetooth, updating your reader, and troubleshooting.

> **Disclaimer & Legal Notice**
> - **Official iOS app recommended:** The only manufacturer-supported way to update a Metrix Reader Gen 2 is Aptitude Medical Systems' official iOS app ([aptitudemedical.com/reader/app](https://www.aptitudemedical.com/reader/app)). If you own or can borrow an iPhone or iPad, we strongly advise using the official app to preserve warranty coverage, support, and validated operation.
> - **Experimental personal project:** Created for personal use and shared in case others find it useful. Outcomes are **not guaranteed**, and it is **not** affiliated with or endorsed by Aptitude Medical Systems, Inc. ("Metrix" and "Aptitude Medical Systems" are trademarks of their respective owners).
> - **No vendor firmware included:** Only open-source updater code and documentation live here; you download `metrix.ipa` directly from Apple with your own Apple ID.
> - **No warranty & assumption of risk:** Provided **"AS IS"** without warranty under the [MIT License and Supplemental Rider](LICENSE). Using unofficial tools may void your reader's manufacturer warranty, and the author is **not** liable for any damage or loss. Realistic worst-case scenarios include permanent device failure ("bricking"), voided warranty/support, hardware or Bluetooth faults, and failed, invalid, or inaccurate test results. Not a medical device.

---

## Quick Start (for Readers Without an iPhone/iPad)

1. Open **[the Web Updater](https://elijahr.github.io/metrix-firmware-updater/)** in **Google Chrome** or **Microsoft Edge**.
2. Follow **Step 1** on the page to fetch `metrix.ipa` with `ipatool` and load it in your browser.
3. Follow **Steps 2–3** on the page to connect (USB-C data cable on desktop, or Bluetooth) and update your Gen 2 reader. Troubleshooting and reset-pinhole instructions are built into the bottom of the page.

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
bash scripts/fetch_payloads.sh metrix.ipa

# Run automated Unicorn E2E test suite
uv run --with unicorn python3 scripts/e2e_unicorn_harness.py

# Or start the web UI emulator server on http://127.0.0.1:8676
uv run --with unicorn python3 scripts/e2e_unicorn_harness.py --serve --port 8676
```

### ESP32-S3 BLE Bridge Emulator (`emulator/`)

[emulator/](emulator/) contains an ESP-IDF v5.3 firmware scaffold implementing GATT service `0xABF0` (`ABF1`–`ABF6`), static passkey pairing (`Metrix Reader 3456` / `123456`), `##` fragmentation, and `huart6` `ACK0x` tokens. Build and flash with `ESP-IDF v5.3.1` (`cd emulator/firmware && idf.py set-target esp32s3 && idf.py build flash monitor`) or use the browser flasher deployed under `/emulator/` on GitHub Pages.

### Interoperability & Recovery Notes

See [docs/PROTOCOL_AND_RECOVERY.md](docs/PROTOCOL_AND_RECOVERY.md) for informal hardware slot notes, protocol observations, and recovery procedures.
