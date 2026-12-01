import hashlib
import json
import os
import subprocess
import sys
import tempfile
import unittest
import wave
from pathlib import Path

SCRIPT = Path(__file__).with_name('sherpa-paired-smoke.py')


class PairedSmokeChecks(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        self.wav = self.root / 'sample.wav'
        self.pcm = b'\x01\x80\xff\x7f' * 801 + b'\x00\x00'
        with wave.open(str(self.wav), 'wb') as audio:
            audio.setparams((1, 2, 16000, 0, 'NONE', 'not compressed'))
            audio.writeframes(self.pcm)
        for mode in ('streaming', 'offline'):
            directory = self.root / mode
            directory.mkdir()
            for name in ('encoder.int8.onnx', 'decoder.int8.onnx', 'joiner.int8.onnx', 'tokens.txt'):
                (directory / name).write_text(mode + name)
        self.report = self.root / 'report.json'
        self.fake = self.root / 'native'
        self.fake.write_text('''#!/usr/bin/env python3
import hashlib, json, os, sys, time
from pathlib import Path
mode = 'offline' if len(sys.argv) == 5 and sys.argv[4] == '--offline' else 'streaming'
assert Path(sys.argv[1]).name == mode
pcm = Path(sys.argv[2]).read_bytes()
assert hashlib.sha256(pcm).hexdigest() == os.environ['PCM_HASH']
if os.environ.get('MODE') == 'timeout' and mode == 'streaming': time.sleep(10)
if os.environ.get('MODE') == 'failure' and mode == 'streaming': sys.exit(7)
text = '' if os.environ.get('MODE') == 'empty' else 'tail'
count = len(pcm)//2 + (1 if os.environ.get('MODE') == 'wrong' else 0)
print(json.dumps(dict(mode=mode, runtimeVersion='1.13.2', provider='cpu', threads=int(sys.argv[3]),
                      sampleRate=16000, acceptedSamples=count, loadSeconds=0.1,
                      finalizationSeconds=0.2, peakRSSBytes=100, finalText=text)))
''')
        self.fake.chmod(0o700)

    def run_pair(self, *args, behavior='normal'):
        result = subprocess.run([sys.executable, str(SCRIPT), str(self.fake), str(self.root / 'streaming'),
                                 str(self.root / 'offline'), str(self.wav), str(self.report), *args],
                                env=dict(os.environ, PCM_HASH=hashlib.sha256(self.pcm).hexdigest(), MODE=behavior),
                                capture_output=True, timeout=30)
        report = json.loads(self.report.read_text()) if self.report.exists() else None
        return result, report

    def test_exact_pcm_tail_and_alternating_fresh_processes(self):
        result, report = self.run_pair('--repeats', '2')
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(report['samples'], 1603)
        self.assertEqual(report['wavSHA256'], hashlib.sha256(self.wav.read_bytes()).hexdigest())
        self.assertEqual([r['mode'] for r in report['runs']], ['streaming', 'offline', 'offline', 'streaming'])
        self.assertEqual([r['status'] for r in report['runs']], ['ok'] * 4)

    def test_failed_arm_retained_and_control_runs(self):
        result, report = self.run_pair(behavior='failure')
        self.assertEqual(result.returncode, 1)
        self.assertEqual([r['status'] for r in report['runs']], ['failed', 'ok'])
        self.assertEqual(report['runs'][0]['exitCode'], 7)

    def test_timeout_retained_and_control_runs(self):
        result, report = self.run_pair('--timeout', '3', behavior='timeout')
        self.assertEqual(result.returncode, 1)
        self.assertEqual([r['status'] for r in report['runs']], ['timeout', 'ok'])

    def test_wrong_sample_count_not_accepted(self):
        result, report = self.run_pair(behavior='wrong')
        self.assertEqual(result.returncode, 1)
        self.assertTrue(all(r['status'] == 'failed' for r in report['runs']))

    def test_empty_speech_is_failure(self):
        result, report = self.run_pair(behavior='empty')
        self.assertEqual(result.returncode, 1)
        self.assertTrue(all(r['status'] == 'empty-speech' for r in report['runs']))

    def test_empty_silence_is_success(self):
        result, report = self.run_pair('--silence', behavior='empty')
        self.assertEqual(result.returncode, 0)
        self.assertTrue(all(r['status'] == 'ok' for r in report['runs']))

    def test_silence_text_is_failure(self):
        result, report = self.run_pair('--silence')
        self.assertEqual(result.returncode, 1)
        self.assertTrue(all(r['status'] == 'unexpected-silence-text' for r in report['runs']))

    def test_truncated_wav_fails_before_report(self):
        self.wav.write_bytes(self.wav.read_bytes()[:-2])
        result, report = self.run_pair()
        self.assertNotEqual(result.returncode, 0)
        self.assertIsNone(report)


if __name__ == '__main__':
    unittest.main()
