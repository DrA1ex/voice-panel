#!/usr/bin/env python3
"""Sample a running VoicePanel process during a benchmark or idle window."""
import argparse
import json
import math
import subprocess
import time


def cpu_seconds(value):
    day, separator, clock = value.rpartition("-")
    fields = clock.split(":")
    if len(fields) not in (2, 3):
        raise ValueError(f"Unsupported CPU time: {value}")
    seconds = float(fields[-1]) + 60 * int(fields[-2])
    if len(fields) == 3:
        seconds += 3600 * int(fields[0])
    if separator:
        seconds += 86400 * int(day)
    return seconds


def sample(pid):
    output = subprocess.check_output(
        ["ps", "-p", str(pid), "-o", "lstart=", "-o", "rss=", "-o", "time="],
        text=True,
    ).strip()
    identity, rss, cpu = output.rsplit(None, 2)
    return identity, int(rss) * 1024, cpu_seconds(cpu)


def measure(pid, duration, interval, mode, read=sample, clock=time.monotonic, sleep=time.sleep):
    if not (math.isfinite(duration) and math.isfinite(interval) and duration > 0 and interval > 0):
        raise ValueError("Duration and interval must be finite and positive")
    started = clock()
    identity, peak_rss, initial_cpu = read(pid)
    initial_time = clock()
    count = 1
    last_cpu = initial_cpu
    last_time = initial_time
    deadline = started + duration
    next_sample = started + interval
    while True:
        sleep(max(0, min(deadline, next_sample) - clock()))
        current_identity, rss, cpu = read(pid)
        last_time = clock()
        if identity != current_identity or cpu < last_cpu:
            raise ValueError("Process identity changed or CPU counter regressed")
        peak_rss = max(peak_rss, rss)
        last_cpu = cpu
        count += 1
        if last_time >= deadline:
            break
        next_sample = last_time + interval
    elapsed = last_time - initial_time
    return {
        "mode": mode,
        "pid": pid,
        "processStart": identity,
        "elapsedSeconds": elapsed,
        "requestedIntervalSeconds": interval,
        "sampleCount": count,
        "sampledPeakRSSBytes": peak_rss,
        "processCPUSeconds": last_cpu - initial_cpu,
        "meanCPUPercent": 100 * (last_cpu - initial_cpu) / elapsed if elapsed > 0 else None,
    }


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("pid", type=int)
    parser.add_argument("--mode", choices=("benchmark", "idle"), required=True)
    parser.add_argument("--duration", type=float, default=30)
    parser.add_argument("--interval", type=float, default=0.25)
    args = parser.parse_args()
    if args.pid <= 0:
        parser.error("PID must be positive")
    try:
        result = measure(args.pid, args.duration, args.interval, args.mode)
    except (ValueError, OSError, subprocess.SubprocessError) as error:
        parser.error(str(error))
    print(json.dumps(result, indent=2))


if __name__ == "__main__":
    main()
