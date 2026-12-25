<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="assets/logo-dark.svg">
    <source media="(prefers-color-scheme: light)" srcset="assets/logo-light.svg">
    <img alt="Agent Audio" src="assets/logo-light.svg" height="48">
  </picture>
</p>

<p align="center">
  <strong>Silent CoreAudio sink &amp; WAV recorder for AI agent browsers on macOS.</strong><br>
  Auto-mutes Playwright, Puppeteer, Selenium &amp; headless browsers from your speakers — while letting agents record their audio silently on demand.
</p>

<p align="center">
  macOS 14.2+ (Apple Silicon &amp; Intel) · Zero dependencies · Menu bar app + CLI · MIT
</p>

---

## Why

When coding agents test web apps, games, or video players in Playwright, WebKit, or Chromium, their browsers blast sound straight out of your speakers — and Playwright WebKit doesn't even have a `--mute-audio` flag.

**Agent Audio** uses macOS's native CoreAudio Process Tap API (`AudioHardwareCreateProcessTap`) to intercept only automated browser processes:

- **Zero speaker bleed** — ephemeral agent browsers are muted the moment CoreAudio sees them, while your personal Chrome, Safari, Spotify, and calls stay untouched.
- **Silent WAV capture for agents** — agents can run `agent-audio record out.wav --seconds 5` to inspect audio output (peak dB, RMS dB, exact 16-bit PCM WAV) without you hearing a thing.
- **Native macOS menu bar app + CLI** — double-click `AgentAudio.app` or install it as a Login LaunchAgent. Zero Electron, zero virtual audio drivers, zero kexts.
- **Lock-free real-time audio path** — CoreAudio's real-time IOProc writes into a preallocated C11 SPSC ring buffer with zero heap allocations and zero locks.

---

## Requirements

- **macOS 14.2 or later** (Sonoma / Sequoia / Tahoe — Apple Silicon or Intel)
- **Xcode Command Line Tools** (`xcode-select --install`) to build from source

---

## Install & Setup

### 1. Build and link

```bash
git clone https://github.com/deeflect/agent-audio.git
cd agent-audio
./build.sh
```

This builds a universal (`arm64` + `x86_64`) `~/Applications/AgentAudio.app` and symlinks `~/.local/bin/agent-audio`.

### 2. Start the menu bar app (or install at login)

Double-click **`~/Applications/AgentAudio.app`**, or install it as a LaunchAgent so it starts automatically on login:

```bash
agent-audio install
```

### 3. Grant one-time System Audio Recording permission

Open **System Settings → Privacy & Security → Screen & System Audio Recording → System Audio Recording Only** (or click **System Audio Permission Settings…** in the Agent Audio menu bar) and allow **Agent Audio**.

> **Signing note for rebuilds:** By default `./build.sh` ad-hoc signs the app (`codesign --sign -`), which means macOS resets the System Audio Recording permission each time you rebuild. To keep the permission across rebuilds, pass a stable local or Developer ID certificate:
> ```bash
> AGENT_AUDIO_SIGN_ID="Developer ID Application: Your Name (TEAMID)" ./build.sh
> ```

---

## CLI Usage

```bash
# Show daemon state and currently muted agent browsers (JSON)
agent-audio status

# List every live CoreAudio client tagged [AGENT:...] vs [USER]
agent-audio list
agent-audio list --json

# Record muted agent browser audio silently to 16-bit PCM WAV
agent-audio record /tmp/clip.wav --seconds 5
agent-audio record /tmp/clip.wav --seconds 5 --pid 12345

# Start/stop recording asynchronously (returns JSON metrics on stop)
agent-audio record-start /tmp/clip.wav --max-seconds 60
agent-audio record-stop

# Temporarily allow speaker output / re-enable muting
agent-audio pause
agent-audio resume

# Explicitly mute/unmute any running PID (walks child audio processes too)
agent-audio add-pid 12345
agent-audio remove-pid 12345

# Manage Login LaunchAgent
agent-audio install             # Menu bar app at login
agent-audio install --headless  # Headless daemon without menu bar icon
agent-audio uninstall
```

Example JSON output from `agent-audio record`:

```json
{
  "channels": 2,
  "droppedSamples": 0,
  "durationSec": 3.5,
  "frames": 168000,
  "mutedPIDs": [74836],
  "ok": true,
  "path": "/tmp/clip.wav",
  "peakDB": -20.0,
  "rmsDB": -23.1,
  "sampleRate": 48000
}
```

---

## What Gets Muted Automatically

Agent Audio inspects each CoreAudio client and its bounded ancestor chain so child audio helper processes (`AudioService`, `WebKit.GPU`, etc.) are caught accurately without false-muting personal apps:

| Rule | Match Target | Mode |
| :--- | :--- | :--- |
| `ms-playwright` | Any binary under `/ms-playwright/` (WebKit, Chromium, Firefox) | Immediate |
| `puppeteer-cache` | Any binary under `/.cache/puppeteer/` | Immediate |
| `chrome-for-testing` | `Chrome for Testing` / `chrome-headless-shell` | Immediate |
| `playwright-profile` | `playwright_chromiumdev_profile` / `playwright_firefoxdev_profile` args | Immediate |
| `puppeteer-profile` | `puppeteer_dev_chrome_profile` / `puppeteer_dev_profile` args | Immediate |
| `selenium-firefox` | Firefox launched with `rust_mozprofile` or `-marionette` | Immediate |
| `enable-automation` | Exact `--enable-automation` argv flag (never matches URLs) | Immediate |
| `agent-browser` | Browser binary or `--user-data-dir` containing `agent-browser` | Immediate |
| `brave-agent` | Browser launched with `--user-data-dir=.../BraveSoftware/Brave-Agent` | Persistent (tapped only while outputting audio or recording) |
| `explicit-pid` | PIDs added via `add-pid` or `record --pid` (verified by process start time) | Immediate |

### Custom Patterns

Add extra rules to `~/.config/agent-audio/patterns.txt` (one per line, `#` comments supported):

```text
# Mute immediately whenever this custom browser binary/profile runs
MyHeadlessRunner

# Prefix with `persistent:` for a long-lived dedicated agent browser
# (only tapped while actively outputting audio or recording)
persistent:Chrome-Agent-Profile
```

---

## Architecture

- `Sources/CRingBuffer/` — C11 `<stdatomic.h>` wait-free SPSC ring buffer & Float32→PCM16 sanitizer (NaN/Inf-safe, frame-aligned).
- `Sources/AgentAudioCore/` — Pure, testable Swift library: `KERN_PROCARGS2` parser, process classifier, WAV encoder & recorder, newline-delimited JSON control protocol.
- `Sources/AgentAudio/` — macOS CoreAudio Process Tap daemon, process inspector, LaunchAgent installer, native `AppKit` menu bar controller, and CLI.
- `Tests/AgentAudioCoreTests/` — Offline unit test suite (`./test.sh`).

---

## Development & Testing

```bash
# Run offline unit tests (no TCC or browser required)
./test.sh

# Build universal app bundle into ./dist without touching ~/Applications
./build.sh --no-install

# Run live daemon + optional Playwright WebKit tone capture check
./test.sh --live
```

## License

[MIT](LICENSE)
