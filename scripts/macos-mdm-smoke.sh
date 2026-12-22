#!/usr/bin/env bash
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
APP_BIN="${REPO_ROOT}/macos/build/Build/Products/Release/FreeKiosk.app/Contents/MacOS/FreeKiosk"
SUPPORT_DIR="${HOME}/Library/Application Support/FreeKiosk"
STORAGE_FILE="${SUPPORT_DIR}/freekiosk_storage.json"
BACKUP_FILE=""
APP_LOG="${TMPDIR:-/tmp}/freekiosk-macos-smoke.log"
SHOT_FILE="${TMPDIR:-/tmp}/freekiosk-macos-smoke.jpg"
STREAM_FILE="${TMPDIR:-/tmp}/freekiosk-macos-smoke.stream"
HEADERS_FILE="${TMPDIR:-/tmp}/freekiosk-macos-smoke.headers"
APP_PID=""

fail() {
  echo "SMOKE FAIL: $1"
  if [[ -f "${APP_LOG}" ]]; then
    echo "--- app log (tail) ---"
    tail -n 60 "${APP_LOG}" || true
  fi
  exit 1
}

cleanup() {
  if [[ -n "${APP_PID}" ]] && kill -0 "${APP_PID}" 2>/dev/null; then
    kill "${APP_PID}" 2>/dev/null || true
    for _ in $(seq 1 10); do
      kill -0 "${APP_PID}" 2>/dev/null || break
      sleep 0.2
    done
    kill -9 "${APP_PID}" 2>/dev/null || true
  fi
  pkill -x FreeKiosk 2>/dev/null || true

  if [[ -n "${BACKUP_FILE}" && -f "${BACKUP_FILE}" ]]; then
    mv -f "${BACKUP_FILE}" "${STORAGE_FILE}"
  else
    rm -f "${STORAGE_FILE}"
  fi
  rm -f "${SHOT_FILE}" "${STREAM_FILE}" "${HEADERS_FILE}"
}
trap cleanup EXIT

if [[ ! -x "${APP_BIN}" ]]; then
  fail "Built binary not found at ${APP_BIN}"
fi

pkill -x FreeKiosk 2>/dev/null || true
sleep 0.5

mkdir -p "${SUPPORT_DIR}"
if [[ -f "${STORAGE_FILE}" ]]; then
  BACKUP_FILE="$(mktemp "${TMPDIR:-/tmp}/freekiosk_storage.bak.XXXXXX")"
  cp -f "${STORAGE_FILE}" "${BACKUP_FILE}"
fi

cat > "${STORAGE_FILE}" <<'EOF'
{
  "@kiosk_rest_api_enabled": "true",
  "@kiosk_rest_api_port": "8080",
  "@kiosk_rest_api_allow_control": "true"
}
EOF

rm -f "${APP_LOG}"
echo "Launching ${APP_BIN}..."
"${APP_BIN}" > "${APP_LOG}" 2>&1 &
APP_PID=$!

# a. /api/health
HEALTH_JSON=""
for _ in $(seq 1 90); do
  if ! kill -0 "${APP_PID}" 2>/dev/null; then
    fail "FreeKiosk exited prematurely"
  fi
  if HEALTH_JSON="$(curl -sf --max-time 2 http://127.0.0.1:8080/api/health 2>/dev/null)"; then
    break
  fi
  sleep 0.5
done

if [[ -z "${HEALTH_JSON}" ]]; then
  fail "/api/health did not respond within 45s"
fi

python3 - "${HEALTH_JSON}" <<'PY' || fail "a: health assertion failed"
import json, sys
j = json.loads(sys.argv[1])
assert j.get("success") is True, f"success={j.get('success')}"
assert j.get("data", {}).get("platform") == "macos", f"platform={j.get('data', {}).get('platform')}"
PY
echo "a OK: health"

