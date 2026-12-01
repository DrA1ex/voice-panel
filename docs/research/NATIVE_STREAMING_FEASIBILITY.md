# Native streaming feasibility (#7)

Research-only experiment, not a new production engine. The go/no-go decision from #6 is **go for isolated experiments; no-go for production adoption with current evidence**. The completed Whisper Tiny CPU smoke does not establish mixed-language quality, Metal/Intel performance, streaming tail accuracy or an app-size benefit.

## Candidate and scope

The source of the existing pinned sherpa-onnx 1.13.2 contains [Parakeet Unified English streaming](https://github.com/k2-fsa/sherpa-onnx/tree/v1.13.2/scripts/nemo/parakeet-unified-en-0.6b) and its online C API. Start with the existing runtime, no Package.swift changes. Published [560 ms INT8 package](https://github.com/k2-fsa/sherpa-onnx/releases/download/asr-models/sherpa-onnx-nemo-parakeet-unified-en-0.6b-int8-streaming-560ms.tar.bz2), 501360769 bytes, SHA256 dd2c2698f102eafbf0ee54bdfd7cd842ec00fa6cf2475cbbb048887f794ff52e. Confirm its model license separately. This model is **English only**; do not select it for Russian or automatic/mixed language. Source-level support does not prove that the packaged XCFramework loads this export.

Multilingual Nemotron 3.5 requires at least upstream 1.13.3 (prompt_index handling). Evaluate 160/560 ms exports only after the actual paired sherpa/ORT runtime upgrade passes compatibility, deployment-target, Intel/arm64, app footprint and all existing engines' regression checks. Do not silently force a language or substitute the English-only model. No second runtime or app defaults are proposed here.

## Isolated reproduction

Use a trusted, manually obtained model package verified against the archive checksum above, a matching 1.13.2 C API header and native library, and the same consented/public reference audio as #18. No downloads or app state changes by this probe. Record the library/archive hash and architecture, actual runtime version, OS, host, CPU thread count, model file hashes, audio SHA256, sample rate and resampler version. For the actual shipped binary, inspect the pinned XCFramework and use its header/library with the paired ONNX Runtime; an official upstream shared-library build of 1.13.2 is a separate comparison, not proof of the shipped binary.

Compile and execute the backend-independent behavioral checks:

```sh
c++ -std=c++17 -Wall -Wextra -Werror scripts/research/PacedStreamingProbeChecks.cpp -o /tmp/vp-streaming-checks
/tmp/vp-streaming-checks
```

Compile the native probe on a host with the 1.13.2 header at include/sherpa-onnx/c-api/c-api.h and matching native libraries (adjust link paths for the actual packaging):

```sh
c++ -std=c++17 -O2 -pthread -I "$SHERPA_INCLUDE" \
    scripts/research/sherpa-streaming-probe.cpp "$SHERPA_C_API_LIBRARY" \
    -Wl,-rpath,"$SHERPA_LIBRARY_DIR" -o /tmp/vp-streaming-probe
```

Use a 16 kHz mono PCM16LE payload (not a WAV header), up to 120 seconds. From the common 16 kHz WAV, extract the PCM frames once without a second resampling step; keep the original WAV SHA256 for scoring and also record the PCM hash. Run on an otherwise idle host, CPU only, one benchmark at a time. For example, with a known English clip:

```sh
python3 - /tmp/vp-streaming-probe "$MODEL_DIR" sample.pcm 4 report.json <<'PY'
import json, subprocess, sys
from pathlib import Path
out = Path(sys.argv[-1])
if out.exists() or out.is_symlink():
    raise SystemExit("report already exists")
r = subprocess.run(sys.argv[1:-1], check=True, timeout=300, capture_output=True, text=True)
report = json.loads(r.stdout)
with out.open("x", encoding="utf-8") as f:
    json.dump(report, f, ensure_ascii=False, indent=2)
PY
```

The watchdog limits a hung native process. The in-process deadlines are checked only between native calls; they **cannot interrupt** a synchronous native call. Failures must be retained separately with their exit reason, not counted as successful empty transcripts. Do not upload private audio or results. The native CLI intentionally accepts only trusted fixtures; it does not validate hostile model files.

The scheduler delivers exactly each 100 ms of real audio at its due capture time, including a non-divisible final tail, disables endpoints, marks input finished once, drains ready work and reads the final native result. The pinned [Parakeet implementation](https://github.com/k2-fsa/sherpa-onnx/blob/v1.13.2/sherpa-onnx/csrc/online-recognizer-transducer-nemo-parakeet-unified-impl.h) handles a short final center chunk with zero-padded right context after InputFinished. The probe does not insert synthetic silence; compare the tail behavior before changing padding. Slow feed (2 s lag/drain budget), non-progressing decode and finalization over 15 s fail explicitly. The time from last real sample's scheduled arrival to final text is file-simulated release latency, not live microphone/UI latency. First nonempty partial and partial changes are observations, not proof of stable text. Empty final on speech is a failure; silence may validly be empty. Peak RSS is process-lifetime, not GPU memory or an app footprint.

Run English short/long, silence, and utterances ending mid-chunk; compare exact reference WER/CER with #18 scorer and current dual draft/final pipeline, serial alternating order and repeated runs. Test 240/560/1120 ms variants only after a successful 560 ms smoke. Track load time, first partial, finalization, peak RSS, maximum feed lag and failed/empty samples. Record physical Mac/Intel measurements separately from hosted tests. Russian/mixed quality is explicitly untested until a multilingual candidate is supported.

## Production acceptance gate

Keep the existing RecognitionEngine boundary; reuse capture/coordinator ownership and current offline engine rather than add another capture source. Proposed contract for review, not implemented:

- One native stream per capture generation; serialized feed, bounded pending PCM and no dropping/reordering. Audio outside the stream remains the authoritative whole-session PCM for an offline fallback. If that cannot be retained within the existing recording limit, fail visibly, never publish a partial as final.
- Freeze admission when finish starts, drain admitted samples including release tail, call input-finished once, publish final once. Partial text is provisional; do not persist or send it to the clipboard/history/API as final.
- Device/format change, backlog, failed/empty speech result or finalization deadline invalidates the stream. Reject stale generations; use the entire original captured utterance with a compatible already-available offline engine, not only the unprocessed suffix. No implicit download. Cancellation must not trigger fallback or final publication.
- A cancel request does not imply the native decoder stopped. Engine admission and service requests (#14) must await actual drain/termination acknowledgement before reusing the inference owner. Coordinate with C/F in #1; no changes to shared interfaces in this PR.
- Required behavior tests in the eventual adapter: exact partial/final order and one final, no lost tail, bounded queue overflow, stalled finalization, native error and empty speech result, generation/device change and late completion, cancellation while decoding with drain acknowledgement, whole-session fallback and no history/clipboard side effects. Run real microphone/route-change checks on macOS and compare one-model streaming against the dual path (quality, memory, latency). No speculative production adapter until these gates can be validated.

## Status

Local C++ behavior checks on Linux passed (tail delivery, partial/empty result, slow/stuck decode, finalization deadline, invalid input). These exercise the scheduler with a fake backend only. Native compilation/linking and inference with the actual sherpa package are not yet verified; local checkout/network and the Mac SDK/model assets are unavailable. The shared macOS suite validates the repository, not this standalone C++ experiment. No new workflows. Keep #7 open.

## Cycle 4: bounded same-host offline control

The merged online probe now also accepts `--offline` for the separate **Parakeet Unified English INT8 non-streaming export**, using the same pinned runtime, CPU thread count and raw PCM. The [non-streaming archive](https://github.com/k2-fsa/sherpa-onnx/releases/download/asr-models/sherpa-onnx-nemo-parakeet-unified-en-0.6b-int8-non-streaming.tar.bz2) is 501350460 bytes, SHA256 `99f63605b3a85a54c250c0869670a687b7d6598a47bf2421515e1f839a76e150`. It is a same-family diagnostic, **not** a byte-identical streaming export or the production VoicePanel dual path. The offline result measures full-audio submission and decoding after all samples are available; the streaming result measures wall time after the last scheduled real sample. Neither measures the microphone or UI pipeline. Native API shapes and model export names were checked against upstream v1.13.2; actual linked compatibility is outstanding.

With both verified packages extracted and the probe compiled against the pinned sherpa/ORT libraries described above, start small: a single English fixture, one pair, 120 s process watchdog, then silence and a speech clip with a non-divisible tail. Use **only public/synthetic research fixtures** (this tool creates temporary PCM files and reports containing text). Do not use it as an app import path.

```sh
python3 scripts/research/test-sherpa-paired-smoke.py
python3 scripts/research/sherpa-paired-smoke.py /tmp/vp-streaming-probe \
    "$STREAMING_DIR" "$OFFLINE_DIR" en-short.wav en-short-pair.json --threads 3
python3 scripts/research/sherpa-paired-smoke.py /tmp/vp-streaming-probe \
    "$STREAMING_DIR" "$OFFLINE_DIR" silence.wav silence-pair.json --threads 3 --silence
```

Record the actual archive and linked library SHA256 values, native architecture, OS and compiler/link command. Wrapper hashes the executable, four model files per arm, and the same bounded WAV bytes/PCM payload; it does not resample or drop tail frames. Prehashing may warm filesystem cache: process-cold only. Each arm uses a fresh process, with AB/BA ordering for 2–3 repetitions, no parallel benchmarks. Native errors, process timeout, report mismatch, empty speech and unexpected silence output remain in the report; a failure does not suppress the other arm. Nonzero script exit signals failed acceptance; never average those rows as successful timing. The per-process watchdog cannot preserve a result that a killed process never produced. Do not equate exact accepted sample count with correct semantic tail recognition; compare with the independent reference.

Eight local Python subprocess tests passed (including 1603 samples with an uneven tail, AB/BA, retained failed/timeout rows, sample identity mismatch, empty speech, valid empty silence, unexpected silence text, truncated WAV rejection). These use a fake CLI, not actual inference. The new offline native arm has not linked or run: Linux x86_64 environment, GitHub DNS and raw-header download unavailable, no sherpa/ORT libraries or model files installed. Shared macOS repository CI does not compile this scratch executable. No workflow, runtime or settings changes. After the small pair passes, extend to repeated same-host English long/tail fixtures and #18's reference scorer, then the existing dual draft/final path; multilingual testing requires a validated multilingual runtime. Production adoption remains no-go and #7 open.
