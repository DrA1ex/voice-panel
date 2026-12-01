# Local transcription API (version 1, implementation in progress)

The API is an explicit opt-in feature of the running VoicePanel app. No separate
recognition daemon, TCP listener, remote service, or automatic launch.

## Transport and credentials

Use a per-user Unix-domain socket with a private runtime directory (0700),
socket/credential files restricted to the owner, and peer UID verification.
Generate a fresh 32-byte random credential at service startup. The client reads
its hex encoding from the private credential file, not a command-line argument.
The transport must reject unsafe pre-existing paths and disable/clean up on quit.

One request per connection. Each frame is a 4-byte unsigned big-endian payload
length followed by UTF-8 JSON. Requests are limited to 16 KiB, responses to 4 MiB.
Check the length before allocating/reading the payload. Apply read/write deadlines
and a bounded connection count. Do not log credentials, file paths or text.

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

Planned CLI: use the same VoicePanel executable in a client-only mode, with no
NSApplication event loop in the client. A file submission waits for its result
and writes only the recognized text to stdout; errors go to stderr with nonzero
exit status. An explicit cancel command targets the job UUID.

The initial API supports files only. Dictation control is optional and is not
enabled until its user-consent and ownership contract is implemented. Use the
current recognition configuration without modifying persistent settings. Service
requests must not copy/paste, display a result editor, or create history entries
by default. Explicitly document any future opt-in side effects. Existing Apple
Speech on-device policy continues to apply.

Implementation requires coordinator admission, async terminal callbacks and
bounded file decoding. Coordinate those interfaces with epics B/C and D/E.
