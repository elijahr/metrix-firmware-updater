# Metrix Reader Gen 2 Firmware Updater

[Open the Web Updater](https://elijahr.github.io/metrix-firmware-updater/)

This is a browser-based updater for the Aptitude Metrix Test Reader Gen 2 hardware on macOS, Windows, Linux, ChromeOS, and Android using Google Chrome or Microsoft Edge. Everything runs locally in your browser. The updater can run on Android over Bluetooth, though downloading `metrix.ipa` with `ipatool` requires a Windows, Mac, or Linux computer first. The page walks through getting `metrix.ipa` from Apple, connecting over USB-C or Bluetooth, updating the reader, and troubleshooting if anything stalls.

> **Disclaimer and legal notice**
>
> Do not use or rely on this software for any medical purpose or treatment decision; always follow the manufacturer's instructions and seek qualified healthcare advice for medical questions. The only manufacturer-supported way to update a Metrix Reader Gen 2 is Aptitude Medical Systems' official iOS app ([aptitudemedical.com/reader/app](https://www.aptitudemedical.com/reader/app)). If you own or can borrow an iPhone or iPad, use the official app instead.
>
> This is an experimental personal proof of concept provided free of charge for informational and educational use so anyone can inspect the source code. It is not affiliated with or endorsed by Aptitude Medical Systems, Inc. (Metrix® is a registered trademark of Aptitude Medical Systems, Inc.; all other trademarks belong to their respective owners.)
>
> No vendor firmware is hosted or distributed in this repository. Only open-source code and documentation live here; you download `metrix.ipa` directly from Apple with your own Apple ID.
>
> Provided "AS IS" without warranty under the [MIT License](LICENSE), and any part of the system can fail at any time. Using unofficial tools may void your reader's warranty, break ("brick") your device, or cause invalid or inaccurate test results. By using this software or website, you confirm you are 18 or older and agree to the full [Terms of Use and Disclaimer](TERMS.md).

## Quick start (without an iPhone or iPad)

1. Open [the Web Updater](https://elijahr.github.io/metrix-firmware-updater/) in Google Chrome or Microsoft Edge.
2. Follow Step 1 on the page to download `metrix.ipa` with `ipatool` and load it in your browser.
3. Follow Steps 2 and 3 on the page to connect (USB-C data cable on desktop, or Bluetooth) and update your Gen 2 reader. Troubleshooting and reset pinhole instructions are built into the bottom of the page.

## For developers

### Build and run tests (Nim 2.2.12)

Requirements: Nim 2.2.12 and `nimble` (standard library only, with zero external Nimble dependencies).

```bash
# Run native unit and protocol tests
nimble test

# Compile the browser app (public/app.js is gitignored; GitHub Actions builds it for Pages)
nim js -d:release --hints:off -o:public/app.js src/main.nim

# Serve locally in Chrome/Edge
python3 -m http.server 8080 --directory public
```

### ARM Cortex-M4F emulator

Toggle Developer Mode in the web updater, open the Emulator tab, and start the local Unicorn Engine bridge (`STM32_Application-v2.0.0-gen2.2-main.bin` with live heater, SWV/LAMP waveform, PWM LED, and UART output):

```bash
# Extract payloads into ./payloads/ (gitignored)
bash scripts/fetch_payloads.sh metrix.ipa

# Run automated Unicorn E2E test suite
uv run --with unicorn python3 scripts/e2e_unicorn_harness.py

# Or start the web UI emulator server on http://127.0.0.1:8676
uv run --with unicorn python3 scripts/e2e_unicorn_harness.py --serve --port 8676
```

### ESP32-S3 BLE bridge emulator (`emulator/`)

The [emulator/](emulator/) directory contains an ESP-IDF v5.3 firmware scaffold implementing GATT service `0xABF0` (`ABF1`..`ABF6`), static passkey pairing (`Metrix Reader 3456` / `123456`), `##` fragmentation, and `huart6` `ACK0x` tokens. Build and flash with ESP-IDF v5.3.1 (`cd emulator/firmware && idf.py set-target esp32s3 && idf.py build flash monitor`), or use the browser flasher deployed under `/emulator/` on GitHub Pages.

### Protocol and recovery notes

See [docs/PROTOCOL_AND_RECOVERY.md](docs/PROTOCOL_AND_RECOVERY.md) for informal hardware slot notes, protocol observations, and recovery procedures.

## Support

If this tool saved you a headache and you'd like to say thanks:

[![Buy me a root beer on Ko-fi](https://img.shields.io/badge/Buy%20me%20a%20root%20beer-Ko--fi-7b3f00?style=for-the-badge&logo=ko-fi&logoColor=white)](https://ko-fi.com/axiomantic)

Tips are optional and do not come with support or warranty.
