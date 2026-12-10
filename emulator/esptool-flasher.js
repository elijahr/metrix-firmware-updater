import { ESPLoader, Transport } from "https://unpkg.com/esptool-js@0.4.5/bundle.js";

const IMAGES = [
  { offset: 0x0, url: "./flash/bootloader.bin", inputId: "ov-bootloader", label: "bootloader.bin" },
  { offset: 0x8000, url: "./flash/partition-table.bin", inputId: "ov-part", label: "partition-table.bin" },
  { offset: 0x10000, url: "./flash/metrix_emulator.bin", inputId: "ov-app", label: "metrix_emulator.bin" },
];

const logEl = document.getElementById("serial-log");
const statusEl = document.getElementById("emu-status");
const flashBtn = document.getElementById("btn-flash-emu");

function log(msg) {
  logEl.textContent += msg + "\n";
  logEl.scrollTop = logEl.scrollHeight;
}

function uint8ToBinaryString(u8) {
  const CHUNK = 0x2000;
  let out = "";
  for (let i = 0; i < u8.length; i += CHUNK) {
    out += String.fromCharCode.apply(null, u8.subarray(i, i + CHUNK));
  }
  return out;
}

async function loadImageBinaryString(spec) {
  const input = document.getElementById(spec.inputId);
  if (input && input.files && input.files.length > 0) {
    const buf = await input.files[0].arrayBuffer();
    log(`[LOAD] ${spec.label} from local file (${buf.byteLength} B)`);
    return uint8ToBinaryString(new Uint8Array(buf));
  }
  const resp = await fetch(spec.url);
  if (!resp.ok) {
    throw new Error(`Failed to fetch ${spec.url}: HTTP ${resp.status} (select local file override if running offline)`);
  }
  const buf = await resp.arrayBuffer();
  log(`[LOAD] ${spec.label} from ${spec.url} (${buf.byteLength} B)`);
  return uint8ToBinaryString(new Uint8Array(buf));
}

const terminal = {
  clean() { logEl.textContent = ""; },
  writeLine(data) { log(data); },
  write(data) { logEl.textContent += data; logEl.scrollTop = logEl.scrollHeight; },
};

flashBtn.addEventListener("click", async () => {
  if (!("serial" in navigator)) {
    statusEl.textContent = "Web Serial unavailable (use Chrome/Edge desktop)";
    log("[ERROR] navigator.serial is not supported in this browser.");
    return;
  }

  flashBtn.disabled = true;
  let transport = null;
  try {
    statusEl.textContent = "Loading binaries...";
    const fileArray = [];
    for (const spec of IMAGES) {
      const data = await loadImageBinaryString(spec);
      fileArray.push({ data, address: spec.offset });
    }

    statusEl.textContent = "Selecting serial port...";
    const port = await navigator.serial.requestPort();
    transport = new Transport(port, true);

    statusEl.textContent = "Connecting to ESP32-S3 bootloader...";
    const loader = new ESPLoader({ transport, baudrate: 460800, terminal });
    const chip = await loader.main();
    log(`[CHIP] ${chip}`);

    statusEl.textContent = "Flashing...";
    await loader.writeFlash({
      fileArray,
      flashSize: "keep",
      flashMode: "dio",
      flashFreq: "80m",
      eraseAll: false,
      compress: true,
      reportProgress(fileIndex, written, total) {
        const pct = Math.round((written / total) * 100);
        statusEl.textContent = `Flashing ${IMAGES[fileIndex].label}: ${pct}%`;
      },
    });

    if (typeof loader.after === "function") {
      await loader.after("hard_reset");
    }
    statusEl.textContent = "Flashed! Reset board to boot Metrix Reader 3456 (passkey 123456).";
    log("[DONE] Emulator flashed cleanly.");
  } catch (err) {
    statusEl.textContent = "Flash failed";
    log(`[ERROR] ${err && err.message ? err.message : String(err)}`);
  } finally {
    if (transport && typeof transport.disconnect === "function") {
      try { await transport.disconnect(); } catch (_) {}
    }
    flashBtn.disabled = false;
  }
});
