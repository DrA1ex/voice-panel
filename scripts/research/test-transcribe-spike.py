import hashlib
import importlib.util
import json
import os
import subprocess
import sys
import tempfile
from pathlib import Path
import unittest
import wave

spec = importlib.util.spec_from_file_location('spike', Path(__file__).with_name('transcribe-spike.py'))
spike = importlib.util.module_from_spec(spec)
spec.loader.exec_module(spike)


class BatchTests(unittest.TestCase):
    def setUp(self):
        self.sample = Path('/tmp/sample with spaces.wav')
        self.header = {'type': 'batch_header', 'load_ms': 100}
        self.row = {'file': str(self.sample), 'text': 'Привет world', 'mel_ms': 10,
                    'encode_ms': 30, 'decode_ms': 60}

    def parse(self, *rows):
        return spike.parse_rows('\n'.join(map(json.dumps, (self.header, *rows))), self.sample, 2, 2)

    def test_order_and_rtf(self):
        load, rows = self.parse(self.row, dict(self.row, decode_ms=20))
        self.assertEqual(load, 100)
        self.assertEqual([row['compute_rtf'] for row in rows], [0.05, 0.03])
        self.assertEqual(rows[0]['text'], 'Привет world')

    def test_failed_or_truncated_result(self):
        for error in ('unsupported language', 'output truncated'):
            with self.assertRaises(ValueError):
                self.parse(self.row, dict(self.row, error=error))

    def test_missing_result(self):
        with self.assertRaises(ValueError):
            self.parse(self.row)

    def test_non_object_result(self):
        with self.assertRaises(ValueError):
            self.parse(self.row, [])

    def test_wrong_sample(self):
        with self.assertRaises(ValueError):
            self.parse(self.row, dict(self.row, file='/tmp/other.wav'))

    def test_invalid_timing(self):
        for value in (-1, float('nan'), float('inf')):
            with self.assertRaises(ValueError):
                self.parse(self.row, dict(self.row, encode_ms=value))


class HarnessTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name).resolve()
        self.sample = self.root / 'sample with spaces.wav'
        self.model = self.root / 'model.gguf'
        self.model.write_bytes(b'fake model')
        self.report = self.root / 'result.json'
        self.cli = self.root / 'fake cli'
        self.marker = self.root / 'invoked'
        with wave.open(str(self.sample), 'wb') as audio:
            audio.setparams((1, 2, 16000, 0, 'NONE', 'not compressed'))
            audio.writeframes(b'\x00\x00' * 16000)
        self.cli.write_text('''#!/usr/bin/env python3
import json, os, sys, time
from pathlib import Path
args = sys.argv[1:]
assert args[args.index('--threads') + 1] == '3'
assert args[args.index('--backend') + 1] == 'cpu'
if os.environ.get('FAKE_AUTO'):
    assert '--language' not in args and '-l' not in args
else:
    assert args[args.index('--language') + 1] == 'ru'
assert args[args.index('--batch-size') + 1] == '1'
assert args[args.index('--timestamps') + 1] == 'none'
assert '--batch-jsonl' in args
samples = Path(args[args.index('--batch') + 1]).read_text().splitlines()
assert len(samples) == 2 and samples[0] == samples[1]
Path(os.environ['FAKE_MARKER']).touch()
print(json.dumps({'type': 'batch_header', 'load_ms': 100}))
for i, sample in enumerate(samples):
    row = dict(file=sample, text='Привет world', mel_ms=10, encode_ms=30, decode_ms=60-i*10)
    if os.environ.get('FAKE_FAILURE') and i == 1:
        row['error'] = 'truncated'
    print(json.dumps(row), flush=True)
    if os.environ.get('FAKE_TIMEOUT') and i == 0:
        time.sleep(10)
if os.environ.get('FAKE_MUTATE') == 'sample':
    path = Path(samples[0])
    data = path.read_bytes()
    path.write_bytes(data[:-2] + b'\\x01\\x00')
elif os.environ.get('FAKE_MUTATE') == 'model':
    Path(args[args.index('-m') + 1]).write_bytes(b'changed model')
''', encoding='utf-8')
        self.cli.chmod(0o700)

    def run_harness(self, language='ru', options=(), **env):
        return subprocess.run(
            [sys.executable, str(Path(spike.__file__)), str(self.cli), str(self.model),
             str(self.sample), str(self.report), '--revision', 'fixture', '--variant', 'fixture',
             '--language', language, '--backend', 'cpu', '--threads', '3', '--passes', '2', *options],
            env=dict(os.environ, FAKE_MARKER=str(self.marker), **env),
            capture_output=True, text=True, timeout=10)

    def test_successful_report(self):
        result = self.run_harness()
        self.assertEqual(result.returncode, 0, result.stderr)
        report = json.loads(self.report.read_text())
        self.assertEqual(report['threads'], 3)
        self.assertEqual(report['timestamps'], 'none')
        self.assertEqual(report['language_hint'], 'ru')
        self.assertEqual(report['sample']['sha256'], hashlib.sha256(self.sample.read_bytes()).hexdigest())
        self.assertEqual(report['duration_seconds'], 1)
        self.assertIn('prehashed', report['cache_policy'])
        self.assertEqual([row['compute_rtf'] for row in report['passes']], [0.1, 0.09])

    def test_auto_omits_hint_and_records_request(self):
        result = self.run_harness(language='auto', FAKE_AUTO='1')
        self.assertEqual(result.returncode, 0, result.stderr)
        report = json.loads(self.report.read_text())
        self.assertEqual(report['language'], 'auto')
        self.assertIsNone(report['language_hint'])

    def test_auto_failure_does_not_retry_with_forced_language(self):
        result = self.run_harness(language='auto', FAKE_AUTO='1', FAKE_FAILURE='1')
        self.assertNotEqual(result.returncode, 0)
        self.assertIn('truncated', result.stderr)
        self.assertFalse(self.report.exists())

    def test_failed_result_does_not_publish_report(self):
        result = self.run_harness(FAKE_FAILURE='1')
        self.assertNotEqual(result.returncode, 0)
        self.assertTrue(self.marker.exists())
        self.assertFalse(self.report.exists())

    def test_changed_input_cannot_publish_success(self):
        for target in ('sample', 'model'):
            result = self.run_harness(FAKE_MUTATE=target)
            self.assertNotEqual(result.returncode, 0)
            self.assertIn(f'{target} input changed', result.stderr)
            self.assertFalse(self.report.exists())

    def test_failed_rows_retained_separately(self):
        failed = self.root / 'failure.json'
        result = self.run_harness(options=('--failure-report', str(failed)), FAKE_FAILURE='1')
        self.assertNotEqual(result.returncode, 0)
        self.assertFalse(self.report.exists())
        report = json.loads(failed.read_text())
        self.assertEqual(report['status'], 'failed')
        self.assertIn('truncated', report['stdout'])
        self.assertNotIn('passes', report)

    def test_timeout_preserves_partial_rows(self):
        failed = self.root / 'failure.json'
        result = self.run_harness(options=('--failure-report', str(failed), '--timeout', '2'), FAKE_TIMEOUT='1')
        self.assertNotEqual(result.returncode, 0)
        self.assertFalse(self.report.exists())
        report = json.loads(failed.read_text())
        self.assertEqual(report['status'], 'failed')
        self.assertIn('batch_header', report['stdout'])
        self.assertIn('timed out', report['reason'])

    def test_failure_report_must_not_overwrite_or_alias_success(self):
        for failed in (self.report, self.model):
            result = self.run_harness(options=('--failure-report', str(failed)))
            self.assertNotEqual(result.returncode, 0)
            self.assertFalse(self.marker.exists())
        self.assertEqual(self.model.read_bytes(), b'fake model')

    def test_existing_report_not_overwritten_or_rerun(self):
        self.report.write_text('previous evidence')
        result = self.run_harness()
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(self.report.read_text(), 'previous evidence')
        self.assertFalse(self.marker.exists())

    def test_truncated_wav_rejected_before_inference(self):
        self.sample.write_bytes(self.sample.read_bytes()[:-2])
        result = self.run_harness()
        self.assertNotEqual(result.returncode, 0)
        self.assertIn('truncated PCM sample', result.stderr)
        self.assertFalse(self.marker.exists())


if __name__ == '__main__':
    unittest.main()
