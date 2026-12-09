# Changelog

## [0.17.1] - 2026-12-09

### Added
  * Manual "Check for updates" button in the main panel (next to Settings, transforming into the update indicator when a release is available) and next to the version in Settings.

### Fixed
  * Enable native macOS tooltips reliably on hover in the menu bar panel without requiring prior window focus.

## [0.17.0] - 2026-12-08

### Added
  * Lightweight in-app auto-updater: subtle menu bar badge dot, update-only pill in the main panel, instant update popover with Release Notes and one-click Update & Restart, per-version dismissal, and safe atomic swap with rollback.

### Fixed
  * Bound waiting for a stalled required input so healthy audio keeps saving instead of hitting the retention limit.
  * Keep live silence threshold changes synchronized between auto-pause and auto-stop.
  * Drain pending audio handoff chunks and revalidate before firing silence auto-stop.
  * Report conservative capture-loss overflow bounds separately from exact missing-audio durations.

## [0.16.0] - 2026-12-08

### Added
  * Automatically stop and cleanly save recordings after a configurable period of silence or manual pause (default 30 min, configurable in Settings → Silence Detection), with a dismissible inline notice.

### Changed
  * Enable silence auto-pause by default.

### Fixed
  * Preserve recordings on capture loss and make audio sample handoff lock-free.

## [0.15.0] - 2026-12-03

### Changed
  * Update FluidAudio and improve live transcription reliability.
  * Refine recording name autocomplete.

### Fixed
  * Reduce idle CPU use when the menu bar panel is closed.
  * Improve audio preservation across recording, pause, resume, and source timing changes; report detected missing audio.
  * Correct capture clock drift and reduce audio handoff contention.
  * Protect finalized recording edits and avoid overwriting existing recordings.
  * Detect microphone device stream changes and stabilize recording name input.
  * Filter silent spans from split-channel diarization.

## [0.14.2] - 2026-10-09

### Changed
  * Diarize local microphone and remote system channels independently for split-channel recordings.

### Fixed
  * Preserve microphone diarization when the system channel contains no speech.
  * Keep unsupported diarization engines on the full mixed audio instead of isolating only the system channel.
  * Remove unassigned speaker profiles and merge near-identical profiles after speaker re-verification.

## [0.14.1] - 2026-10-06

### Changed
  * Show post-recording transcription controls immediately and keep Transcribe disabled until the recording is ready.
  * Keep the menu bar panel and transcription popovers anchored to the active display as recording state changes.

### Fixed
  * Keep capture waveform bars, selection, and handles on the same timeline while the buffer fills and resizes.
  * Disable recording renaming during transcription so progress and cancellation controls remain attached to the active recording.

## [0.14.0] - 2026-09-25

### Added
  * Choose whether to skip, configure, or automatically start transcription after recording.
  * Load more recent recordings as needed instead of limiting the list to the first ten.
  * Blur recent-recording filenames for privacy while presenting or sharing the app.

### Fixed
  * Keep waveform capture handles aligned after recording begins.

## [0.13.1] - 2026-08-20

### Added
  * Show progress while applying recording edits and across the complete transcription job.

### Fixed
  * Harden editable recording boundary handling and audio edit lifecycle/concurrency.

## [0.13.0] - 2026-07-25

### Added
  * Adjust manual pause boundaries with independent Out and In handles, including trimming the previous segment and backfilling buffered audio before resume.
  * Adjust visible boundaries of the latest finalized recording with explicit Apply and Cancel actions.
  * Indicate when an existing transcript is older than edited audio without automatically re-transcribing.

### Changed
  * Keep the visible recording tail editable until it scrolls out of the capture window.
  * Apply finalized recording edits through verified, transactional WAV and M4A replacement.
  * Run component and regression coverage through Swift Package Manager.

## [0.12.1] - 2026-06-18

### Fixed
  * Make hover affordances visible on compact recording setting labels in the main panel.

## [0.12.0] - 2026-06-17

### Added
  * Per-device USB input controls for channel selection and input gain, including mono channel picking for multi-channel devices.
  * Voice Isolation detection with a warning and quick access to the macOS Mic Mode picker when recording.
  * Compact, clickable recording settings in the main panel for buffer duration, file format, and quality.
  * Diarization accuracy test harness and speaker re-verification pass for improving speaker attribution.
  * Generic CoreAudio USB capture diagnostic target for isolating USB device behavior.

