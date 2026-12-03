# Privacy and storage

[Back to documentation](README.md)

## Recognition and network access

Whisper, GigaAM, Qwen3-ASR, and Parakeet run on your Mac after their selected
model files are installed. VoicePanel requests on-device recognition for Apple
Speech, including Apple live drafts, by default. If the selected language does
not support it, choose another language or a downloaded local engine. Disabling
**Require on-device recognition** allows the macOS Speech framework to use Apple
servers, depending on system availability.

Downloads contact GitHub and Hugging Face to retrieve model packages. Initial
source builds also download pinned binary frameworks. The downloadable local engines
do not send audio or transcript text to a hosted transcription service.

## Optional output script

Advanced → Output Script is experimental and disabled by default. Enabling
a user-selected executable requires explicit trust confirmation for the displayed
path and arguments. Approval is rejected if the command has changed. It receives
completed transcript text on stdin and may access your files or network; it
is not sandboxed. No hosted provider is built in. Changing the command
revokes approval and cancels an active script. Only enable trusted code, including future changes at the
configured path. The app supplies no audio and does not log script content.
Changed output opens the editor for review before clipboard delivery, with
the pre-script text restorable for the current result. History retains the
pre-script result until a successful explicit Copy. Closing the review without
copying retains the original; Restore Original resumes ordinary editing.
No additional original record is persisted.

## Optional vocabulary correction review

Off by default. When enabled, VoicePanel keeps the current presented result
in memory for explicit review of edits in its own transcript editor. Only
an individually approved alias and canonical term are added to the existing
local vocabulary replacement preferences. These preferences are not encrypted
history: do not approve sensitive terms. The review baseline and pending
proposal are discarded on session reset, result dismissal or opt-out.
A changed script result disables vocabulary learning for that result,
including after Restore Original or acceptance. No other application
or focused field is read, and no context is transmitted.

## Audio

Normal microphone sessions, imported audio, and benchmark samples are processed
in memory. Imported source files are not modified. Source audio retention in
encrypted history is optional and off by default.
Benchmark JSON exports omit sample audio but may contain recognized text,
reference text, microphone and Mac information, and notes you entered.
For verified PCM WAV benchmark fixtures, the export may also contain the
source file's SHA-256 checksum. Verification reads the same bounded in-memory
bytes used for decoding and does not create an audio copy on disk.

Both **Keep microphone open between dictations** and its optional pre-press
buffer are off by default. When enabled, the existing microphone can remain
open for 10 seconds after a normal raw recording stop when voice processing is not requested (checked by the 250 ms
liveness timer). Without the second opt-in, idle PCM is discarded immediately.
With pre-press buffering enabled, a bounded in-memory ring retains recent PCM
and only up to 200 ms before the next accepted hot-key press is included in
recognition, plus any buffered audio after the press. The ring is cleared on
expiry, cancellation, input change, sleep/wake, permission loss, disable, and
quit. Idle ring PCM is never sent to debug-recording or history-audio callbacks
or written to disk. Ring-adopted audio is recognition-only, including audio
buffered after the press but before capture ownership transfers. Debug WAV and
encrypted history retry audio may therefore omit the opening of a warm
recording. Delayed live buffers are also sliced at the request time before recording callbacks; text produced from explicitly included pre-press audio is
handled like other dictated text.

**Save microphone recordings for debugging** is off by default. If enabled in
the audio debugging section of History settings, each microphone recording is
saved as a continuous 16 kHz mono WAV, including pauses, under:

```text
~/Library/Application Support/VoicePanel/Debug Recordings/
```

These files are **not encrypted**. Transcript retention, deletion, and preference
reset do not remove them. Disable the option after debugging and delete any
unneeded files yourself. Imported source audio is not saved by this option.

## Transcripts and history

History storage defaults to encrypted with seven-day retention. The app encrypts
transcript text and metadata before writing history to disk. Its encryption key
is stored in macOS Keychain. Opening the history window requires Touch ID or the
Mac login password. Pinned entries are excluded from automatic cleanup.

Choose no storage to keep future transcripts only in the current result session.
Delete existing entries separately if you want to remove previously saved
history. Resetting preferences preserves history and downloaded models.

### Optional encrypted source audio

Enable **Retain encrypted source audio** in History settings to save normalized
16 kHz mono source audio for successful dictations and imported files with saved
transcripts. Source audio is encrypted with the corresponding history key and
stored separately from transcript checkpoints; no unencrypted temporary WAV
file is created. The encrypted files include the record ID and key generation
in their filenames, and have a maximum of 32 MiB per recording and 256 MiB in
total (including recovery archives). If a limit is exceeded the transcript is
still saved, but the audio is not retained. Turning the option off stops new
audio retention without deleting previous audio.

Playback and retry require unlocked history. Retry uses the current recognition
model and creates a new transcript only after successful completion, without
replacing the original. Cancelled or failed retries do not create new entries. Select a
different model in Settings before retrying. Raw recognition text is retained
for audio-enabled sessions and explicit retries, along with the final text and
recognition model/profile metadata. Existing retention and pinning apply to
the saved audio; deleting a transcript deletes its retained audio. Inaccessible
recovery archives retain their audio under the original key until recovered
or deleted with history. During recovery, audio is re-encrypted with the new history key before the old
ciphertext is deleted. Interrupted recovery can be retried without losing the
recovered audio.

## Application profiles

Optional application profiles use only the foreground application's bundle ID
at recording start. Configured mappings and vocabulary are stored as ordinary
local preferences; no window content, website URL, or document text is read.
Global preferences are not modified when a profile is selected.

## Clipboard

Automatic completion and Copy place transcript text on the macOS clipboard.
Optional automatic paste requires Accessibility permission only when used; it
checks the foreground application identity and sends Command-V, never Return.
Paste & Restore holds clipboard representations temporarily in memory. The
optional paste-last shortcut retains the last successful dictation in memory
for the current app session, independently of encrypted history.
Once copied, text is outside VoicePanel's encrypted history. Clipboard managers,
other applications, and system clipboard features may retain it independently.

## Local files

| Data | Location |
| --- | --- |
| Models, history, and optional debug recordings | `~/Library/Application Support/VoicePanel/` |
| Preferences | macOS preferences domain `io.github.dra1ex.VoicePanel` |
| Diagnostic log | `~/Library/Logs/VoicePanel/voicepanel.log` |
| Native crash reports | `~/Library/Logs/DiagnosticReports/` |
| History encryption key | macOS Keychain |

See [Local models](MODELS.md) for model subdirectories. Logs are intended to
exclude audio and transcript content, but error messages and native crash
reports can include local paths or system information. Inspect logs, benchmark
exports, screenshots, and audio before attaching them to a public issue.

## Optional LLM text naturalization

Disabled by default. Model downloads occur only when requested in Settings; the selected GGUF is verified against a pinned SHA-256. Inference is entirely local in a bundled llama.cpp process. Only the final cleaned interactive dictation is passed on stdin; no transcript is put in command-line arguments, logs, network requests or temporary files. No audio, screen context, history or dictionary contents are sent to the helper. There is no model server or HTTP inference endpoint. The process is stopped on cancellation or deadline. Only the model weights are retained between requests; each dictation uses a new inference context, which is destroyed before returning the result. The configurable idle policy releases the process and model memory. Changed output is not delivered automatically or persisted as the accepted transcript before review.
