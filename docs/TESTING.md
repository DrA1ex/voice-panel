# Testing VoicePanel

[Back to documentation](README.md) · [Building](BUILDING.md)

## Standard validation

```bash
./scripts/test.sh
```

This runs toolchain, source-contract, formatting, build-script, DMG-script, and
release-metadata checks; builds the platform-independent core checks; validates
the macOS application; and type-checks runtime bridges. The project uses the
`VoicePanelCoreChecks` executable for core regression checks rather than relying
on `swift test` alone.

The shared **VoicePanel validation** GitHub Actions workflow runs the same
command on macOS 15 for pull requests targeting `main` (including drafts),
pushes to `main`, and manual runs. Existing PRs can trigger it by updating
their branches after the workflow is merged. A passing run does not replace
manual microphone, Accessibility, model accuracy, or UI checks on supported
hardware.

When preparing changed Swift sources, format first:

```bash
./scripts/format.sh
./scripts/test.sh
```

For the combined release validation:

```bash
./scripts/release-check.sh
```

[Validation contracts](VALIDATION.md) lists the covered behavior and manual
checks. On non-macOS hosts, app-only checks cannot run and the core encryption
compatibility target needs system OpenSSL/libcrypto.

The native dictation clipboard checks use an isolated named NSPasteboard to
exercise real multi-item text/RTF/file/binary restoration, external change
protection, and empty clipboard restoration. They are part of the standard
suite; run them independently with `./scripts/internal/check-dictation-clipboard.sh`.
They do not post keyboard events or modify the user's general clipboard.

## Reproducible ASR regression fixtures

The optional fixture tools require Python 3 and eSpeak (or eSpeak NG) only
to generate test audio; the application does not depend on either speech
synthesizer.

```bash
python3 scripts/internal/test-asr-fixtures.py
python3 scripts/internal/test-asr-resources.py
python3 scripts/generate-asr-fixtures.py /tmp/voicepanel-asr
```

The generated manifest contains short and long English, Russian and mixed
utterances, plus silence, with literal reference transcripts, technical terms,
audio durations and SHA-256 checksums. Retain the same generated WAV files for
every variant; regenerating on a different eSpeak build or dictionary may
produce different audio. Synthetic voices are useful for repeatable smoke
tests and boundary checks, not representative of human dictation accuracy.
Add consented human recordings, different speakers, noise and pauses before
using results to change a default.

For each fixture:

1. Import the WAV in Performance Testing. Copy the manifest's reference
   transcript into Scoring & Report, including an empty reference for silence.
2. Run Model Benchmark and Pipeline Validation for the baseline and candidate
   with the same model, compute path, language, profile and audio. Change only
   the setting under investigation. Export JSON and record the commit, model
   version/checksum, Mac model, memory, OS, power state and fixture SHA-256.
3. Repeat with a freshly launched app and with an already resident model.
   Record the actual runtime residency; a fast preparation is not proof of
   a warm start. Run one timed benchmark at a time on an idle host.
4. Score technical terms and silence independently of WER/CER:

```bash
python3 scripts/score-asr-fixture.py /tmp/voicepanel-asr/manifest.json mixed-short report.json
```

Term recall counts case-insensitive, punctuation-normalized whole words or
phrases, capped at the reference occurrence count. Observed counts expose
duplicates; the explicit silence fixture instead reports words emitted over silence.
The script requires the manifest checksum, the actual local audio checksum,
and the report's sourceAudioSHA256 to agree, as well as the reference text.
The fixture generator normalizes once to mono 16 kHz PCM16 WAV with a
versioned integer interpolation; the manifest records the original rate.
Benchmark import verifies only canonical mono 16 kHz PCM16 RIFF/WAV of at
most 32 MiB. It hashes and parses the same in-memory bytes, without creating
a disk copy. Other formats and files outside the verification limit keep
the existing import path, with no verified hash. Older reports and microphone
recordings remain readable but cannot be scored as matched-file fixtures.

The optional report `benchmarkTiming` separates audio analysis, model
preparation (which can include cache lookup), and individual offline passes.
Pass processing includes the inference path and applicable finalization;
`firstAcceptedChunkDuration` measures the first accepted recognition result
after pass start, not a user-visible live draft. Missing events are null or
omitted; do not treat them as zero. The existing aggregate duration retains
its original definition for compatibility. Whisper boundary-matrix runs
without this instrumentation retain the old format.

Pipeline Validation snapshots the isolated performance setup's explicit pronunciation
replacements and applies them after built-in cleanup and optional SAGE correction.
Model Benchmark and the boundary comparison remain independent of dictionary
replacements. None of the isolated Model Benchmark, Pipeline Validation or
Whisper boundary comparison operations executes arbitrary output scripts. Report metadata
records whether filler removal, spoken formatting and replacements were enabled,
disabled, or excluded. Restore Setup restores known option flags; raw-mode and
legacy absent fields leave those local settings unchanged. Private mapping entries
are not exported or restored. Retain the same local dictionary and verify it
before reproducing a run with replacements enabled. Script consent and commands
are never restored by benchmark results.