### Changed
  * Reworked microphone capture around AUHAL with an IOProc fallback, lower-latency sample handoff, and safer real-time callback behavior.
  * Preserve incoming stereo system audio in mixed recordings, and downmix sources only when writing split-channel recording files.
  * Skip automatic live transcript and post-recording transcription for USB inputs that look like instruments or audio interfaces.
  * Replace the expected speaker count dropdown with compact quick-pick buttons.
  * Raise the default diarization minimum segment duration from 0.1s to 0.5s.

### Fixed
  * Fix USB instrument capture reliability for class-compliant USB audio interfaces, with a warning when macOS Voice Isolation may still suppress non-voice input.
  * Fix stereo-mode recordings becoming dual-mono because system audio capture was created as mono.
  * Fix per-device dB gain editing so partially typed values are not immediately overwritten.
  * Fix speaker preview playback when all candidate segments are short.
  * Clamp invalid or out-of-range samples before writing audio files.

## 0.11.0

- Fix recording appearing to stop on its own during a meeting. A live transcript error was overwriting the recording state, making the UI show "not recording" while audio continued writing to disk — but the file couldn't be finalized cleanly.
- Fix potential crash when system audio capture teardown races with a device-change restart. Both paths could destroy the same CoreAudio objects simultaneously. Teardown is now serialized with a lock.
- Fix silent audio loss when pausing a recording on a full disk. Write errors during the pause flush were swallowed instead of being reported when the recording stopped.
- Handle SIGTERM/SIGINT to finalize recordings before exit, so killing the process no longer produces corrupt M4A files with missing headers.
- Fix potential deadlock in transcript socket broadcast when cleaning up disconnected clients.

## 0.10.1

- Prompt to download transcription models on first launch instead of requiring users to find the option in Settings.
- Show model download button in the main panel when models aren't installed, so it's clear why transcription is unavailable.
- Auto-enable transcription after downloading models for the first time.
- Fix Settings window appearing behind the menubar panel.
- Fix recent recordings not appearing on fresh install. The recordings directory wasn't created until the first recording, so the file listing and directory monitor both silently failed.
- Show version number in Settings.
- Add install/update script (`install.sh`) for unsigned builds.

## 0.10.0

- **Live transcript** — real-time streaming transcription displayed in a dedicated window. Uses sliding-window ASR with tunable chunk size, lookahead, and confirmation threshold. Includes hypothesis (in-progress) word display that updates as speech is recognized.
- **Remote control socket** — Unix domain socket at `/tmp/ripcord-transcript.sock` for external tools to receive live transcript JSONL and send commands. Supports replay-on-connect so late joiners get recent history.
- **Video file transcription** — transcribe audio from video files (MP4, MOV, AVI) in addition to audio formats.
- **Speaker identity persistence** — speaker voice profiles are saved across transcriptions. When a known speaker appears in a new recording, they're automatically matched. New speakers get similarity-ranked name suggestions from existing profiles.
- **Appearance theme override** — choose between System, Light, and Dark themes in Settings.
- Fix mic capture blocking meeting apps (Zoom, Teams, etc.) from initializing their audio pipeline. The system capture aggregate device was triggering Voice Isolation exceptions in VPIO — resolved by disabling auto-start on the aggregate.
- Fix live transcript window not reconnecting when the stream is toggled off and back on.
- Fix data race in live transcript where system and mic consumer tasks could corrupt shared state.
- Fix socket server closing file descriptors before cancelling their read sources, risking use-after-close on recycled FDs.
- Fix speaker name suggestion dropdown staying open after selecting a name.
- Fix popover panels (speaker naming, transcription config) being translucent when the main window is opaque.
- Fix live transcript toggle being disabled during file transcription — it uses independent ASR instances and doesn't conflict.

## 0.9.1

- Fix mic capture blocking other apps' audio negotiation. CoreAudio listeners now run on dedicated serial queues with debouncing, so events like AirPods connecting during a Zoom call produce a single clean restart instead of cascading teardown loops.
- Fix transcribe buttons vanishing while a transcription is in progress — they now stay visible but disabled.
- Cancel an in-progress transcription by hovering the progress spinner to reveal a stop button.

