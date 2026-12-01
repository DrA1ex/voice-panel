# Vocabulary bias experiment (#4)

Research only. The explicit local pronunciation dictionary is already merged in
#27; this experiment does not edit the dictionary, production engine, profile,
settings, or defaults. Do not activate bias until same-audio quality is measured.

## Pinned implementation findings

- [Qwen in sherpa-onnx v1.13.2](https://github.com/k2-fsa/sherpa-onnx/blob/v1.13.2/sherpa-onnx/csrc/offline-recognizer-qwen3-asr-impl.cc)
  reads the per-stream `hotwords` option as an ASCII-comma CSV, inserts terms
  into the system-role prompt and uses the same context budget as audio.
  The source logs warnings for large prompts/tight context. The C API offers
  SetOption/GetOption; a readback confirms option assignment, not recognition
  improvement. Current VoicePanel Qwen sets empty model hotwords.
- [Parakeet transducer v1.13.2](https://github.com/k2-fsa/sherpa-onnx/blob/v1.13.2/sherpa-onnx/csrc/offline-recognizer-transducer-impl.h)
  accepts a contextual graph in modified beam search; [EncodeHotwords](https://github.com/k2-fsa/sherpa-onnx/blob/v1.13.2/sherpa-onnx/csrc/utils.cc)
  requires the correct modeling unit and encoder. Unknown/unencodable terms can
  be skipped. The current VoicePanel package contains encoder/decoder/joiner
  ONNX and tokens.txt, not a verified matching SentencePiece/BPE vocabulary.
  Do not assume the documented tokenized example bypasses EncodeHotwords.
  **Blocked:** obtain a compatible, verified BPE vocabulary for this exact
  export (coordinate B), prove every term is encoded, then compare greedy,
  beam without bias and beam with bias separately. No Parakeet option exposed.

## Run Qwen experiment

Use the manually obtained, integrity-verified VoicePanel Qwen 0.6B or 1.7B
INT8 package and the exact pinned sherpa-onnx 1.13.2 header/C API library with
its paired ONNX Runtime. Verify native artifact identity/architecture and
dynamic linkage before running. Upstream shared library is a separate
comparison, not proof of the packaged XCFramework. Compile (adapt library
paths to the actual build):

```sh
c++ -std=c++17 -O2 -Wall -Wextra -Werror -I "$SHERPA_INCLUDE" \
  scripts/research/qwen-hotwords-probe.cpp "$SHERPA_C_API_LIBRARY" \
  -Wl,-rpath,"$SHERPA_LIBRARY_DIR" -o /tmp/vp-qwen-hotwords
python3 scripts/research/test-qwen-hotwords.py
python3 scripts/research/qwen-hotwords.py \
  /tmp/vp-qwen-hotwords "$MODEL_DIR" "$SHERPA_C_API_LIBRARY" \
  sample-16k.wav reference.txt report.json \
  --model-id qwen3_asr_0_6b_int8 --hotwords 'Qwen,SwiftUI' \
  --threads 4 --pairs 2 --timeout 300
```

Use only public or explicitly consented non-sensitive fixture audio, reference
and vocabulary. The report contains raw hypotheses/reference and hotwords; do
not commit private transcripts. It is local and exclusively created with mode
0600. No automatic download, no app capture, no history, no clipboard. The
runner passes exact mono 16 kHz PCM16LE frames over stdin, up to 30 s;
the WAV and the authoritative PCM bytes are hashed from the same read.
No second resampling or text replacement. Model and tokenizer files, probe
binary and nominated library file are hashed; the last is not an attestation
of what the dynamic loader actually loaded. Record actual linked runtime and
ORT identity separately (e.g. otool -L), OS/architecture and Mac model.

A single recognizer uses VoicePanel's Qwen settings (80 features, CPU, seed 42,
greedy, max total/new tokens 512, temperature 0.000001, top-p 0.8), empty model
hotwords and a fresh stream per trial. Each trial explicitly assigns empty or
bounded CSV hotwords and checks the option readback. One warm-up per mode is
retained (pair -1); measured pairs alternate off/on and on/off to reduce
ordering effects. Load time is separate. The native timing includes stream
creation, option assignment, input, decoding and result retrieval. Peak RSS
is cumulative process lifetime, not separate per-mode memory. The subprocess
watchdog bounds the whole experiment (1–600 s); completed rows before a
timeout/exit are retained, and incomplete or malformed output fails explicitly.

## Acceptance

Run serially on one otherwise idle host. Start with short human-spoken clips
containing target technical terms (Russian, English and mixed) and matched
clips without them, including similar-sounding normal words and silence.
Then test longer utterances under the same 512-token budget. Use the same
hotwords list for controls. Keep every failure, empty speech result and
warning; do not score failures as successful empty output. A silent clip may
validly have an empty hypothesis.

Compare exact term counts (case-insensitive literal boundaries, not semantic
alignment) and term-absent insertions; use #18's common scorer for WER/CER and
manual review for substitutions, capitalization, overlaps and context loss.
Aggregate matched term occurrences and report precision/recall, ordinary WER,
CER, median/p95 warm latency and cumulative RSS separately. Pair -1 is not
measured. Use several recordings/speakers; do not treat repeats of one sample
as independent speech. No bias default change if absent terms hallucinate,
normal speech quality materially regresses or context truncates.

## Validation status

Eight standalone Python behavior tests passed on Linux using real child
processes that simulate the native protocol: exact PCM/WAV identity,
alternating order, literal term boundaries, exclusive report creation, exit
and timeout partial retention, invalid/truncated input, malformed timings.
The actual native probe has not yet been compiled against the pinned header
or executed with a real Qwen model. Full shared CI validates the repository,
not this manually compiled experiment. No human-audio term accuracy or
latency/RSS measurement is claimed; #4 stays open.
