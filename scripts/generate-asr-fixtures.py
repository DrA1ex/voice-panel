#!/usr/bin/env python3
"""Generate reusable synthetic ASR audio fixtures (not a human-speech baseline)."""
import argparse
import hashlib
import io
import json
import shutil
import subprocess
import wave
from pathlib import Path

# Each entry is (voice, literal transcript). A pause follows each phrase.
FIXTURES = {
    "en-short": [("en", "Open the project and check the build.")],
    "ru-short": [("ru", "Открой проект и проверь сборку.")],
    "mixed-short": [("ru", "Проверь"), ("en", "Swift"), ("ru", "и"), ("en", "Git")],
    "en-long": [
        ("en", "Open the project and check the build before changing the code."),
        ("en", "Run the tests and compare the results with the previous version."),
        ("en", "If the tests pass, prepare a separate branch and review the changes."),
    ],
    "ru-long": [
        ("ru", "Открой проект и проверь сборку перед изменением кода."),
        ("ru", "Запусти тесты и сравни результаты с предыдущей версией."),
        ("ru", "Если тесты прошли успешно, создай отдельную ветку и проверь изменения."),
    ],
    "mixed-long": [
        ("ru", "Открой проект"), ("en", "Voice Panel"),
        ("ru", "и проверь сборку"), ("en", "Swift"),
        ("ru", "Запусти тесты и проверь изменения в"), ("en", "Git"),
        ("ru", "Затем сравни результаты с предыдущей версией и подготовь отдельную ветку."),
    ],
    "silence": [],
}
TERMS = {
    "mixed-short": ["Swift", "Git"],
    "mixed-long": ["Voice Panel", "Swift", "Git"],
}


def synthesize(executable, voice, text):
    wav = subprocess.check_output(
        [executable, "-v", voice, "-s", "150", "--stdout", text]
    )
    with wave.open(io.BytesIO(wav), "rb") as source:
        if source.getnchannels() != 1 or source.getsampwidth() != 2:
            raise ValueError("Expected 16-bit mono PCM from eSpeak")
        return source.getframerate(), source.readframes(source.getnframes())


def generate(output, executable):
    output.mkdir(parents=True, exist_ok=True)
    manifest = {
        "generator": subprocess.check_output([executable, "--version"], text=True).strip(),
        "synthetic": True,
        "fixtures": [],
    }
    for name, phrases in FIXTURES.items():
        rate = None
        pcm = bytearray()
        for voice, text in phrases:
            phrase_rate, frames = synthesize(executable, voice, text)
            if rate is None:
                rate = phrase_rate
                pcm.extend(bytes(round(rate * 0.3) * 2))
            if rate != phrase_rate:
                raise ValueError("Mixed sample rates")
            pcm.extend(frames)
            pcm.extend(bytes(round(rate * (0.9 if name.endswith("-long") else 0.15)) * 2))
        if rate is None:
            rate = 22050
            pcm.extend(bytes(rate * 4 * 2))
        path = output / (name + ".wav")
        with wave.open(str(path), "wb") as target:
            target.setparams((1, 2, rate, 0, "NONE", "not compressed"))
            target.writeframes(pcm)
        manifest["fixtures"].append({
            "id": name,
            "audio": path.name,
            "sha256": hashlib.sha256(path.read_bytes()).hexdigest(),
            "durationSeconds": len(pcm) / (rate * 2),
            "referenceTranscript": " ".join(text for _, text in phrases),
            "technicalTerms": TERMS.get(name, []),
        })
    (output / "manifest.json").write_text(
        json.dumps(manifest, ensure_ascii=False, indent=2) + "\n", encoding="utf-8"
    )
    return manifest


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("output", type=Path)
    parser.add_argument("--espeak", default=shutil.which("espeak-ng") or shutil.which("espeak"))
    args = parser.parse_args()
    if not args.espeak:
        parser.error("Install eSpeak NG or provide --espeak")
    generate(args.output, args.espeak)


if __name__ == "__main__":
    main()
