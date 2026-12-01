# Inference readiness experiment (#9)

Research only. The production runtime managers still preload the selected model as before. They publish Ready after load and do not run inference. ModelBenchmarkRunner prepares its runtime before the repeated timed passes; its median therefore cannot isolate model load from the first graph/kernel evaluation.

This independent probe compiles the **actual** WhisperRuntime, model catalog and inference configuration from the current checkout against the existing pinned whisper.cpp framework and Core objects. It replaces only diagnostic and model-installation plumbing; no application state or shared benchmark schema changes. The first experiment targets Whisper CPU/Metal (the default Metal path is particularly relevant). Core ML and sherpa-onnx engines are not measured by this tool. No inference warmup is enabled in the app.

## Run on a Mac

Build the pinned dependencies and debug Core target with the usual project toolchain first, separately from the measured process. Set VOICEPANEL_CORE_BIN_DIR to the existing debug SwiftPM bin directory and VOICEPANEL_WHISPER_FRAMEWORK_DIR to the native macOS slice directory containing whisper.framework. The script does not invoke SwiftPM or download anything.

Prepare a consented, fixed speech sample (1–30 seconds recommended) as 16 kHz, mono, signed little-endian PCM16, with no header, e.g.:

```sh
ffmpeg -i sample.wav -f s16le -ac 1 -ar 16000 sample.pcm
```

With a matching catalog model already installed, repeat separate fresh processes with no warmup and 1-, 2-, and 8-second silence. The 1-second case is retained as a known negative control on whisper.cpp 1.7.5 (see hosted logs below). Use the same language, threads, idle duration and compute choice. Example (substitute local paths):

```sh
for probe in 0 1 2 8; do
    bash scripts/research/whisper-readiness.sh "$probe" 30 4 metal ru sample.pcm /path/to/ggml-tiny.bin > "trial-$probe.json"
done
```

Repeat in varied order at least five times, with the same machine and power mode. Record git revision, toolchain, hardware/native architecture, exact model and sample SHA256 (hash **after** measurements to avoid intentionally priming the OS page cache), and whether filesystem/driver caches are warm. Repeat with CPU on Intel and Apple Silicon. To test switching, pass two or more catalog model paths (A, B, A) to the same process, in that order. The trial returns only report values, not the native runtime; the old runtime is not intentionally retained. Allocator caches can outlive the native instance. The program uses a private temporary alias to avoid adjacent Core ML encoders and never changes installed model files. Ctrl-C terminates the isolated process; the trial also checks Swift task cancellation at stage boundaries and uses the runtime's cancellable async transcription call. Native model load is not necessarily interruptible until it returns.

Each trial records load, optional silence inference, first speech inference and two subsequent passes, separately. The probe result text is discarded (only a boolean is recorded); speech passes use the same samples and empty prompt, without vocabulary, downloads, history, clipboard or application UI. Idle snapshots include process CPU seconds, resident bytes and cumulative peak RSS. New reports label peak RSS scope as processLifetime; separate processes are required for per-model high-water marks. Derive mean CPU utilization as the idle CPU delta divided by elapsed uptime (one core = 100%). Snapshot overhead is included; RSS does not measure total GPU allocations. The final snapshot is taken after the trial returns; it is not proof of allocator release.

