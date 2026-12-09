# SonoTwin — State

Updated: 2026-12-09

## Roadmap

Active: none (0.3.0 released; no release planned).

Parked: none.

## Handoff

Written: 2026-12-09 · omp

Done: 0.3.0 released (tag `v0.3.0`, local, not pushed; `v0.2.0` is on GitHub): both sources placed on the capture clock (start offset, stall exit, outages, overlap trimmed, long gaps filled in 1 s blocks), `transcription.skippedChunks` in status, failed start clears status paths, launch recovery uses the session's recorded host. Fable+Astra review blockers fixed. Residual: `startFrame` comes from callback delivery time, not the buffer's sample timestamp. Caveat: mini transcripts of 2026-12-09 ~11:50–13:30 (VAD) may be incomplete. Next: `/pm sync` to push `main` and `v0.3.0`. Gotchas: Info.plist needs `NSAllowsArbitraryLoads` for Tailscale 100.x; short MagicDNS names are refused as host (use the 100.x IP or `*.ts.net`); mini has FileVault on, so an unattended reboot leaves it unreachable; `sonotwin-ctl status` does not show permissions though the release smoke expects it; `start -o` fails if the file exists. Blockers: none.
