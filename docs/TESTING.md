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

## Reproducible ASR regression fixtures

The optional fixture tools require Python 3 and eSpeak (or eSpeak NG) only
to generate test audio; the application does not depend on either speech
synthesizer.

```bash
python3 scripts/internal/test-asr-fixtures.py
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
duplicates; an empty reference instead reports words emitted over silence.
The script verifies the local audio checksum and the report reference. It
cannot prove which WAV the app imported; record the checksum in report notes.

The optional report `benchmarkTiming` separates audio analysis, model
preparation (which can include cache lookup), and individual offline passes.
Pass processing includes the inference path and applicable finalization;
`firstAcceptedChunkDuration` measures the first accepted recognition result
after pass start, not a user-visible live draft. Missing events are null or
omitted; do not treat them as zero. The existing aggregate duration retains
its original definition for compatibility. Whisper boundary-matrix runs
without this instrumentation retain the old format.

For end-to-end live comparisons use monotonic events at first accepted PCM,
hotkey release (before any release tail), first nonempty user-visible text
and final transcript ready. Derive time-to-first-text from capture start and
release-to-final from release. Measure peak resident memory during the same
run and mean process CPU during a separate, fixed 30-second idle window with
the same model resident (record sampling interval and tool). Do not combine
these live metrics with offline benchmark timings. Live instrumentation
and real-device measurements remain outstanding; no baseline latency or
quality claim is established by the synthetic fixture checks alone.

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
