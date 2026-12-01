"""Run the isolated, version-pinned native probe. No downloads or app state."""
import argparse
import hashlib
import io
import json
import math
import os
import platform
import re
import subprocess
import wave
from pathlib import Path


MAX_SAMPLES = 30 * 16000


def digest(path):
    h = hashlib.sha256()
    with path.open('rb') as f:
        for block in iter(lambda: f.read(1024 * 1024), b''):
            h.update(block)
    return h.hexdigest()


def read_pcm(path):
    with path.open('rb') as f:
        wav = f.read(MAX_SAMPLES * 2 + 65537)
    if len(wav) > MAX_SAMPLES * 2 + 65536:
        raise ValueError('WAV exceeds byte limit')
    with wave.open(io.BytesIO(wav), 'rb') as f:
        n = f.getnframes()
        if (f.getnchannels(), f.getsampwidth(), f.getframerate(), f.getcomptype()) != (1, 2, 16000, 'NONE'):
            raise ValueError('expected mono PCM16LE WAV at 16000 Hz')
        if not 0 < n <= MAX_SAMPLES:
            raise ValueError('expected 0–30 seconds of nonempty PCM')
        pcm = f.readframes(n)
    if len(pcm) != n * 2:
        raise ValueError('truncated PCM')
    return pcm, hashlib.sha256(wav).hexdigest()


def terms_from_csv(value):
    terms = [term.strip() for term in value.split(',')]
    if (not 1 <= len(terms) <= 16 or len(','.join(terms).encode()) > 256
            or any(not term or any(ord(c) < 32 or ord(c) == 127 for c in term) for term in terms)
            or len({term.casefold() for term in terms}) != len(terms)):
        raise ValueError('expected 1–16 distinct nonempty terms, up to 256 UTF-8 bytes')
    return terms


def occurrences(text, term):
    pattern = r'(?<![.\w/\\@+#-])' + re.escape(term.casefold()) + r'(?![\w/\\@+#-])(?!\.\w)'
    return len(re.findall(pattern, text.casefold()))


def expected_trials(pairs):
    yield -1, 'off'
    yield -1, 'on'
    for pair in range(pairs):
        for mode in ('off', 'on') if pair % 2 == 0 else ('on', 'off'):
            yield pair, mode


def parse_output(output, pairs, samples, reference, terms):
    rows = []
    errors = []
    header = None
    expected = list(expected_trials(pairs))
    for line in output.splitlines():
        try:
            row = json.loads(line)
            if not isinstance(row, dict):
                raise ValueError('non-object row')
            if header is None:
                if (row.get('type') != 'header' or row.get('runtime') != '1.13.2'
                        or row.get('samples') != samples or not valid_seconds(row.get('load_seconds'))):
                    raise ValueError('invalid native header')
                header = {k: row[k] for k in ('type', 'runtime', 'samples', 'load_seconds')}
                continue
            if (row.get('type') != 'trial' or len(rows) >= len(expected)
                    or (row.get('pair'), row.get('mode')) != expected[len(rows)]
                    or not valid_seconds(row.get('seconds')) or not isinstance(row.get('text'), str)
                    or type(row.get('peak_rss_bytes')) is not int or row['peak_rss_bytes'] <= 0):
                raise ValueError('invalid or out-of-order native trial')
            row = {k: row[k] for k in ('type', 'pair', 'mode', 'seconds', 'peak_rss_bytes', 'text')}
            row['terms'] = {term: {'reference': occurrences(reference, term),
                                   'hypothesis': occurrences(row['text'], term)} for term in terms}
            rows.append(row)
        except (ValueError, TypeError, UnicodeError) as error:
            errors.append(str(error))
            break
    if header is None or len(rows) != len(expected):
        errors.append('incomplete native output')
    return header, rows, errors


def valid_seconds(value):
    return type(value) in (int, float) and math.isfinite(value) and value >= 0


def run(args):
    terms = terms_from_csv(args.hotwords)
    pcm, wav_sha256 = read_pcm(args.wav)
    reference = args.reference.read_text(encoding='utf-8')
    if len(reference.encode()) > 16384:
        raise ValueError('reference exceeds 16 KiB')
    files = [args.model / name for name in ('conv_frontend.onnx', 'encoder.int8.onnx', 'decoder.int8.onnx')]
    files += sorted(p for p in (args.model / 'tokenizer').rglob('*') if p.is_file())
    if not (args.model / 'tokenizer' / 'vocab.json').is_file():
        raise ValueError('missing Qwen tokenizer')
    report = {'schema': 1, 'model_id': args.model_id, 'model_sha256': {
        str(p.relative_to(args.model)): digest(p) for p in files},
        'probe_sha256': digest(args.probe), 'nominated_library_sha256': digest(args.library),
        'host': platform.platform(), 'machine': platform.machine(), 'provider': 'cpu', 'threads': args.threads,
        'seed': 42, 'max_total_len': 512, 'max_new_tokens': 512, 'temperature': 0.000001, 'top_p': 0.8,
        'sample_rate': 16000, 'samples': len(pcm) // 2, 'pcm_sha256': hashlib.sha256(pcm).hexdigest(),
        'wav_sha256': wav_sha256,
        'reference': reference, 'hotwords': terms, 'pairs': args.pairs, 'timeout_seconds': args.timeout}
    # Exclusive creation prevents replacing previous evidence; reports can contain transcripts.
    fd = os.open(args.report, os.O_CREAT | os.O_EXCL | os.O_WRONLY, 0o600)
    with os.fdopen(fd, 'w', encoding='utf-8') as f:
        command = [str(args.probe.resolve()), str(args.model.resolve()), str(args.threads), str(args.pairs), ','.join(terms)]
        output = b''
        stderr = b''
        failure = None
        try:
            p = subprocess.run(command, input=pcm, capture_output=True, timeout=args.timeout)
            output, stderr = p.stdout, p.stderr
            if p.returncode:
                failure = f'native exit {p.returncode}'
        except subprocess.TimeoutExpired as e:
            output, stderr = e.stdout or b'', e.stderr or b''
            failure = 'native timeout'
        except OSError as e:
            failure = str(e)
        header, rows, errors = parse_output(output, args.pairs, len(pcm) // 2, reference, terms)
        report.update(header=header, rows=rows, errors=([failure] if failure else []) + errors,
                      stderr=stderr.decode('utf-8', errors='replace'),
                      status='failed' if failure or errors else 'complete')
        json.dump(report, f, ensure_ascii=False, indent=2, allow_nan=False)
        f.write('\n')
    return 0 if report['status'] == 'complete' else 1


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    for name in ('probe', 'model', 'library', 'wav', 'reference', 'report'):
        parser.add_argument(name, type=Path)
    parser.add_argument('--model-id', required=True, choices=('qwen3_asr_0_6b_int8', 'qwen3_asr_1_7b_int8'))
    parser.add_argument('--hotwords', required=True)
    parser.add_argument('--threads', type=int, choices=range(1, 17), default=4)
    parser.add_argument('--pairs', type=int, choices=range(1, 6), default=2)
    parser.add_argument('--timeout', type=int, choices=range(1, 601), default=300)
    args = parser.parse_args()
    try:
        return run(args)
    except (ValueError, OSError, wave.Error, EOFError) as error:
        parser.exit(1, f'{error}\n')


if __name__ == '__main__':
    raise SystemExit(main())
