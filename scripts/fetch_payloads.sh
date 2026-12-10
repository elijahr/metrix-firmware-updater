#!/usr/bin/env bash
set -euo pipefail

BUNDLE_ID="com.aptitudemedical.metrix-reader-firmware-updater"
OUT_DIR="payloads"
WORK_IPA="metrix.ipa"
WORK_DIR="metrix-ipa"

usage() {
  cat <<EOF
Usage: $(basename "$0") [--help]

Extract the four Metrix Reader Gen 2 firmware .bin payloads from the vendor
iOS app via ipatool into ./${OUT_DIR}/ (never committed to git).

Bundle ID:
  ${BUNDLE_ID}

Prerequisites & known ipatool friction:
  1. Install ipatool (e.g. 'brew install ipatool').
  2. Sign in first with an Apple account that owns/can acquire the app:
       ipatool auth login
  3. MFA / 2FA: ipatool prompts for a two-factor code; approve on an Apple device.
  4. Transient 502 / 504 errors from Apple's store API are common; this script
     retries transient 5xx failures automatically and exits loudly on auth errors.

Expected outputs in ./${OUT_DIR}/:
  - STM32_Application-*.bin   (exact 196608 bytes)
  - STM32_Config_Assay-*.bin  (exact  32768 bytes)
  - STM32_Config_Chip-*.bin   (exact  32768 bytes)
  - esp32_ble_ota-*.bin       (exact 796592 bytes)
EOF
}

if [ "${1:-}" = "--help" ] || [ "${1:-}" = "-h" ]; then
  usage
  exit 0
fi

for cmd in ipatool unzip find wc; do
  command -v "$cmd" >/dev/null 2>&1 || {
    echo "ERROR: required command '$cmd' not found in PATH" >&2
    exit 1
  }
done

echo "Searching App Store for Metrix..."
ipatool search "Metrix" --limit 10 || true

download_with_retry() {
  local attempt=1
  local max_attempts=5
  local backoff=2
  local err_file
  err_file="$(mktemp)"
  trap 'rm -f "$err_file"' RETURN

  while [ "$attempt" -le "$max_attempts" ]; do
    if ipatool download --purchase -b "$BUNDLE_ID" -o "$WORK_IPA" 2>"$err_file"; then
      return 0
    fi
    cat "$err_file" >&2
    if grep -qiE 'auth|login|password|token|session|credential|2fa|two-factor' "$err_file"; then
      echo "ERROR: Apple authentication failed. Run 'ipatool auth login' and retry." >&2
      return 1
    fi
    if grep -qiE '502|504|500|503|timeout|EOF' "$err_file" && [ "$attempt" -lt "$max_attempts" ]; then
      echo "Transient store API error (attempt ${attempt}/${max_attempts}); retrying in ${backoff}s..." >&2
      sleep "$backoff"
      backoff=$((backoff * 2))
      attempt=$((attempt + 1))
    else
      echo "ERROR: ipatool download failed on attempt ${attempt}." >&2
      return 1
    fi
  done
  return 1
}

download_with_retry

rm -rf "$WORK_DIR"
unzip -oq "$WORK_IPA" -d "$WORK_DIR"

mkdir -p "$OUT_DIR"
rm -f "${OUT_DIR}"/*.bin

copied=0
while IFS= read -r -d '' bin_file; do
  cp "$bin_file" "${OUT_DIR}/"
  copied=$((copied + 1))
done < <(find "${WORK_DIR}/Payload" -maxdepth 2 -type f -name '*.bin' -print0)

if [ "$copied" -eq 0 ]; then
  echo "ERROR: no .bin files found inside ${WORK_DIR}/Payload/*.app/" >&2
  exit 1
fi

assert_payload() {
  local pat="$1"
  local want="$2"
  local f
  f="$(compgen -G "${OUT_DIR}/${pat}" | head -n1 || true)"
  if [ -z "$f" ] || [ ! -f "$f" ]; then
    echo "MISSING: ${OUT_DIR}/${pat}" >&2
    exit 1
  fi
  local got
  got="$(wc -c < "$f" | tr -d ' ')"
  if [ "$got" -ne "$want" ]; then
    echo "SIZE MISMATCH: $f is $got B, want $want B" >&2
    exit 1
  fi
  echo "OK: $f ($got B)"
}

assert_payload 'STM32_Application-*.bin' 196608
assert_payload 'STM32_Config_Assay-*.bin' 32768
assert_payload 'STM32_Config_Chip-*.bin' 32768
assert_payload 'esp32_ble_ota-*.bin' 796592

count="$(find "$OUT_DIR" -maxdepth 1 -type f -name '*.bin' | wc -l | tr -d ' ')"
if [ "$count" -ne 4 ]; then
  echo "ERROR: expected exactly 4 .bin files in ${OUT_DIR}/, found ${count}" >&2
  exit 1
fi

echo "All 4 Metrix firmware payloads extracted and verified in ./${OUT_DIR}/."
