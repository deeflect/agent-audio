#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")" && pwd)"
VERSION="1.1.0"
BUILD_NUM="2"
MIN_MACOS="14.2"

ARCH="${ARCH:-universal}" # universal | arm64 | x86_64
BUNDLE_ID="${AGENT_AUDIO_BUNDLE_ID:-com.deeflect.agent-audio}"
SIGN_ID="${AGENT_AUDIO_SIGN_ID:-}"
NO_INSTALL=0
OUT_DIR=""

for arg in "$@"; do
  case "$arg" in
    --no-install) NO_INSTALL=1 ;;
    --out-dir=*) OUT_DIR="${arg#*=}" ;;
    -h|--help)
      echo "Usage: ./build.sh [--no-install] [--out-dir=DIR]"
      echo "Env: ARCH=universal|arm64|x86_64  AGENT_AUDIO_BUNDLE_ID=...  AGENT_AUDIO_SIGN_ID=..."
      exit 0
      ;;
    *)
      echo "Unknown option: $arg" >&2
      exit 1
      ;;
  esac
done

if [[ -n "$OUT_DIR" ]]; then
  APP="$OUT_DIR/AgentAudio.app"
elif [[ "$NO_INSTALL" -eq 1 ]]; then
  APP="$ROOT/dist/AgentAudio.app"
else
  APP="${AGENT_AUDIO_APP_DIR:-$HOME/Applications}/AgentAudio.app"
fi

STAGE_DIR="$(mktemp -d)"
trap 'rm -rf "$STAGE_DIR"' EXIT
STAGE_APP="$STAGE_DIR/AgentAudio.app"
BIN="$STAGE_APP/Contents/MacOS/agent-audio"
RES="$STAGE_APP/Contents/Resources"

build_arch() {
  local target_arch="$1"
  local scratch="$ROOT/.build/arch-${target_arch}"
  swift build -c release --package-path "$ROOT" --scratch-path "$scratch" --arch "$target_arch"
  swift build -c release --package-path "$ROOT" --scratch-path "$scratch" --arch "$target_arch" --show-bin-path
}

mkdir -p "$STAGE_APP/Contents/MacOS" "$RES"

if [[ "$ARCH" == "universal" ]]; then
  ARM_BIN_DIR="$(build_arch arm64 | tail -n 1)"
  X64_BIN_DIR="$(build_arch x86_64 | tail -n 1)"
  lipo -create "$ARM_BIN_DIR/agent-audio" "$X64_BIN_DIR/agent-audio" -output "$BIN"
elif [[ "$ARCH" == "arm64" || "$ARCH" == "x86_64" ]]; then
  BIN_DIR="$(build_arch "$ARCH" | tail -n 1)"
  cp "$BIN_DIR/agent-audio" "$BIN"
else
  echo "Invalid ARCH='$ARCH' (expected universal, arm64, or x86_64)" >&2
  exit 1
fi
chmod +x "$BIN"

if [[ -f "$ROOT/assets/AgentAudio.icns" ]]; then
  cp "$ROOT/assets/AgentAudio.icns" "$RES/AgentAudio.icns"
fi

cat > "$STAGE_APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleExecutable</key>
  <string>agent-audio</string>
  <key>CFBundleIdentifier</key>
  <string>${BUNDLE_ID}</string>
  <key>CFBundleName</key>
  <string>AgentAudio</string>
  <key>CFBundleDisplayName</key>
  <string>Agent Audio</string>
  <key>CFBundleIconFile</key>
  <string>AgentAudio</string>
  <key>CFBundlePackageType</key>
  <string>APPL</string>
  <key>CFBundleShortVersionString</key>
  <string>${VERSION}</string>
  <key>CFBundleVersion</key>
  <string>${BUILD_NUM}</string>
  <key>LSMinimumSystemVersion</key>
  <string>${MIN_MACOS}</string>
  <key>LSUIElement</key>
  <true/>
  <key>NSHumanReadableCopyright</key>
  <string>Copyright © 2026 deeflect. MIT License.</string>
  <key>NSAudioCaptureUsageDescription</key>
  <string>Mutes automated AI agent browsers from your speakers and records their audio silently to WAV on demand.</string>
</dict>
PLIST

codesign --remove-signature "$BIN" 2>/dev/null || true
if [[ -n "$SIGN_ID" ]]; then
  codesign --force --options runtime --timestamp --sign "$SIGN_ID" "$BIN"
  codesign --force --options runtime --timestamp --sign "$SIGN_ID" "$STAGE_APP"
  SIGN_MODE="signed ($SIGN_ID)"
else
  codesign --force --sign - "$BIN"
  codesign --force --sign - "$STAGE_APP"
  SIGN_MODE="ad-hoc signed (rebuilds reset macOS System Audio Recording TCC grant)"
fi

mkdir -p "$(dirname "$APP")"
rm -rf "$APP"
mv "$STAGE_APP" "$APP"
BIN="$APP/Contents/MacOS/agent-audio"

echo "Built:  $APP ($ARCH, $SIGN_MODE)"

if [[ "$NO_INSTALL" -eq 0 ]]; then
  CLI_DIR="${AGENT_AUDIO_BIN_DIR:-$HOME/.local/bin}"
  mkdir -p "$CLI_DIR"
  ln -sf "$BIN" "$CLI_DIR/agent-audio"
  echo "Linked: $CLI_DIR/agent-audio"
  case ":$PATH:" in
    *":$CLI_DIR:"*) ;;
    *)
      echo "Note:   $CLI_DIR is not in your PATH. Add it to your shell profile to run 'agent-audio'."
      ;;
  esac
fi
