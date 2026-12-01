import hashlib
import importlib.util
import json
import os
import tempfile
import unittest
import wave
from pathlib import Path
from types import SimpleNamespace

spec = importlib.util.spec_from_file_location('probe', Path(__file__).with_name('qwen-hotwords.py'))
probe = importlib.util.module_from_spec(spec)
spec.loader.exec_module(probe)


class ProbeTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        root = Path(tmp.name)
        self.pcm = b'\x00\x80\xff\x7f' * 8000
        model = root / 'model'
        (model / 'tokenizer').mkdir(parents=True)
        for name in ('conv_frontend.onnx', 'encoder.int8.onnx', 'decoder.int8.onnx', 'tokenizer/vocab.json'):
            (model / name).write_bytes(name.encode())
        self.args = SimpleNamespace(probe=root / 'fake-probe', model=model, library=root / 'lib',
                                    wav=root / 'sample.wav', reference=root / 'ref', report=root / 'report.json',
                                    model_id='qwen3_asr_0_6b_int8', hotwords='Qwen, SwiftUI', threads=3, pairs=2,
                                    timeout=2)
        self.args.library.write_bytes(b'fake lib')
        self.args.reference.write_text('Qwen and SwiftUI', encoding='utf-8')
        with wave.open(str(self.args.wav), 'wb') as f:
            f.setparams((1, 2, 16000, 0, 'NONE', 'not compressed'))
            f.writeframes(self.pcm)
        self.make_probe()

    def make_probe(self, action=''):
        self.args.probe.write_text('''#!/usr/bin/env python3
import json, sys, time
assert sys.argv[2:] == ['3', '2', 'Qwen,SwiftUI']
assert sys.stdin.buffer.read() == b'\\x00\\x80\\xff\\x7f' * 8000
print(json.dumps(dict(type='header', runtime='1.13.2', samples=16000, load_seconds=0.1)), flush=True)
for i, (pair, mode) in enumerate([(-1, 'off'), (-1, 'on'), (0, 'off'), (0, 'on'), (1, 'on'), (1, 'off')]):
    print(json.dumps(dict(type='trial', pair=pair, mode=mode, seconds=0.2, peak_rss_bytes=123,
                          text='Qwen and SwiftUI' if mode == 'on' else 'Qwen and swift')), flush=True)
''' + action, encoding='utf-8')
        self.args.probe.chmod(0o700)

    def report(self):
        return json.loads(self.args.report.read_text())

    def test_exact_bytes_and_alternating_pair_order(self):
        self.assertEqual(probe.run(self.args), 0)
        r = self.report()
        self.assertEqual(r['pcm_sha256'], hashlib.sha256(self.pcm).hexdigest())
        self.assertEqual(r['wav_sha256'], hashlib.sha256(self.args.wav.read_bytes()).hexdigest())
        self.assertEqual([(x['pair'], x['mode']) for x in r['rows']], list(probe.expected_trials(2)))
        self.assertEqual(r['rows'][2]['terms']['SwiftUI'], {'reference': 1, 'hypothesis': 0})
        self.assertEqual(r['rows'][3]['terms']['SwiftUI'], {'reference': 1, 'hypothesis': 1})
        self.assertEqual(os.stat(self.args.report).st_mode & 0o777, 0o600)

    def test_existing_report_not_overwritten(self):
        self.args.report.write_text('previous evidence')
        with self.assertRaises(FileExistsError):
            probe.run(self.args)
        self.assertEqual(self.args.report.read_text(), 'previous evidence')

    def test_native_failure_retains_complete_rows(self):
        self.make_probe('    if i == 2: sys.exit(7)\n')
        self.assertEqual(probe.run(self.args), 1)
        r = self.report()
        self.assertEqual(r['status'], 'failed')
        self.assertEqual(len(r['rows']), 3)
        self.assertIn('native exit 7', r['errors'])

    def test_native_timeout_retains_partial_rows(self):
        self.args.timeout = 1
        self.make_probe('    if i == 2: time.sleep(10)\n')
        self.assertEqual(probe.run(self.args), 1)
        r = self.report()
        self.assertEqual(len(r['rows']), 3)
        self.assertIn('native timeout', r['errors'])

    def test_truncated_wav_rejected(self):
        self.args.wav.write_bytes(self.args.wav.read_bytes()[:-2])
        with self.assertRaisesRegex(ValueError, 'truncated'):
            probe.run(self.args)
        self.assertFalse(self.args.report.exists())

    def test_invalid_hotwords_rejected(self):
        for value in ('Qwen,,SwiftUI', 'Qwen,qwen', 'a' * 257, 'a\nb'):
            with self.subTest(value=value), self.assertRaises(ValueError):
                probe.terms_from_csv(value)

    def test_term_boundaries_and_negative_control(self):
        self.assertEqual(probe.occurrences('Qwen qwen. qwen3 .qwen qwen-lfs qwen@x', 'Qwen'), 2)
        self.assertEqual(probe.occurrences('nothing here', 'Qwen'), 0)
        self.assertEqual(probe.occurrences('C++ and C+++', 'C++'), 1)

    def test_wrong_order_and_invalid_timing_not_counted(self):
        header = {'type': 'header', 'runtime': '1.13.2', 'samples': 10, 'load_seconds': 0.1}
        row = dict(type='trial', pair=-1, mode='off', seconds=0.2, peak_rss_bytes=123, text='Qwen')
        for bad in (dict(row, mode='on'), dict(row, seconds=float('nan')), dict(row, seconds=-1)):
            payload = '\n'.join(map(json.dumps, [header, bad])).encode()
            _, rows, errors = probe.parse_output(payload, 1, 10, 'Qwen', ['Qwen'])
            self.assertEqual(rows, [])
            self.assertTrue(errors)


if __name__ == '__main__':
    unittest.main()
