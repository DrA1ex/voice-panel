#!/usr/bin/env python3
"""Run the pinned transcribe.cpp CLI on one reusable PCM sample; no downloads."""
import argparse
import hashlib
import json
import math
import platform
import resource
import stat
import subprocess
import tempfile
import time
import wave
from pathlib import Path


def stamp(info):
    return (info.st_dev, info.st_ino, info.st_size, info.st_mtime_ns, info.st_ctime_ns)


def identity(path):
    before = path.stat()
    if not stat.S_ISREG(before.st_mode):
        raise ValueError(f'not a regular file: {path}')
    with path.open('rb') as stream:
        digest = hashlib.sha256()
        for block in iter(lambda: stream.read(1024 * 1024), b''):
            digest.update(block)
    if stamp(before) != stamp(path.stat()):
        raise ValueError(f'input changed while hashing: {path}')
    return {'path': str(path), 'bytes': before.st_size, 'sha256': digest.hexdigest(),
            'file_stamp': list(stamp(before))}


def write_report(path, report):
    with path.open('x', encoding='utf-8') as output:
        json.dump(report, output, ensure_ascii=False, indent=2, allow_nan=False)
        output.write('\n')


def diagnostic_text(value):
    return value.decode('utf-8', 'replace') if isinstance(value, bytes) else (value or '')


def parse_rows(output, sample, passes, duration):
    rows = [json.loads(line) for line in output.splitlines() if line.strip()]
    if (len(rows) != passes + 1 or not all(isinstance(row, dict) for row in rows)
            or rows[0].get('type') != 'batch_header'):
        raise ValueError('unexpected batch header or result count')
    load = rows[0]['load_ms']
    if not math.isfinite(load) or load < 0:
        raise ValueError('invalid load timing')
    for row in rows[1:]:
        if row.get('file') != str(sample) or 'error' in row or not isinstance(row.get('text'), str):
            raise ValueError(f'failed or unexpected recognition: {row}')
        timings = [row[key] for key in ('mel_ms', 'encode_ms', 'decode_ms')]
        if any(not math.isfinite(value) or value < 0 for value in timings):
            raise ValueError('invalid inference timing')
        row['compute_rtf'] = sum(timings) / (1000 * duration)
    return load, rows[1:]


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    for name in ('cli', 'model', 'sample', 'report'):
        parser.add_argument(name, type=Path)
    parser.add_argument('--revision', required=True, help='Built transcribe.cpp git revision')
    parser.add_argument('--variant', required=True, help='Checkpoint and quantization')
    parser.add_argument('--language', required=True, help='Explicit language code, or auto (no CLI language hint)')
    parser.add_argument('--backend', required=True, choices=('cpu', 'cpu_accel', 'metal', 'auto'))
    parser.add_argument('--threads', type=int, required=True)
    parser.add_argument('--passes', type=int, default=5)
    parser.add_argument('--timeout', type=float, default=600)
    parser.add_argument('--failure-report', type=Path, help='Retain unsuccessful/partial CLI output separately')
    args = parser.parse_args()
    if args.passes < 2 or not math.isfinite(args.timeout) or args.timeout <= 0 or args.threads < 1:
        parser.error('need at least two passes, positive threads and a positive finite timeout')
    if platform.system() not in ('Darwin', 'Linux'):
        parser.error('RSS units are supported on macOS and Linux only')
    cli, model, sample = (p.resolve(strict=True) for p in (args.cli, args.model, args.sample))
    if '\n' in str(sample) or '\r' in str(sample) or str(sample).endswith((' ', '\t')):
        parser.error('sample path cannot contain line breaks or end with whitespace (CLI batch format)')
    if args.report.exists() or args.report.is_symlink():
        parser.error('report path already exists')
    if args.failure_report is not None:
        if (args.failure_report.exists() or args.failure_report.is_symlink()
                or args.failure_report.resolve() == args.report.resolve()):
            parser.error('failure report path must be distinct and unused')
    inputs = {'cli': cli, 'model': model, 'sample': sample}
    # Prehashing warms filesystem caches; process-cold is not disk-cold.
    before = {name: identity(path) for name, path in inputs.items()}
    with wave.open(str(sample), 'rb') as audio:
        if (audio.getnchannels(), audio.getframerate(), audio.getsampwidth()) != (1, 16000, 2):
            parser.error('sample must be mono 16 kHz PCM16 WAV')
        frames = audio.getnframes()
        duration = frames / 16000
        # Validate the declared data size without buffering the whole sample.
        remaining = frames
        while remaining:
            block = audio.readframes(min(remaining, 16000))
            if not block or len(block) % 2:
                parser.error('truncated PCM sample')
            remaining -= len(block) // 2
    if duration <= 0:
        parser.error('empty sample')
    report = {
        'schema': 1, 'host': platform.uname()._asdict(), 'revision': args.revision,
        'variant': args.variant, 'language': args.language, 'requested_backend': args.backend,
        'threads': args.threads, 'timestamps': 'none',
        'language_hint': None if args.language == 'auto' else args.language,
        **before, 'duration_seconds': duration,
        'cache_policy': 'prehashed; process-cold, filesystem cache not controlled',
    }
    result = None
    wall_seconds = None
    started = time.monotonic()
    try:
        with tempfile.TemporaryDirectory() as tmp:
            batch = Path(tmp) / 'samples.list'
            batch.write_text((str(sample) + '\n') * args.passes, encoding='utf-8')
            command = [str(cli), '-m', str(model), '--backend', args.backend,
                       '--threads', str(args.threads), '--timestamps', 'none', '--batch', str(batch), '--batch-jsonl', '--batch-size', '1']
            # The pinned API uses NULL for autodetect; a literal "auto" is an
            # unsupported language code. Omit the CLI flag, not the report label.
            if args.language != 'auto':
                command.extend(['--language', args.language])
            started = time.monotonic()
            result = subprocess.run(command, capture_output=True, timeout=args.timeout)
            wall_seconds = time.monotonic() - started
            rss = resource.getrusage(resource.RUSAGE_CHILDREN).ru_maxrss
        if result.returncode:
            raise ValueError(f'CLI exited {result.returncode}: {diagnostic_text(result.stderr)}\n'
                             f'{diagnostic_text(result.stdout)}')
        load, rows = parse_rows(result.stdout.decode('utf-8'), sample, args.passes, duration)
        for name, path in inputs.items():
            if identity(path) != before[name]:
                raise ValueError(f'{name} input changed during experiment: {path}')
    except (OSError, ValueError, TypeError, KeyError, subprocess.TimeoutExpired) as error:
        if args.failure_report is not None:
            output = error if isinstance(error, subprocess.TimeoutExpired) else result
            write_report(args.failure_report, dict(
                report, status='failed', reason=str(error), requested_passes=args.passes,
                exit_code=None if result is None else result.returncode,
                process_wall_seconds=wall_seconds if wall_seconds is not None else time.monotonic() - started,
                stdout=diagnostic_text(getattr(output, 'stdout', None)),
                stderr=diagnostic_text(getattr(output, 'stderr', None))))
        raise SystemExit(str(error)) from error
    report.update(
        reported_load_ms=load, process_wall_seconds=wall_seconds,
        child_peak_rss_bytes=rss if platform.system() == 'Darwin' else rss * 1024,
        passes=rows, stderr=diagnostic_text(result.stderr))
    # Never overwrite previous evidence or the input files.
    write_report(args.report, report)


if __name__ == '__main__':
    main()