Cancelling a benchmark invalidates its result generation immediately but keeps
its runner busy until the asynchronous operation returns. This includes native
work that cannot stop immediately. Shared coordinator admission additionally
requires the agreed coordinator lease and runtime drain integration; runner
completion alone is not proof that ordinary dictation has drained.

The optional `readyBeforePreparation` flag records the runtime manager's
readiness check just before preparation. True is evidence of a ready model;
false can also mean prewarming is in flight, not necessarily a cold process.
For process-cold runs disable preload, restart the app and confirm no earlier
model load. For warm runs reuse the same process, model and compute settings.

For live latency, launch the assembled app executable with opt-in diagnostics:

```bash
VOICEPANEL_ASR_BENCHMARK=1 /Applications/VoicePanel.app/Contents/MacOS/VoicePanel
```

This instrumentation observes normal hotkey dictation, not an isolated benchmark.
It preserves configured output-script behavior, including the script's execution
time when enabled. Disable output scripts for controlled live ASR timings;
record whether scripts were enabled when measuring the complete configured path.
Use the normal hotkey and inspect the completed recording's numeric metadata:

```bash
grep 'ASR live benchmark completed' "$HOME/Library/Logs/VoicePanel/voicepanel.log"
```

The events use monotonic process uptime. Capture start is the first positive
capture-duration metrics callback (not the hardware sample timestamp);
first text is the first nonempty applied presentation state, not a compositor
render measurement. Release is the hotkey release before any tail, cleared
when a new press resumes recording or the recording is latched. Final
completion is after transcript post-processing and before output delivery.
Readiness includes engine preparation, authorization/start, VAD and prepared
capture activation. Missing events are omitted. Only completed recordings
produce this line; count cancellations, errors and discarded recordings
separately. No audio or text is added to the diagnostic log by this feature.

For resources, find the app PID and sample it during the benchmark and during
a separate 30-second idle window with the same model resident:

```bash
python3 scripts/measure-asr-resources.py PID --mode benchmark --duration 60 --interval 0.25
python3 scripts/measure-asr-resources.py PID --mode idle --duration 30 --interval 0.25
```

Replace PID and benchmark duration with the actual process ID and a window
covering the entire run. The script samples process RSS (not GPU/system
memory or a true instantaneous peak), calculates mean CPU percent from
cumulative process CPU time, and rejects a process identity change.
100 percent is one fully used CPU core. Record the sampling window and
interval, ensure the process is idle for idle tests, and do not run
competing timed benchmarks. Do not mix live latency with offline timings.
Real-device ASR measurements are still outstanding; no baseline quality or
latency claim is established by the synthetic fixture and tool checks.

## UI regression suite

Full Xcode is required. Select its developer directory if Command Line Tools
are currently active:

```bash
export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
./scripts/test-ui.sh --quick
./scripts/test-ui.sh --full
```

Use `--test NAME` for an individual scenario or `--bootstrap` to diagnose the
XCTest host. The checked-in harness requires no project generator. Results are
written under `.build/ui-tests/`. Test fixtures use isolated preferences,
synthetic recognition, and temporary history. See [UI test documentation](../UITests/README.md).

## Manual checks

Use a synthetic phrase and a non-sensitive audio file to verify:

1. First launch, menu-bar startup, microphone permission, and Apple Speech permission.
2. Hold/release push-to-talk, menu start/stop, and cancellation while preparing.
3. Live drafts, final transcript, automatic copy, and editable completion.
4. Audio import through the picker and drag-and-drop, including cancellation.
5. Model download, integrity checks, switching engines, and recovery startup.
6. Encrypted history unlock, retention, pinning, and deletion.
7. Reusable benchmark samples, pipeline visualization, and JSON export.

Test each architecture on matching hardware. Cross-compiling Intel or running
it through Rosetta does not establish microphone reliability on an Intel Mac.

## Recording-panel screenshot fixture

The app can display synthetic recording text without opening the microphone.
Run an assembled app executable with isolated test preferences:

```bash
VOICEPANEL_UI_TESTING=1 \
VOICEPANEL_PANEL_PREVIEW=recording \
VOICEPANEL_PANEL_PREVIEW_PATH=/tmp/VoicePanel-recording-preview.png \
.build/release-apps/arm64/VoicePanel.app/Contents/MacOS/VoicePanel
```

The window is rendered to PNG and the app exits. The preview never captures
real speech. Other states are `processing`, `success`, and `error`. Adjust the
executable path to match your app output directory.
