import importlib.util
import json
from pathlib import Path
import unittest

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

    def test_wrong_sample(self):
        with self.assertRaises(ValueError):
            self.parse(self.row, dict(self.row, file='/tmp/other.wav'))

    def test_invalid_timing(self):
        for value in (-1, float('nan'), float('inf')):
            with self.assertRaises(ValueError):
                self.parse(self.row, dict(self.row, encode_ms=value))


if __name__ == '__main__':
    unittest.main()
