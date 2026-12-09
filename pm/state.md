# SonoTwin — State

Updated: 2026-12-09

## Roadmap

Active (children + detail in bd; run `bd show <id>`):

1. `audioscribe-c3k` — SonoTwin 0.4.0 (guided setup). Detail: `/pm release view`.

Parked: none.

## Handoff

Written: 2026-12-09 · omp

Done: 0.3.1 released (tag `v0.3.1`, local, not pushed; `v0.3.0` is on GitHub): `make install` to `/Applications` (the app in use; skills open it with `open -b com.sonotwin.app`), `permissions` in status, buffers timed by their capture timestamp (12–67 ms measured), garbled chunk-boundary repeats dropped. contextual-copilot: re-enabled, feed batches 5–25 s, opens SonoTwin by bundle id (pushed).

Next: `/pm sync` to push `main` and `v0.3.1`. Open idea: boundary repeats remain when Whisper spells a token two incompatible ways.

Gotchas:
- Editing Info.plist after `make build` breaks the signature: macOS then ignores mic/screen permissions. Fix: `make build`, `tccutil reset Microphone|ScreenCapture com.sonotwin.app`, relaunch and grant.
- Forcing `--language it` makes Whisper translate English speech badly; use `auto` for English or mixed calls.
- Info.plist needs `NSAllowsArbitraryLoads` for Tailscale 100.x; short MagicDNS names are refused (use the 100.x IP or `*.ts.net`).
- The mini has FileVault on: an unattended reboot leaves it unreachable.
- `start -o` fails if the file exists.
- Mini transcripts of 2026-12-09 ~11:50–13:30 (VAD) may be incomplete.

Blockers: none.