Compute first-pass reduction and startup cost separately; compare transcript quality with the same reference using the existing scorer (#18). Do not count probe time as speech inference time or call process-cold measurements disk-cold. Use actual paced dictation to evaluate release-to-final separately.

## Verification and decision

```sh
swiftc -swift-version 6 -strict-concurrency=complete -warnings-as-errors scripts/research/ReadinessTrial.swift scripts/research/ReadinessTrialChecks.swift -o /tmp/readiness-checks
/tmp/readiness-checks
./scripts/test.sh
```

The trial checks cover baseline, all three bounded silence sizes, stage timing/order, probe output isolation, rejection of an invalid duration, failure, cancellation before and during all four stages, runtime ownership across model switches, and empty probe output. The isolated checks pass on Linux with Swift 6 strict concurrency and warnings as errors; the GitHub blob IDs match the tested files. Native compilation/linking and initial CPU smoke subsequently passed on hosted macOS (below); the full project suite and repeated, controlled measurements remain pending. Local checkout still fails DNS and no native SDK/model runtime is installed.

Decision: no production prewarm until a matched Mac experiment shows a meaningful reduction in first-speech latency with acceptable startup/idle cost, unchanged speech quality, bounded resource use and safe switch/cancellation behavior. If silence does not exercise the relevant graph or degrades accuracy, investigate a synthetic speech probe or keep the current load-only behavior. Do not extrapolate Whisper results to ONNX or transcribe.cpp. Keep #9 open.

## Hosted macOS CPU smoke (2026-12-01)

[Run 46626899155](https://github.com/DrA1ex/voice-panel/actions/runs/46626899155), commit `ff98a3db`: standalone checks and native Whisper Tiny CPU smoke passed; full project suite failed on the pre-existing strict formatter rule (fixed separately in #41). Six fresh processes (one per language/probe), one trial each on a hosted Mac with 7 GiB RAM. First speech inference seconds (0/1/8 s silence): EN 18.15/17.51/16.13; RU 26.50/23.50/23.58. The 1 s probes completed in about 0.005 s without text, so they may not exercise the inference graph. The 8 s probes took EN 3.39 s, RU 8.43 s and both produced text. [Raw reports](https://github.com/DrA1ex/voice-panel/actions/runs/46626899155/artifacts/15477561616) include load, idle CPU/RSS and three speech passes. No demonstrated net readiness benefit from one noisy hosted trial; no quality comparison or production change justified. For model-specific peak RSS, use a fresh process for each model: `ru_maxrss` is cumulative in the switching experiment. Keep #9 open.

## Integration restart: interpretation of the native evidence

The actual whisper.cpp log in run 46626899155 reports `input is too short - 990 ms < 1000 ms` for both 1-second probes. This is a skipped-inference negative control, not a cheap graph warmup. Keep those data points and add a 2-second bounded candidate rather than changing the meaning of the old 1-second measurements.

Values below are rounded from the six individual JSON reports. Total is model load + probe (if any) + first speech call, excluding the fixed idle interval. Idle RSS is the snapshot after that interval; CPU percent is relative to one core, including measurement overhead.

| Language | Probe seconds | Load (s) | Probe cost (s) | First speech (s) | Total (s) | Idle RSS (MiB) | Lifetime peak RSS (MiB) | Idle CPU (% of one core) |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| EN | 0 | 0.219 | — | 18.151 | 18.370 | 113.9 | 234.1 | 0.123 |
| EN | 1 | 0.112 | 0.005 | 17.507 | 17.624 | 117.3 | 234.6 | 0.081 |
| EN | 8 | 0.147 | 3.395 | 16.126 | 19.668 | 228.2 | 237.2 | 0.071 |
| RU | 0 | 0.265 | — | 26.496 | 26.762 | 113.6 | 232.8 | 0.132 |
| RU | 1 | 0.203 | 0.005 | 23.497 | 23.705 | 117.2 | 235.0 | 0.092 |
| RU | 8 | 0.108 | 8.434 | 23.579 | 32.120 | 229.0 | 233.9 | 0.053 |

Eight seconds of silence roughly doubled the idle RSS and produced text. It saved less first-speech time than it cost in both languages in this one trial. The first-pass differences in the 1-second control are not evidence of warmup because inference was skipped. All three speech outputs in each trial matched the corresponding baseline text exactly, but this is neither reference-scored quality nor a population estimate. Keep production load-only behavior; retest 2 seconds and synthetic speech only as research with repeated serial AB/BA ordering, a longer idle window, model switches and the same hardware. Hosted results do not establish physical-device behavior.

The shared macOS CI owns the full suite. No new standalone full-suite workflow is introduced.
