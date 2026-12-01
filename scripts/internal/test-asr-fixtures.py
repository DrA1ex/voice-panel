#!/usr/bin/env python3
"""Behavior checks for the optional ASR fixture tools; no speech model required."""
import hashlib
import importlib.util
import json
import struct
import tempfile
import unittest
import wave
from pathlib import Path
from unittest.mock import patch

SCRIPTS = Path(__file__).resolve().parents[1]


def load(name, path):
    spec = importlib.util.spec_from_file_location(name, SCRIPTS / path)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


generator = load("generator", "generate-asr-fixtures.py")
scorer = load("scorer", "score-asr-fixture.py")


HASH = "a" * 64


class FixtureChecks(unittest.TestCase):
    def test_manifest_and_pcm_are_reproducible(self):
        def synthesize(_, voice, text):
            return 100, b"\x01\x00" * len(text)

        with tempfile.TemporaryDirectory() as directory:
            output = Path(directory)
            with patch.object(generator, "synthesize", synthesize), patch.object(
                generator.subprocess, "check_output", return_value="test engine"
            ):
                first = generator.generate(output, "unused")
                second = generator.generate(output, "unused")
            self.assertEqual(first, second)
            self.assertEqual(len(first["fixtures"]), 7)
            self.assertEqual(first, json.loads((output / "manifest.json").read_text()))
            for fixture in first["fixtures"]:
                audio = output / fixture["audio"]
                self.assertEqual(hashlib.sha256(audio.read_bytes()).hexdigest(), fixture["sha256"])
                with wave.open(str(audio), "rb") as source:
                    self.assertEqual(source.getframerate(), 16000)
                    self.assertEqual(source.getnchannels(), 1)
                    self.assertEqual(source.getsampwidth(), 2)
                    self.assertEqual(source.getnframes() / source.getframerate(), fixture["durationSeconds"])
                    self.assertEqual(any(source.readframes(source.getnframes())), fixture["id"] != "silence")
                for term in fixture["technicalTerms"]:
                    self.assertGreater(scorer.occurrences(fixture["referenceTranscript"], term), 0)

    def test_normalization_is_deterministic_and_preserves_known_samples(self):
        source = struct.pack("<hhh", -32768, 0, 32767)
        converted = generator.normalize_pcm16(source, 8000, 16000)
        self.assertEqual(struct.unpack("<hhhhhh", converted), (-32768, -16384, 0, 16383, 32767, 32767))
        self.assertEqual(generator.normalize_pcm16(source, 16000), source)
        with self.assertRaises(ValueError):
            generator.normalize_pcm16(b"x", 16000)

    def test_technical_terms_use_whole_words_and_cap_duplicates(self):
        fixture = {"id": "mixed", "sha256": HASH, "referenceTranscript": "Swift Git Voice Panel", "technicalTerms": ["Swift", "Git", "Voice Panel"]}
        report = {"sourceAudioSHA256": HASH, "referenceTranscript": fixture["referenceTranscript"], "runs": [
            {"run": {"target": {}, "transcript": "SWIFT Swift GitHub Voice, Panel"}}
        ]}
        score = scorer.evaluate(fixture, report)[0]
        self.assertAlmostEqual(score["technicalTermRecall"], 2 / 3)
        self.assertEqual([term["observed"] for term in score["terms"]], [2, 0, 1])
        self.assertIsNone(score["silenceOutputWords"])

    def test_empty_reference_measures_silence_output(self):
        fixture = {"id": "silence", "sha256": HASH, "referenceTranscript": "", "technicalTerms": []}
        report = {"sourceAudioSHA256": HASH, "referenceTranscript": "", "runs": [
            {"run": {"target": {}, "transcript": "Спасибо!"}},
            {"run": {"target": {}, "transcript": ""}},
        ]}
        scores = scorer.evaluate(fixture, report)
        self.assertEqual([score["silenceOutputWords"] for score in scores], [1, 0])
        self.assertIsNone(scores[0]["technicalTermRecall"])

    def test_mismatched_reference_is_rejected(self):
        with self.assertRaises(ValueError):
            scorer.evaluate(
                {"id": "speech", "sha256": HASH, "referenceTranscript": "one"},
                {"sourceAudioSHA256": HASH, "referenceTranscript": "two"},
            )

    def test_missing_and_mismatched_audio_identity_rejected(self):
        fixture = {"id": "speech", "sha256": HASH, "referenceTranscript": "one"}
        for report in [
            {"referenceTranscript": "one"},
            {"sourceAudioSHA256": "b" * 64, "referenceTranscript": "one"},
        ]:
            with self.assertRaisesRegex(ValueError, "audio identity"):
                scorer.evaluate(fixture, report)

    def test_silence_requires_explicit_fixture_identity(self):
        fixture = {"id": "speech", "sha256": HASH, "referenceTranscript": ""}
        with self.assertRaisesRegex(ValueError, "silence classification"):
            scorer.evaluate(fixture, {"sourceAudioSHA256": HASH, "referenceTranscript": ""})


if __name__ == "__main__":
    unittest.main()
