# SonoTwin — State

Updated: 2026-11-24

## Roadmap

Active (children + detail in bd; run `bd show <id>`):

1. `audioscribe-dic` — SonoTwin 0.1.0. Detail: `/pm release view`.

Parked: none.

## Handoff

Written: 2026-11-24 · omp

Done: `audioscribe-q3r` persisted microphone picker; compact popover; PM aligned to the current skill; release policy defined (`pm/release-policy.md`), `CHANGELOG.md` seeded, app binary and `_CodeSignature/` untracked; 0.1.0 planned (`audioscribe-dic`): remote ssh-on-demand whisper.cpp over Tailscale, no local models, chunks queued while the host is unreachable, cancel for huge backlogs. Spike `audioscribe-dic.1` closed negative: the CPU-only Tailscale VM is too slow at <=8 threads (turbo 38.5 s per 30 s chunk vs 14 s budget; numbers in the bead notes); VM cleaned. State: `main` committed and working; the working tree holds the uncommitted chunking changes tracked as `audioscribe-dic.5`. Next: 1) `audioscribe-dic.8` choose a GPU host on the tailnet and rerun the benchmark there 2) `audioscribe-dic.5` land the chunking changes 3) then `audioscribe-dic.2`. Gotchas: on shared remote hosts never use more than 8 threads; `Info.plist` still says `1.0` until the release commit; a fresh clone needs `make build` before `make run`. Blockers: no GPU host yet.
