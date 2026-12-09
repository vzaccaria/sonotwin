# SonoTwin — State

Updated: 2026-12-09

## Roadmap

Active: none (0.4.0 released; no release planned).

Parked: none.

## Handoff

Written: 2026-12-09 · omp

Done: 0.4.0 released (tag `v0.4.0`, local, not pushed; `v0.3.1` is on GitHub): SonoTwin Setup window (opens at launch when SonoTwin cannot record, and from Setup… in the popover; checks install/signature, microphone, system audio with switch-on → relaunch → reset order, transcription host, 5 s capture test) and `sonotwin-ctl doctor`. Walked by the user from reset grants. Fable+Astra blockers fixed.

Next: `/pm sync` to push `main` and `v0.4.0`. Open idea: boundary repeats remain when Whisper spells a token two incompatible ways.

Gotchas:
- Editing Info.plist after `make build` breaks the signature: macOS then ignores mic/screen permissions. SonoTwin Setup now reports it; fix with `make install`, then Reset permission in the setup.
- Forcing `--language it` makes Whisper translate English speech badly; use `auto` for English or mixed calls.
- Info.plist needs `NSAllowsArbitraryLoads` for Tailscale 100.x; short MagicDNS names are refused (use the 100.x IP or `*.ts.net`).
- The mini has FileVault on: an unattended reboot leaves it unreachable.
- `start -o` fails if the file exists.
- Mini transcripts of 2026-12-09 ~11:50–13:30 (VAD) may be incomplete.

Blockers: none.
