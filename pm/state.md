# SonoTwin — State

Updated: 2026-12-09

## Roadmap

Active (children + detail in bd; run `bd show <id>`):

1. `audioscribe-y80` — SonoTwin 0.3.0. Detail: `/pm release view`.

Parked: none.

## Handoff

Written: 2026-12-09 · omp

Done: 0.2.0 released (tag `v0.2.0`, local, not pushed; `v0.1.0` is on GitHub): host-outage retries with `reconnecting`, 10 s chunks (median 3.9 s line latency), stalled-source padding and warning, WAV robustness (no overwrite, header every 10 s, write errors reported), ordered capture feeds, plain http only for 100.64/10 and `*.ts.net`, resume with recorded host/language, stop reason in status; review blockers fixed. The mini's whisper-server no longer uses VAD (it dropped speech; transcripts made with it on 2026-12-09 between ~11:50 and ~13:30 may be incomplete). 0.3.0 planned (`audioscribe-y80`, MINOR because it adds a socket status field) with the review residues. Next: `/pm sync` to push 0.2.0; then `audioscribe-7vo` (mixer alignment with capture timestamps) and `audioscribe-2uk`. Gotchas: Info.plist needs `NSAllowsArbitraryLoads` for Tailscale 100.x; short MagicDNS names are refused as host (use the 100.x IP or `*.ts.net`); mini has FileVault on, so an unattended reboot leaves it unreachable; `sonotwin-ctl status` does not show permissions though the release smoke expects it; `start -o` fails if the file exists. Blockers: none.
