# SonoTwin — State

Updated: 2026-12-09

## Roadmap

Active (children + detail in bd; run `bd show <id>`):

1. `audioscribe-5sv` — SonoTwin 0.2.0. Detail: `/pm release view`.

Parked: none.

## Handoff

Written: 2026-12-09 · omp

Done: 0.1.0 released (tag `v0.1.0`, local, not pushed): transcription on the always-on whisper-server of the Mac mini (100.97.172.27:8178, `remote/sonotwin-whisper`, VAD and `-mc 0`), audio-only recording when the host does not answer within 3 s, cancel of a backlog, quit without drain; release review blockers fixed; meetings skill transcribes leftovers on the mini. 0.2.0 planned (`audioscribe-5sv`). Next: 1) `audioscribe-6sb` retry transient failures (a single failed request ends transcription for the rest of a meeting) 2) `audioscribe-6pd` mixer stall 3) `audioscribe-5sv.1` latency (try 10 s chunks first). Gotchas: Info.plist needs `NSAllowsArbitraryLoads` for Tailscale 100.x; mini has FileVault on, so an unattended reboot leaves it unreachable; `sonotwin-ctl status` does not show permissions though the release smoke expects it. Blockers: none.
