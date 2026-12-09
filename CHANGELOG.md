# Changelog

## Unreleased

## 0.4.0 — 2026-12-09

### Added

- **SonoTwin Setup**: a guided window that opens when SonoTwin cannot record
  and from Setup… in the menu bar. It checks the install and signature, the
  microphone and system audio permissions and the transcription host, says what
  to do in which order (switch on, relaunch, reset), turns green by itself, and
  ends with a 5-second test recording of both sources.
- `sonotwin-ctl doctor` prints the same checks and exits non-zero when one fails.

### Changed

- The popover replaces the permission dots with a button to the setup, and shows
  the app's real version.

## 0.3.1 — 2026-12-09

### Added

- `make install` puts the signed app in `/Applications` and launches it from
  there; privacy grants carry over because they follow the signature.
- Status reports the microphone and screen recording grants (`permissions`;
  `Permissions` in `sonotwin-ctl status`).

### Fixed

- Audio and transcript timestamps come from each buffer's capture timestamp
  instead of the moment it reached the app, so delivery jitter no longer
  shifts one source against the other.
- Words repeated where consecutive chunks overlap are dropped even when Whisper
  garbles the boundary (a few invented words first, or the cut word spelled
  differently), so lines no longer repeat half a sentence.

## 0.3.0 — 2026-12-09

### Added

- Status counts the chunks the transcription host kept rejecting
  (`transcription.skippedChunks`; `Skipped chunks` in `sonotwin-ctl status`).

### Changed

- An interrupted transcript resumes at launch with the host and language it
  recorded even when no transcription host is configured now.

### Fixed

- A source that resumes after a stall lines up exactly with the other in a
  mixed recording, placed by its capture time, instead of a buffer late.
- After a recording fails to start, status no longer shows the paths of the
  transcript session it discarded.

## 0.2.0 — 2026-12-09

### Added

- Live transcription rides out a transcription host that stops answering:
  status shows `reconnecting`, chunks are retried with backoff while the
  recording runs and the backlog catches up when the host returns. After a
  stop SonoTwin keeps trying for 2 minutes, then leaves the session for the
  next launch. A chunk the host keeps rejecting is skipped and listed in
  `session.json` (`skippedChunks`).
- While recording, status and the popover warn when a source has sent no audio
  for 2 s (`stalledSources` in the socket response).
- Status says why and when the last recording stopped (`stoppedReason`,
  `stoppedAt`; `Last stop:` in `sonotwin-ctl status`).

### Changed

- The transcription host must be a Tailscale IP (100.64.0.0/10), a `*.ts.net`
  name or localhost for plain `http`; other hosts, short names included, need
  `https`, so a typo cannot send audio in cleartext off the tailnet.
- Transcript lines arrive a few seconds after the speech instead of about 30 s:
  chunks are 10 s long every 8 s (2 s overlap) instead of 30 s every 28 s.
- A transcribed recording that starts successfully abandons an unfinished
  earlier session (lifecycle `abandoned`) and deletes its chunks instead of
  leaving them on disk; a start that fails leaves it resumable.
- A transcription resumed at launch uses the host and language it was started
  with, and skips silent chunks as the live session did.

### Fixed

- A recording never overwrites an existing file; `start` fails instead.
- A WAV interrupted by a crash or power loss plays up to the last 10 s instead
  of reading as empty.
- Disk-full or volume errors and the 6.2 h WAV limit stop the recording and
  are reported (`recordingError` in the socket response) instead of being
  ignored or crashing the app.
- When one source stops delivering in a mixed recording, the WAV keeps
  growing with silence in its place instead of stalling until stop, and memory
  no longer grows with the outage.
- The transcription server no longer uses whisper.cpp VAD, which dropped most
  of a 30 s chunk of continuous speech.

## 0.1.0 — 2026-12-09

### Added

- Menu bar app that records system audio, microphone, or both to a WAV file,
  with live level meters.
- `sonotwin-ctl` to start, stop and inspect recordings of the running app.
- Optional live transcription on a remote Whisper server, an always-on
  `whisper-server` on a Tailscale host installed with `remote/sonotwin-whisper`
  (no Whisper model is loaded on the recording Mac): microphone and
  system audio are transcribed separately into `transcript.txt` and
  `transcript.jsonl` next to the recording, with progress in the popover and in
  `sonotwin-ctl status`.
- Choice of the microphone, remembered across launches, with the device in use
  shown in the popover and in `sonotwin-ctl status`.
- Cancel for a transcription backlog (popover button, `sonotwin-ctl
  cancel-transcription`): the transcript keeps every chunk already transcribed
  and the session is not resumed on the next launch.
- If the transcription host does not answer within 3 s at recording start,
  SonoTwin records audio only and reports why.

### Changed

- Compact popover: transcription shown as one status line with collapsible
  details; permissions appear only when missing.
- `make build` signs with the local development identity by default, so
  macOS privacy permissions survive rebuilds.
- Transcription sends 30 s chunks (28 s stride, 2 s overlap), so each request
  fills one Whisper window; transcript lines arrive about 30 s after the
  speech. Silent chunks are skipped without inference.

### Fixed

- Stopping a recording no longer waits for the transcription backlog; the
  remaining audio is transcribed afterwards.
- Transcriptions interrupted by a crash or a quit resume on the next launch;
  quitting no longer waits for the transcription backlog.
- The spoken language is kept instead of being translated to English.
- Permission status refreshes after granting access in System Settings.
- A `--duration` limit applies only to the recording it was given for; later
  recordings without one no longer stop after the same time.
- When live transcription fails to start, status no longer reports the
  previous session's transcript as the current one.
- Words repeated between adjacent transcript segments are no longer dropped.
- Stereo and non-Float32 microphones are captured in their real format.
- A `sonotwin-ctl` command interrupted before its reply no longer terminates
  the app; relative `--output` paths resolve against the caller's directory.
- A start that fails halfway stops every source already capturing, and a
  second start while one is in progress is refused.