# b. /api/status
STATUS_JSON="$(curl -sf --max-time 5 http://127.0.0.1:8080/api/status)" || fail "b: /api/status request failed"
python3 - "${STATUS_JSON}" <<'PY' || fail "b: status assertion failed"
import json, sys
j = json.loads(sys.argv[1])
d = j.get("data", {})
dev = d.get("device", {})
assert dev.get("platform") == "macos", f"platform={dev.get('platform')}"
sc = dev.get("screenCapture", {})
w, h = sc.get("width", 0), sc.get("height", 0)
assert w > 0 and h > 0, f"screenCapture={w}x{h}"
assert max(w, h) <= 1080, f"screenCapture exceeds 1080: {w}x{h}"
mem = d.get("memory", {}).get("totalMB", 0)
stor = d.get("storage", {}).get("totalMB", 0)
assert mem > 0, f"memory.totalMB={mem}"
assert stor > 0, f"storage.totalMB={stor}"
PY
echo "b OK: status"

# c. /api/screenshot
HTTP_CODE="$(curl -s -o "${SHOT_FILE}" -w "%{http_code}" --max-time 10 http://127.0.0.1:8080/api/screenshot)"
[[ "${HTTP_CODE}" == "200" ]] || fail "c: /api/screenshot HTTP ${HTTP_CODE}"
python3 - "${SHOT_FILE}" <<'PY' || fail "c: screenshot is not a valid JPEG"
import sys
data = open(sys.argv[1], "rb").read()
assert len(data) >= 4 and data[0] == 0xFF and data[1] == 0xD8, f"bad jpeg header len={len(data)}"
PY
echo "c OK: screenshot"

# d. /api/screenshot/stream
curl -s -N -D "${HEADERS_FILE}" -o "${STREAM_FILE}" --max-time 4 http://127.0.0.1:8080/api/screenshot/stream || true
python3 - "${HEADERS_FILE}" "${STREAM_FILE}" <<'PY' || fail "d: stream assertion failed"
import sys
headers = open(sys.argv[1], "r", errors="ignore").read().lower()
assert "content-type: multipart/x-mixed-replace" in headers, f"missing mjpeg content-type: {headers}"
data = open(sys.argv[2], "rb").read()
count = data.count(b"--freekiosk-frame")
assert count >= 2, f"expected >=2 frames, got {count} ({len(data)} bytes)"
print(f"d OK: stream ({count} frames)")
PY

# e. /api/remote/tap
TAP_JSON="$(curl -sf --max-time 5 -X POST -H 'Content-Type: application/json' -d '{"x":10,"y":10}' http://127.0.0.1:8080/api/remote/tap)" || fail "e: /api/remote/tap failed"
python3 - "${TAP_JSON}" <<'PY' || fail "e: tap assertion failed"
import json, sys
j = json.loads(sys.argv[1])
assert j.get("success") is True, f"success={j.get('success')}"
assert j.get("data", {}).get("executed") is True, f"executed={j.get('data', {}).get('executed')}"
PY
echo "e OK: tap"

# f. /api/remote/text & /api/remote/keyboard/a
TEXT_JSON="$(curl -sf --max-time 5 -X POST -H 'Content-Type: application/json' -d '{"text":"hi"}' http://127.0.0.1:8080/api/remote/text)" || fail "f: /api/remote/text failed"
KEY_JSON="$(curl -sf --max-time 5 -X POST http://127.0.0.1:8080/api/remote/keyboard/a)" || fail "f: /api/remote/keyboard/a failed"
python3 - "${TEXT_JSON}" "${KEY_JSON}" <<'PY' || fail "f: text/key assertion failed"
import json, sys
t = json.loads(sys.argv[1])
k = json.loads(sys.argv[2])
assert t.get("success") is True and t.get("data", {}).get("executed") is True, f"text={t}"
assert k.get("success") is True and k.get("data", {}).get("executed") is True, f"key={k}"
PY
echo "f OK: text & keyboard/a"

echo "SMOKE PASS"
