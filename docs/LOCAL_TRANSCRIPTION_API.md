# Local transcription API (version 1, implementation in progress)

The API is an explicit opt-in feature of the running VoicePanel app. No separate
recognition daemon, TCP listener, remote service, or automatic launch.

## Transport and credentials

The transport uses `/tmp/voicepanel-UID/api.sock` in a private runtime directory
(0700), with socket and credential files restricted to mode 0600, peer UID
verification and an exclusive listener lock. It rejects unsafe existing paths.
A fresh 32-byte random credential is generated when the listener is constructed.
The client reads its hex encoding from `api.token` in the private directory,
not a command-line argument.
The transport must reject unsafe pre-existing paths and disable/clean up on quit.

One request per connection. Each frame is a 4-byte unsigned big-endian payload
length followed by UTF-8 JSON. Requests are limited to 16 KiB, responses to 4 MiB.
Check the length before allocating/reading the payload. Read/write deadlines are three seconds per frame, and one accepted connection
is processed at a time with a bounded kernel backlog. Do not log credentials, file paths or text.

## Request lifecycle

Every request has version 1, credential, command, and requestID (UUID).
The submit command also has filePath (absolute path, at most 4096 UTF-8 bytes).
Status/cancel requests cannot specify a file path.

Submit validates authentication and input limits before admission. Only one
operation owns the existing TranscriptionCoordinator and its ASR engine. If a
user dictation, import, benchmark or local API request already owns recognition,
return busy without changing app state. A repeated submit with the same retained
requestID returns that job's status instead of running it twice.

Accepted jobs are polled with status. Cancel marks the job cancelling and requests
coordinator cancellation exactly once. Do not accept another job until the engine
has actually stopped. Stale callbacks for earlier job IDs are ignored.

Terminal outcomes are completed (with text), failed, or cancelled. No transcript
is returned after an accepted cancellation. The service keeps at most four
terminal results in memory for 60 seconds (pruned on a timer and requests) and
clears them when disabled. Bound file bytes (128 MiB), decoded 16 kHz samples
(30 minutes) and result text (512 KiB) before accepting or returning data.

## CLI and privacy

The client-only entry point is implemented in the existing VoicePanel executable,
without an NSApplication event loop or recognition runtime in the client:

```sh
VP=/Applications/VoicePanel.app/Contents/MacOS/VoicePanel
"$VP" --local-api transcribe /absolute/path/audio.wav
"$VP" --local-api submit /absolute/path/audio.wav
"$VP" --local-api status REQUEST_UUID
"$VP" --local-api cancel REQUEST_UUID
```

`transcribe` waits for the result, writes the transcript to stdout and attempts
cancellation on Ctrl-C (exit 130). `submit` prints a request UUID; poll with
`status` or cancel that UUID. Errors go to stderr with a nonzero exit status.
The CLI does not start the app or expose a listener.

The initial API supports files only. Dictation control is optional and is not
enabled until its user-consent and ownership contract is implemented. Use the
current recognition configuration without modifying persistent settings. Service
requests must not copy/paste, display a result editor, or create history entries
by default. Explicitly document any future opt-in side effects. Existing Apple
Speech on-device policy continues to apply.

Model preparation follows the existing interactive import policy: missing
selected ASR, optional neural VAD, and optional Russian correction models may
be downloaded and installed using the configured model managers. Enabling the
future service does not imply installed-only operation. No source audio or
transcript is included in those model downloads. Existing Apple Speech
permission and on-device availability requirements remain in effect. For
network-free operation, install the required models before accepting requests
and use a locally available recognition configuration. Cancellation retains
admission until preparation and inference actually terminate.

The socket transport, bounded input validation, decoded-sample limit, request
lifecycle, service adapter and CLI are implemented. The coordinator uses the
existing file-import executor and recognition engine, with a private per-request
transcript state that is never observed by windows. The public application state
only exposes a generic busy indication; admission currently requires an idle app
(no outstanding interactive result). Local requests bypass history, clipboard,
presentation and arbitrary output scripts. Ordinary cancellation and failure
cleanup retains the same recognition admission lease until the engine and
coordinator tasks terminate. The coordinator calls the merged, required
`RecognitionEngine.cancelAndDrain()` directly; there is no optional fallback.
The local result returns before output scripts or vocabulary review can run.

The listener is **not enabled** in the application yet. The benchmark runner
must use the coordinator's admission token through actual cleanup. Combined
native admission, cancellation, privacy and service lifecycle checks must pass
before exposing an opt-in listener.
There is no immediate-cancel or timeout-based substitute for native completion.
