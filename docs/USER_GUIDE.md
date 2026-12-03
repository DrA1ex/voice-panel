# User guide

[Back to documentation](README.md) · [Download VoicePanel](https://github.com/DrA1ex/voice-panel/releases/latest)

## First launch

VoicePanel requires macOS 14 or later. Download `arm64` for an Apple Silicon Mac
or `x86_64` for an Intel Mac. Check **Apple menu → About This Mac** if you are
unsure. Drag VoicePanel from the disk image to Applications and open it there.
The app appears in the menu bar without a Dock icon.

Version 1.10.0 is ad-hoc signed and is not notarized by Apple. If macOS blocks
it, follow [the installation troubleshooting steps](TROUBLESHOOTING.md#macos-blocks-the-app).

Allow Microphone access. Apple Speech and Apple live drafts also need Speech
Recognition access. These permissions can be changed under **System Settings →
Privacy & Security**. A downloaded local engine does not need Speech Recognition
permission to produce its final transcript.

## Choose your setup

Open **Settings → General**, choose your microphone and language, then choose an
engine. Apple Speech needs no VoicePanel model download and defaults to requiring on-device
recognition support for the selected language. Disabling **Require on-device
recognition** permits macOS to use Apple servers. Whisper offers a wide range of
local multilingual models; GigaAM targets Russian; Qwen3-ASR and Parakeet offer
additional multilingual options.

Local engines download their selected model on first use. Use **Manage Installed
Models** to view download progress, install, remove, or preload model files.
Choose a smaller model if startup or processing is too slow on your Mac.
[Local models](MODELS.md) explains model sizes and compute modes.

Select a recognition profile:

| Profile | Purpose |
| --- | --- |
| Vanilla | Simple baseline with energy-based speech detection |
| Balanced | General use with moderate phrase boundaries |
| Quality | More audio context and longer phrases |
| Low Latency | Faster feedback with shorter chunks |
| Unsaved | Your customized settings, which can be saved as a named preset |

Choose Quiet, Balanced, Noisy, or Custom for your microphone environment.
The environment controls speech detection; the profile controls how phrases
are prepared for recognition. Start with a built-in profile before adjusting
[advanced recognition tuning](RECOGNITION_TUNING.md).

When macOS voice processing is requested, microphone linger is unavailable, including for a raw fallback session. Optional microphone linger (10 seconds) and pre-press capture (up to 200 ms before the next hot-key press) are separate, disabled-by-default General settings. Linger may reduce startup delay for repeated dictations, but keeps the microphone active and may affect battery or Bluetooth routing. Pre-press audio is buffered only while that microphone is already open; see [Privacy](PRIVACY.md#audio) for storage details.

## Record and review

## Quick start

The default shortcut is `Control + Option + Space`.

1. Hold the shortcut and begin speaking. After microphone permission is available, VoicePanel opens the microphone immediately, even while a local model or voice detector is still preparing.
2. Audio captured during preparation is buffered. The first second is always included; longer preparation audio follows **Workflow → Include audio captured while preparing**, which is enabled by default.
3. Release the shortcut when you finish. VoicePanel keeps capturing for the configurable release tail, including while the recognizer or VAD is still preparing; the default is 300 ms. An optional adaptive release tail waits for fresh quiet audio after release (200–600 ms, with up to 100 ms of delivery grace). A second press during either interval continues the same recording.
4. Wait while the remaining audio is processed.
5. VoicePanel copies the final text or opens it for review, according to your settings.

Diagnostic and recovery commands stay out of the normal menu. Hold **Option** before clicking the VoicePanel menu-bar icon and keep it held until the menu opens to reveal **Use Apple Speech (Recovery)**, **Open Logs Folder**, and **Reset Settings and Quit…**. This does not require a special first launch.

You can also start and stop a longer recording from the menu-bar menu. Open
**Settings → General** to choose the microphone, environment, recognition profile,
engine, model, language, compute mode, Live Draft, and local model files. Use
**Performance Testing** to benchmark models or validate the complete recognition pipeline; low-level speech tuning
remains under **Advanced**.

## More recording workflows

### Push-to-talk from any app

Use the global shortcut for a quick phrase, message, or prompt. Recording lasts
only while the shortcut is held, unless you latch the panel into manual-stop
mode.

### Menu recording

Choose **Start Recording** from the menu-bar menu when you do not want to hold a
shortcut. Choose **Stop Recording** when finished.

### Review before copying

VoicePanel can open the full transcript editor instead of closing immediately.
The text remains editable before you copy it elsewhere.

### Transcribe an existing audio file

Choose **Transcribe Audio File…** from the menu-bar menu, or drop an audio file onto the compact panel or full transcript window. VoicePanel converts supported AVFoundation formats to 16 kHz mono PCM, applies the active VAD and segmentation profile, processes the resulting chunks sequentially, and presents one editable final transcript. Long imports show whole-session chunk progress and an estimated remaining time in both transcript surfaces, and can be cancelled at any stage. Transcript callbacks and automatic scrolling are coalesced so opening the full transcript window does not overload SwiftUI during large files. Imported source audio is not retained.

### Compare local models

The **Performance Testing** tab follows a two-column layout: a fixed sample/result card on the left and scrolling benchmark controls on the right, with the stage selector and run actions in one toolbar. Record one sample for up to 30 seconds without loading a model, play or stop playback from the same control, and reuse it while changing test parameters. **Model Benchmark** compares engines, models, compute modes, model-side inference settings, and optional Whisper context reuse between chunks. **Pipeline Validation** reuses the selected benchmark model and overlays the original waveform with VAD speech, possible pauses, excluded silence, accepted chunk windows, VAD switches, and exact cut reasons. The latest transcript wraps inside the sample card; older runs remain collapsed at the bottom and restore their complete model-and-pipeline setup when selected. Changes affect normal recording only after **Save as Active Setup** is pressed. Optional reference text adds WER/CER scoring, and JSON export includes Mac, microphone, profile, environment, room notes, and benchmark context settings. Recorded audio remains in memory and is never exported.

### Search previous transcripts

Encrypted history can retain transcripts for a configurable period. Opening
history requires Touch ID or the Mac login password. History can also be
disabled completely.


## Panel and appearance

Choose Compact, Medium, or Large to control the recording panel size. App windows
and the recording panel have independent System, Light, and Dark appearance
settings. Choose Above Dock, Screen bottom, Screen center, or Below menu bar in Workflow. Optional Fast panel animations shortens panel transitions to 50 ms and reduces completion feedback delays; normal animations remain the default. The waveform and input level show microphone activity; processing feedback indicates that final recognition is still running.

Live Draft can show provisional text while a local engine prepares the final
result. Draft words may change and final text may arrive after you stop. Apple
live drafts need Speech Recognition permission; a supported local draft model
is another option. See [Local models](MODELS.md).

## Completion and clipboard

Shortcut recordings and menu recordings have separate completion preferences.
Choose automatic copy for quick dictation or a result window when you want to
review the text first. Final transcripts can be edited before copying.
Copying replaces the current clipboard content. Optional Paste and Paste & Restore
for shortcut recordings send Command-V to the application active at recording
start, only if it is still foreground and Accessibility permission is granted.
Otherwise the result is copied. If writing the clipboard fails, the result stays
available for review. A sent paste is not an acknowledgement from the target app.
Restore attempts to preserve the previous clipboard
(including non-text data) without overwriting subsequent clipboard changes. If
an item cannot be safely snapshotted (for example a file promise), or its
combined representations exceed 64 MiB, the result opens for review rather
than replacing that clipboard. Chromium versions 155
and 156 use Copy because of a known clipboard race; VoicePanel does not emulate
typing or send Return. The
optional Control-Option-Shift-V shortcut pastes the last successful dictation
from this app session and attempts clipboard restoration. It is off by default.

## Application profiles

In Workflow settings, choose an application or add its macOS bundle ID (for example
`com.apple.TextEdit`). Choose a built-in or saved recognition preset, optional
vocabulary override, and shortcut/menu completion preferences. Global inherits
the corresponding normal preference. Missing apps and deleted presets use the
global profile; a blank explicit vocabulary override supplies no vocabulary.
Vocabulary follows the existing recognizer support and profile vocabulary toggle.

VoicePanel resolves these choices once, before model preparation. Switching
applications while recording does not change the active session. Global
preferences, backend, and selected model are not modified. Audio imports and
microphone tests use global settings.

## Vocabulary replacements and formatting

In Advanced → Vocabulary Replacements, add, edit or remove pairs of recognized phrases and canonical replacements. Existing mappings and learned corrections use the same local storage format. Spoken formatting is opt-in and accepts natural English and Russian commands: `comma`, `new line`, `open quote`, `close quote`, `запятая`, `точка`, `новая строка`, `новый абзац`, `пункт списка`, `открыть кавычки`, `закрыть кавычки`, `подчёркивание`. The old prefixes remain accepted. Ordinary mentions of command words may be converted when enabled; literal quoted spans, technical tokens and ambiguous numeric punctuation remain protected; ordinary speech around them can still be formatted. Unbalanced quotes and ambiguous code operators keep the conservative whole-input fallback. The final model's automatic punctuation beside a spoken punctuation command is replaced by the command. Optional hesitation removal uses whole-word matching, removes adjacent filler commas/ellipses, preserves line breaks, and transfers sentence-initial capitalization. Only hesitation sounds are removed; lexical filler phrases, discourse markers and repetitions are retained. Optional LLM naturalization is a separate final-text feature. English fillers such as `um`, `uh`, `er` and `ah` apply only to an English dictation language; Russian sounds such as `э`, `эм` and `эээ` apply to Russian and automatic mode. Other configured languages retain their words. Spoken commands also accept paired English `quote … unquote` and Spanish formatting/symbol aliases, preserve repeated explicit symbols, and absorb model punctuation beside commands. Paired commands also accept open/close parenthesis and открыть/закрыть скобку; nested spoken pairs are not interpreted as a full grammar. A standalone line/paragraph command and boundary line breaks are delivered in the opt-in formatting mode. A filler-only result produces no text, bypasses neural correction and output scripts, and does not create a history checkpoint or final record. An earlier meaningful recovery checkpoint is preserved. Both passes run on the final transcript, not the Apple Speech draft. Explicit vocabulary replacements run afterwards so canonical dictionary values are not interpreted as new commands.

### Recognition safeguards

When hallucination protection is enabled, valid PCM containing only digital silence (at most one 16-bit quantization step) is skipped before local decoding. With explicitly analyzed VAD silence, quiet microphone noise lasting at least one second is also skipped. Known artifact phrases in a timed segment outside the VAD speech interval can be rejected using high no-speech confidence or a mostly quiet interval with only brief transients. Missing or conflicting speech evidence is not treated as silence. The Whisper diagnostic records zero inferences and clears boundary continuity; the offline ONNX/GigaAM engines complete skipped chunks normally. Long periodic output tails are reduced to the useful prefix and one copy of the repeated block. The conservative repetition thresholds follow the stop bar of Hex's pinned transcribe.cpp; VoicePanel applies them after decoding, using actual Whisper lexical token IDs when available and byte-exact transcript evidence agrees, otherwise verified token text or whole words. GigaAM and local ONNX filter independently decoded fragments before merging, so a rejected quiet tail does not erase preceding real speech. This is not a native decoder stop and cannot restore speech the decoder failed to recognize. Whisper's native abort callback is reserved for cancellation, its logits callback does not provide an explicit partial-output stop result, and its maximum-token parameter is per segment; the offline ONNX APIs used here do not report a reliable generation-budget stop. Native early stopping or changing decoder token budgets requires separate engine-specific validation. Short intentional repetitions are retained. The weaker generation-budget rule is not used without reliable stop evidence. Existing acoustic and implausible-rate guards remain active; subtitle-credit phrases are only rejected with low-signal evidence, never simply because the words match.

Behavioral reference: [Hex filler words](https://github.com/anomalyco/hex/blob/079cc661152891a249fb88d628f656fe0eafb382/src/dictation/filler_words.rs), [spoken formatting](https://github.com/anomalyco/hex/blob/079cc661152891a249fb88d628f656fe0eafb382/src/dictation/spoken_formatting.rs), [spoken symbols](https://github.com/anomalyco/hex/blob/079cc661152891a249fb88d628f656fe0eafb382/src/dictation/spoken_symbols.rs), and its [pinned repetition guard](https://github.com/anomalyco/transcribe.cpp/blob/762cd9f9df42975a91a2690012fa12c3f34d2528/src/transcribe-repetition-guard.h).

## History

By default, history is encrypted and retained for seven days. Open History and
use Touch ID or your Mac login password to unlock it. Search, copy, edit, pin,
or delete previous transcripts. Pinned transcripts are excluded from automatic
retention cleanup. Change retention or disable storage in History settings.
Disabling storage does not automatically delete existing entries.

Read [Privacy and storage](PRIVACY.md) for local data locations, debug recordings,
and what to inspect before sharing a diagnostic report.


Optional **Retain encrypted source audio** in History settings saves encrypted
source recordings (off by default). Unlock History to play a saved recording or
retry it with the current recognition model. To retry with another model, select
it in Settings first. Retry creates a separate transcript and preserves the
original. See [Privacy and storage](PRIVACY.md#optional-encrypted-source-audio)
for storage limits and deletion behavior.

## Help and feedback

Use [Troubleshooting](TROUBLESHOOTING.md) for permissions, downloads, shortcuts,
and recovery startup. Report reproducible problems in
[GitHub Issues](https://github.com/DrA1ex/voice-panel/issues), including your
macOS version, Mac architecture, VoicePanel version, engine, and model. Use
synthetic speech when demonstrating a problem and inspect any attached files
for personal information.

## Experimental microphone processing

**macOS voice processing (experimental)** is off by default. It enables the system's duplex voice-processing unit independently of ASR and can expose Voice Isolation where supported. If the selected processed input cannot start, VoicePanel falls back to raw input for that session. With Bluetooth playback, VoicePanel skips the duplex graph before opening it and uses raw input, showing a warning. A failed processed route is remembered until a different input/output route is used or Voice Processing is toggled. This avoids known graph startup interruptions but does not provide Apple Voice Isolation over Bluetooth playback. Automatic microphone selection prefers built-in or other known physical hardware over a Bluetooth default; explicit microphone selections are respected, and Bluetooth is used if no alternative is available. The system defaults are never changed. Performance Testing sample capture continues to use raw input.

## Optional LLM text naturalization

Advanced → LLM Text Naturalization (Experimental) is off by default. Choose Fast (Qwen3 0.6B, 397 MB), Balanced (Qwen3 1.7B, 1.11 GB, default), or Quality (Qwen3 4B, 2.50 GB). All three use Q4_K_M GGUF quantization. Download the selected model explicitly, then enable the toggle. Models are SHA-256 verified and stored in Application Support; they are not included in the DMG. You can remove a model from the same section. Switching models disables naturalization until you enable it again.

The bundled llama.cpp helper uses Metal on Apple Silicon and CPU on Intel. It runs locally, without Ollama or a server, and uses non-thinking greedy generation. The model loads on the first eligible request and is reused with a fresh context for every dictation. The eight-second budget includes cold loading. The **Unload model when idle** picker offers Never, 15 seconds, 1 minute (default), and 30 minutes. The idle time starts after inference finishes and restarts after each subsequent request. Changing the idle setting recalculates the deadline from the last completion. Disabling naturalization, switching or removing the model, enabling an output script, or quitting releases the loaded model regardless of the idle setting. Missing models, unavailable helper, cancellation, timeouts and rejected or truncated generations preserve the original.

Only completed interactive dictations are eligible, after deterministic cleanup and pronunciation replacements. Live previews, imported files, the local transcription API, incomplete results and dictations with an enabled output script do not use this stage. It attempts to remove contextual filler phrases, abandoned starts and unnecessary repetitions without adding or reordering words. The conservative guard rejects substantial deletions, changes to protected terms, numbers, technical/quoted spans, negation and significant punctuation. Changed output opens the full transcript for review; Copy & Close accepts it, Restore Original returns to the pre-LLM text. History retains the original until acceptance. Semantic preservation is not guaranteed by a lexical guard. Model quality and latency need real-device evaluation in Russian and English.
