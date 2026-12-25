# Security & Threat Model

Agent Audio runs strictly locally on macOS with **zero network access** and **zero telemetry**.

## Trust Boundaries

- **Control socket:** Created inside a user-private `0700` directory (`~/.local/state/agent-audio/agent-audio.sock`, mode `0600`) rather than world-writable `/tmp`. Only processes running as your macOS user can connect.
- **Audio capture scope:** CoreAudio Process Taps attach **only** to matched automation browser processes (Playwright, Puppeteer, Chrome for Testing, Selenium Firefox, `--enable-automation`, explicit PIDs, or entries in `~/.config/agent-audio/patterns.txt`). Personal browsers, calls, and music players are never tapped.
- **WAV recordings:** Audio is discarded in memory unless you explicitly invoke `agent-audio record` or `agent-audio record-start`. Output files are opened with `O_NOFOLLOW` and mode `0600`, and `record` arms a server-side auto-stop timer so an interrupted CLI cannot record indefinitely.
- **macOS TCC permission:** Requires one-time user approval under **System Settings → Privacy & Security → Screen & System Audio Recording → System Audio Recording Only**.

## Reporting a Vulnerability

Please open a private security advisory on GitHub (`Security` → `Report a vulnerability`) or contact the maintainer via GitHub profile `@deeflect`.
