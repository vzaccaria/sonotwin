# SonoTwin — State

Updated: 2026-12-09

## Roadmap

Active (children + detail in bd; run `bd show <id>`):

1. `audioscribe-sn8` — SonoTwin 0.3.1. Detail: `/pm release view`.

Parked: none.

## Handoff

Written: 2026-12-09 · omp

Done: 0.3.0 released and pushed (tag `v0.3.0`): both sources on the capture clock, `transcription.skippedChunks` in status, failed-start status cleanup, launch recovery with the recorded host. contextual-copilot re-enabled (omp extension `segui` in `~/.omp/agent/config.yml`, feed batches 5–25 s) and tried live: mic and system both reach the feed, ~10–15 s latency.

Next: 0.3.1 (`audioscribe-sn8`): sample-time `startFrame`, dedup of the 2 s chunk overlap, permissions in `sonotwin-ctl status`, release step to bump Info.plist before the build.

Gotchas:
- Editing Info.plist after `make build` breaks the signature: macOS then ignores mic/screen permissions. Fix: `make build`, `tccutil reset Microphone|ScreenCapture com.sonotwin.app`, relaunch and grant.
- Forcing `--language it` makes Whisper translate English speech badly; use `auto` for English or mixed calls.
- Info.plist needs `NSAllowsArbitraryLoads` for Tailscale 100.x; short MagicDNS names are refused (use the 100.x IP or `*.ts.net`).
- The mini has FileVault on: an unattended reboot leaves it unreachable.
- `start -o` fails if the file exists.
- Mini transcripts of 2026-12-09 ~11:50–13:30 (VAD) may be incomplete.

Blockers: none.