## 0.9.0

- Pause and resume during recording. Press Pause to suspend capture without ending the session — the waveform keeps rolling and new bars turn orange to show the gap. Resume picks up where you left off. Cmd+Shift+O cycles between recording and paused; Cmd+. stops from either state.
- Continuous waveform that never resets. The rolling 100-bar display stays live across all states — buffering, recording, paused, and after stopping. Bars are color-coded: blue for the capture window, red for recorded audio, orange for paused sections, and dimmed red/orange for prior recordings as they scroll off.
- Lower the minimum capture lookback from 30 seconds to 5 seconds

## 0.8.1

- Fix stereo and mic toggles being vertically misaligned in the mic row

## 0.8.0

- True stereo recording: split system audio into the left channel and mic into the right, so you can isolate or remix sources after the fact. Toggle between split and mixed modes from the mic row or Settings.
- Stereo icon lights up blue/green when both channels are actively recording, and level meters always show two bars to reflect the current mode

## 0.7.5

- Fix new recording appearing with the previous recording's metadata. The directory monitor was racing with recording finalization — inserting a stale entry before the file was fully written.

## 0.7.4

- Fix Zoom (and similar apps) causing a beachball and mic indicator flashing when joining a meeting. Ripcord was restarting its audio capture too aggressively during other apps' audio negotiation — concurrent CoreAudio operations were contending on a system-wide lock.

## 0.7.3

- Rewrite audio capture pipeline for improved stability
- Fix microphone capture failing on AirPods and other Bluetooth headsets
- Improve audio stability when switching devices during a session

## 0.7.2

- Fix microphone access flickering on audio device changes (e.g. plugging in headphones)

## 0.7.1

- Fix rename text field not accepting spaces (was nested inside a Button)
- Auto-focus rename text field when entering rename mode
- Watch output directory for external changes and update recent recordings list

## 0.7.0

- Apply recording name as post-recording rename instead of baking into filename at start
- Tint menubar icon red while recording
- Add parameter sweep command for diarization tuning
- Add diarization benchmark suite with AMI and VoxConverse datasets
- Add compress command to transcode benchmark WAV files to M4A
- Make prepare command idempotent
- Fix stereo detection: check .m4a and .wav separately with OR logic
- Fix sweep output: print per-file progress with flush for parallel workers

## 0.6.1

- Fix dark mode: replace hardcoded white TextField backgrounds with system color
- Simplify expressions and deduplicate helpers across codebase
- Narrow JSON types from Codable to Encodable
- Optimize interleave buffer allocation on audio write path

## 0.6.0

- Add recording naming, renaming, and customizable file prefix
- Fix recording row layout: independent tooltips and popover anchoring
- Consolidate SRT/VTT timestamp formatters into a single function
- Use OutputFormat.allCases for transcript file detection

## 0.5.0

- Heal split sentences at speaker boundaries in diarization pipeline
- Add sentence-aware segment grouping to diarization merge pipeline
- Persist recording waveform across popover close/reopen

## 0.4.0

- Expose all FluidAudio diarization parameters in UI
- Remove device change listener from SystemAudioCapture
- Fix audio resource leak on quit and config change restart loop
- Print output file path before transcription starts

## 0.3.0

- Start audio capture at app launch instead of waiting for first panel click
- Replace manual NSPanel with native SwiftUI Settings scene

## 0.2.0

- Live waveform and level meters during buffering and recording
- Mic device selection from the menubar
- Capture duration scrubber to select how much buffer to keep
- Silence auto-pause with configurable threshold and timeout
- Transcript format selection (txt, md, json, srt, vtt)
- Filler word removal
- Re-transcribe recordings with different settings
- Transcribe external audio files
- Fix diarization boundary bleed with snap-to-pause heuristic and config tuning
- Fix re-transcribe overwriting previous transcripts

## 0.1.0

- Initial release
- Retroactive circular buffer (1–15 min)
- System audio + microphone capture
- WAV and M4A output with configurable quality
- Built-in transcription with speaker diarization
- `transcribe` CLI for batch transcription
- Global hotkey (Cmd+Shift+R)
- Launch at login
