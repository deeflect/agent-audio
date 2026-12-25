#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")" && pwd)"
LIVE=0

for arg in "$@"; do
  case "$arg" in
    --live) LIVE=1 ;;
    -h|--help)
      echo "Usage: ./test.sh [--live]"
      echo "  (default)  Run offline Swift unit tests (CI-safe, no TCC or browser needed)"
      echo "  --live     Also verify live daemon status, classification safety, and optional Playwright capture"
      exit 0
      ;;
    *)
      echo "Unknown option: $arg" >&2
      exit 1
      ;;
  esac
done

echo "1. Running offline unit tests (swift test)..."
swift test --package-path "$ROOT"

if [[ "$LIVE" -eq 0 ]]; then
  echo "Offline unit tests passed. Pass --live to run live daemon & CoreAudio checks."
  exit 0
fi

TMP_DIR="$(mktemp -d)"
REC_PID=""
cleanup() {
  if [[ -n "$REC_PID" ]] && kill -0 "$REC_PID" 2>/dev/null; then
    kill "$REC_PID" 2>/dev/null || true
    wait "$REC_PID" 2>/dev/null || true
  fi
  rm -rf "$TMP_DIR"
}
trap cleanup EXIT

echo "2. Checking live daemon status..."
STATUS="$(agent-audio status)"
echo "$STATUS" | python3 -c '
import json, sys
s = json.load(sys.stdin)
assert s["running"] is True, f"daemon not running: {s}"
assert s["paused"] is False, f"daemon paused: {s}"
print("   daemon running OK (tapActive=" + str(s["tapActive"]) + ")")
'

echo "3. Checking USER vs AGENT classification safety..."
agent-audio list --json | python3 -c '
import json, sys
items = json.load(sys.stdin)
for c in items:
    p = c["path"]
    if "Google Chrome.app" in p and "--enable-automation" not in c["commandLine"] and "playwright" not in c["commandLine"]:
        assert c.get("matchReason") is None, f"BUG: matched personal Chrome: {c}"
    if p.startswith("/System/Library/Frameworks/WebKit.framework"):
        assert c.get("matchReason") is None, f"BUG: matched system Safari WebKit: {c}"
    if "/ms-playwright/" in p:
        assert c.get("matchReason") == "ms-playwright", f"BUG: missed ms-playwright: {c}"
print(f"   checked {len(items)} live CoreAudio clients: classification safe OK")
'

NODE_PATH_EFF="${PLAYWRIGHT_NODE_PATH:-${NODE_PATH:-}}"
if ! NODE_PATH="$NODE_PATH_EFF" node -e "require('playwright')" 2>/dev/null; then
  echo "4. Skipping live Playwright capture (playwright not installed; set PLAYWRIGHT_NODE_PATH to enable)."
  exit 0
fi

echo "4. Testing silent capture of Playwright WebKit WebAudio tone..."
OUT="$TMP_DIR/selfcheck.wav"
REC_JSON_FILE="$TMP_DIR/record.json"

agent-audio record "$OUT" --seconds 3.5 > "$REC_JSON_FILE" &
REC_PID=$!
sleep 0.4

NODE_PATH="$NODE_PATH_EFF" node - <<'JS'
const { webkit } = require('playwright');
(async () => {
  const browser = await webkit.launch();
  const page = await browser.newPage();
  await page.setContent('<button id="go">go</button>');
  await page.click('#go');
  await page.evaluate(async () => {
    const ctx = new (window.AudioContext || window.webkitAudioContext)();
    await ctx.resume();
    const osc = ctx.createOscillator();
    const gain = ctx.createGain();
    osc.frequency.value = 440;
    gain.gain.value = 0.1;
    osc.connect(gain);
    gain.connect(ctx.destination);
    osc.start();
    await new Promise(r => setTimeout(r, 1500));
    osc.stop();
    await ctx.close();
  });
  await browser.close();
})();
JS

wait "$REC_PID"
REC_PID=""
REC_JSON="$(cat "$REC_JSON_FILE")"
echo "   record result: $REC_JSON"

python3 - "$OUT" "$REC_JSON" <<'PY'
import json, sys, wave
wav_path, raw_json = sys.argv[1], sys.argv[2]
r = json.loads(raw_json)
assert r["ok"] is True, f"record failed: {r}"
assert r["frames"] > 0, f"no audio frames captured: {r}"
assert len(r.get("mutedPIDs", [])) > 0, f"no muted PIDs recorded: {r}"
with wave.open(wav_path, "rb") as w:
    assert w.getnchannels() == r["channels"]
    assert w.getsampwidth() == 2
    assert w.getframerate() == r["sampleRate"]
    assert w.getnframes() == r["frames"]
print(f"   WAV valid: {r['durationSec']}s @ {r['sampleRate']}Hz {r['channels']}ch, peakDB={r['peakDB']}, rmsDB={r['rmsDB']}, mutedPIDs={r['mutedPIDs']}")
if r.get("peakDB") is None:
    print("   WARNING: WAV captured digital silence — grant System Audio Recording permission to AgentAudio.app in System Settings.")
    sys.exit(2)
print("   LIVE PCM CAPTURE + MUTE VERIFIED OK!")
PY
