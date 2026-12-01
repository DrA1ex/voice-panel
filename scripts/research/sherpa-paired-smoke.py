#!/usr/bin/env python3
"""Bounded serial Parakeet research on trusted public/synthetic fixtures only."""
import argparse
import hashlib
import io
import json
import math
import platform
import subprocess
import tempfile
import time
import wave
from pathlib import Path

FILES = ('encoder.int8.onnx', 'decoder.int8.onnx', 'joiner.int8.onnx', 'tokens.txt')
RATE = 16000
MAX_WAV = 120 * RATE * 2 + 65536


def identity(path):
    with path.open('rb') as stream:
        h = hashlib.sha256()
        for block in iter(lambda: stream.read(1024 * 1024), b''):
            h.update(block)
    return {'path': str(path), 'bytes': path.stat().st_size, 'sha256': h.hexdigest()}


def read_fixture(path):
    with path.open('rb') as stream:
        data = stream.read(MAX_WAV + 1)
    if len(data) > MAX_WAV:
        raise ValueError('WAV exceeds research size limit')
    with wave.open(io.BytesIO(data), 'rb') as audio:
        if (audio.getnchannels(), audio.getsampwidth(), audio.getframerate()) != (1, 2, RATE):
            raise ValueError('expected mono 16 kHz PCM16 WAV')
        n = audio.getnframes()
        if not 0 < n <= 120 * RATE:
            raise ValueError('expected 0–120 seconds of audio')
        pcm = audio.readframes(n)
        if len(pcm) != n * 2:
            raise ValueError('truncated PCM')
    return data, pcm


def run_arm(executable, model, pcm_path, mode, samples, threads, timeout, silence):
    command = [str(executable), str(model), str(pcm_path), str(threads)]
    if mode == 'offline':
        command.append('--offline')
    started = time.monotonic()
    row = {'mode': mode}
    try:
        result = subprocess.run(command, capture_output=True, timeout=timeout)
        row.update(exitCode=result.returncode, stderr=result.stderr.decode('utf-8', 'replace'))
        if result.returncode:
            row.update(status='failed', reason='native exit', stdout=result.stdout.decode('utf-8', 'replace'))
        else:
            report = json.loads(result.stdout)
            if (not isinstance(report, dict) or report.get('mode') != mode
                    or report.get('runtimeVersion') != '1.13.2' or report.get('threads') != threads
                    or report.get('provider') != 'cpu' or report.get('sampleRate') != RATE
                    or report.get('acceptedSamples') != samples or not isinstance(report.get('finalText'), str)):
                raise ValueError('native report identity mismatch')
            for field in ('loadSeconds', 'finalizationSeconds', 'peakRSSBytes'):
                value = report.get(field)
                if type(value) not in (int, float) or not math.isfinite(value) or value < 0:
                    raise ValueError('invalid native metric: ' + field)
            nonempty = bool(report['finalText'].strip())
            status = ('unexpected-silence-text' if silence and nonempty else
                      'empty-speech' if not silence and not nonempty else 'ok')
            row.update(status=status, native=report)
    except subprocess.TimeoutExpired as error:
        row.update(status='timeout', stdout=(error.stdout or b'').decode('utf-8', 'replace'),
                   stderr=(error.stderr or b'').decode('utf-8', 'replace'))
    except (ValueError, OSError) as error:
        row.update(status='failed', reason=str(error))
        if 'result' in locals():
            row['stdout'] = result.stdout.decode('utf-8', 'replace')
    row['processWallSeconds'] = time.monotonic() - started
    return row


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    for name in ('executable', 'streaming_model', 'offline_model', 'wav', 'report'):
        parser.add_argument(name, type=Path)
    parser.add_argument('--threads', type=int, default=3)
    parser.add_argument('--repeats', type=int, default=1)
    parser.add_argument('--timeout', type=float, default=120)
    parser.add_argument('--silence', action='store_true', help='Fixture reference is silence')
    args = parser.parse_args()
    if not (1 <= args.threads <= 16 and 1 <= args.repeats <= 3
            and math.isfinite(args.timeout) and 0 < args.timeout <= 300):
        parser.error('threads 1–16, repeats 1–3, timeout (0, 300] seconds')
    if args.report.exists() or args.report.is_symlink():
        parser.error('report path already exists')
    exe, wav = args.executable.resolve(strict=True), args.wav.resolve(strict=True)
    models = {'streaming': args.streaming_model.resolve(strict=True),
              'offline': args.offline_model.resolve(strict=True)}
    if models['streaming'] == models['offline']:
        parser.error('separate streaming and offline exports required')
    data, pcm = read_fixture(wav)
    # Hash before the experiment. No claim of disk-cold measurements.
    report = {'schema': 1, 'host': platform.uname()._asdict(), 'executable': identity(exe),
              'models': {mode: [identity(directory / name) for name in FILES]
                         for mode, directory in models.items()},
              'wavSHA256': hashlib.sha256(data).hexdigest(), 'pcmSHA256': hashlib.sha256(pcm).hexdigest(),
              'samples': len(pcm) // 2, 'threads': args.threads, 'expectedSilence': args.silence,
              'cachePolicy': 'prehashed; process-cold, filesystem cache not controlled', 'runs': []}
    # Only public/synthetic research fixtures: this temporary PCM is not a production import path.
    with tempfile.TemporaryDirectory() as temp:
        pcm_path = Path(temp) / 'fixture.pcm'
        pcm_path.write_bytes(pcm)
        for i in range(args.repeats):
            order = ('streaming', 'offline') if i % 2 == 0 else ('offline', 'streaming')
            for mode in order:
                row = run_arm(exe, models[mode], pcm_path, mode, report['samples'], args.threads,
                              args.timeout, args.silence)
                row['pair'] = i + 1
                report['runs'].append(row)
    with args.report.open('x', encoding='utf-8') as output:
        json.dump(report, output, ensure_ascii=False, indent=2, allow_nan=False)
        output.write('\n')
    return 0 if all(row['status'] == 'ok' for row in report['runs']) else 1


if __name__ == '__main__':
    raise SystemExit(main())
