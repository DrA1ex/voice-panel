# transcribe.cpp feasibility spike (#6)

Status: candidate for research, not approved for production. No runtime or defaults changed.

## Source findings

Hex pins [762cd9f](https://github.com/anomalyco/transcribe.cpp/tree/762cd9f9df42975a91a2690012fa12c3f34d2528). The MIT C/C++17 library uses ggml and miniz, also MIT; model licenses are separate. It exposes a C API and Swift bindings. Metal defaults on for Apple Silicon; CPU is available, with conservative x86 SIMD build configuration. Intel macOS support is not demonstrated by the source alone. Vulkan/CUDA/HIP are not necessary for VoicePanel. Record build flags, linked libraries, stripped binary size and signed bundle size delta before adoption.

| Existing VoicePanel target | Candidate GGUF | Comparison caveat |
| --- | --- | --- |
| Whisper large-v3-turbo | whisper-large-v3-turbo | compare matching checkpoint and precision; Core ML is a separate baseline |
| GigaAM v3 E2E RNNT | gigaam-v3-e2e-rnnt | Russian only; ONNX INT8 and GGUF Q8_0 are different exports |
| Parakeet TDT 0.6B v3 | parakeet-tdt-0.6b-v3 | multilingual offline, not Unified English |
| Qwen3-ASR 0.6B/1.7B | qwen3-asr-0.6b/1.7b | ONNX INT8 and GGUF Q8_0 not equivalent |

GGUF packages are not interchangeable with existing Whisper GGML or sherpa-onnx artifacts. Hex maps vocabulary to Whisper prompts, Qwen terms, or Parakeet bias extensions when advertised, not a universal interface. Keep vocabulary disabled for baseline; coordinate separate bias tests with Epic E.

Nemotron 3.5 streaming advertises ru-RU (OpenMDW-1.1 model license), whereas Parakeet Unified English is English-only. Existing Parakeet v3 cannot simply be switched to streaming. Hex gates streaming on runtime capabilities and normally GPU; it recreates sessions to release scratch and probes with silence. These are candidate strategies, not VoicePanel measurements.

## Reproduction

Build the pinned upstream separately, following its README; use Release and explicit backend flags. On Intel also test CPU with a conservative x86 build. No new application dependency is introduced.

Prepare consented or synthetic 16 kHz mono PCM16 WAV files with independent reference text: Russian, English, mixed/code-switching, short dictation, technical vocabulary, and a long sample. Do not compare GigaAM on unsupported English. Keep the exact audio bytes and reference fixed. Import the same WAV in VoicePanel Performance Testing / Model Benchmark, use raw model mode, disable vocabulary/context, use identical language hints where supported, export JSON, retain all passes. Coordinate scoring/report schema with #18 rather than introducing a different WER/CER definition.

Run the isolated wrapper once per sample/model/backend:

```sh
python3 scripts/research/transcribe-spike.py /path/to/transcribe-cli /path/to/model.gguf /path/to/sample.wav report.json --revision 762cd9f9df42975a91a2690012fa12c3f34d2528 --variant whisper-large-v3-turbo-Q8_0 --language ru --backend metal --threads 4
python3 scripts/research/test-transcribe-spike.py
./scripts/test.sh
```

The wrapper uses the pinned CLI serial JSONL batch interface: one process/session, five identical samples by default. It records model/audio/executable SHA256 and size, host, requested thread count, language selection and actual hint, per-pass transcript, mel/encode/decode times, compute RTF, reported load, overall process wall time and child peak RSS. Reports are local and contain transcript/path data; do not publish private speech. The wrapper rejects incomplete/failed rows. First pass is process-cold, not necessarily filesystem-cache-cold; later passes are same-session, not production release latency. Record actual device and hardware RAM, OS version, native architecture, build flags and model source/checkpoint independently. Peak RSS is process-wide and does not measure total GPU allocations or system pressure. Use Instruments or equivalent on the Mac. Repeat independent processes and report cold-cache policy. Compare WER/CER with VoicePanel's existing scorer; release-to-final latency requires real paced capture/pipeline tests (#18/#7), not batch RTF.

## Decision and missing evidence

Static compatibility: proceed with isolated experiments only. Production backend adoption, streaming integration and custom import are on hold pending matched quality, resource and responsiveness measurements and license/architecture checks. The initial Linux-only session had no native runtime or checkout (GitHub DNS unavailable); the hosted macOS CPU smoke below is subsequent evidence. It does not satisfy the full project or matched-model benchmark acceptance criteria. Nine isolated behavior tests passed on Linux: five parser/RTF scenarios and four end-to-end harness tests using a fake CLI (successful JSON report, failed output, existing report preservation, truncated audio rejection). The tested files match the GitHub blob IDs. This is not inference validation. Do not close #6 until same-audio evidence is recorded.

## Hosted macOS CPU smoke (2026-12-01)

[Run 46626601412](https://github.com/DrA1ex/voice-panel/actions/runs/46626601412), commit `3a3f6d38`: nine harness tests and pinned upstream CPU build passed. VirtualMac2,1, 3 vCPUs, 7 GiB RAM; four requested threads, Whisper Tiny F16 GGUF, serial three-pass FLEURS samples. English (10.56 s): compute RTF 0.250/0.302/0.376, reported load 44.8 ms, peak child RSS 167297024 bytes. Russian (7.92 s): RTF 0.090/0.114/0.139, load 31.6 ms, RSS 176242688 bytes. Mixed concatenated sample with `--language auto` failed all three rows with `unsupported language`; overall workflow failed and no mixed report was produced. [Two successful reports](https://github.com/DrA1ex/voice-panel/actions/runs/46626601412/artifacts/15475269187) were retained. This is a feasibility smoke, not matched WER/CER, release latency, native Intel/Metal or a performance comparison. Investigate supported language selection and preserve failed mixed result; do not silently substitute a different language and call it auto. #6 remains open.

## Auto language correction and limits (integration restart)

The failed mixed experiment above is retained. At pinned commit `762cd9f`, [transcribe.h](https://github.com/anomalyco/transcribe.cpp/blob/762cd9f9df42975a91a2690012fa12c3f34d2528/include/transcribe.h#L1168) specifies a NULL source-language pointer for automatic detection (when supported). [transcribe-asr.cpp](https://github.com/anomalyco/transcribe.cpp/blob/762cd9f9df42975a91a2690012fa12c3f34d2528/src/transcribe-asr.cpp#L128-L140) checks non-NULL language strings against the advertised list. [CLI batch mode](https://github.com/anomalyco/transcribe.cpp/blob/762cd9f9df42975a91a2690012fa12c3f34d2528/examples/cli/asr.cpp#L317-L320) sets the pointer only for a nonempty hint. Therefore `--language auto` in the wrapper now **omits** the upstream flag. It records `language: "auto"` and `language_hint: null`; explicit hints are forwarded unchanged. This is not a fallback or a claim that the model recognizes code switching. Failed results still do not produce a successful report.

Whisper's decoder chooses a language token from the advertised vocabulary when no hint is given ([model.cpp](https://github.com/anomalyco/transcribe.cpp/blob/762cd9f9df42975a91a2690012fa12c3f34d2528/src/arch/whisper/model.cpp#L1784-L1832)); this does not establish language switching within a decoder window. Models without language detection may behave differently. Repeat auto with the original concatenated fixture, then actual bilingual utterances from #18 with independent references, on the same host as the existing-runtime baseline. Record failed/empty cases separately. No forced-language substitution.

Local exact-source regression checks: 11/11 pass, including successful no-hint invocation and error propagation without a forced-language retry. Native mixed rerun remains outstanding; temporary full-suite workflow was removed by integration, and the shared macOS workflow is the authoritative full suite.
