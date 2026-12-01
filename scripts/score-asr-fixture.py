#!/usr/bin/env python3
"""Score technical terms and silence against an exported Performance Testing report."""
import argparse
import hashlib
import json
import re
from pathlib import Path


def words(text):
    return re.findall(r"[^\W_]+", text.lower(), flags=re.UNICODE)


def occurrences(text, term):
    tokens, needle = words(text), words(term)
    if not needle:
        return 0
    return sum(tokens[i:i + len(needle)] == needle for i in range(len(tokens) - len(needle) + 1))


def evaluate(fixture, report):
    expected_hash = fixture.get("sha256")
    if not isinstance(expected_hash, str) or not re.fullmatch(r"[a-f0-9]{64}", expected_hash):
        raise ValueError("Invalid fixture audio SHA-256")
    if report.get("sourceAudioSHA256") != expected_hash:
        raise ValueError("Report audio identity is missing or differs from the fixture")
    reference = fixture["referenceTranscript"]
    is_silence = fixture["id"] == "silence"
    if is_silence != (not reference.strip()):
        raise ValueError("Fixture silence classification disagrees with reference")
    if report["referenceTranscript"].strip() != reference:
        raise ValueError("Report reference transcript differs from the fixture")
    results = []
    for item in report["runs"]:
        run = item["run"]
        hypothesis = run["transcript"]
        terms = []
        for term in fixture["technicalTerms"]:
            expected = occurrences(reference, term)
            actual = occurrences(hypothesis, term)
            terms.append({
                "term": term, "expected": expected, "observed": actual,
                "matched": min(expected, actual),
            })
        total = sum(term["expected"] for term in terms)
        results.append({
            "target": run["target"],
            "accuracy": item.get("accuracy"),
            "benchmarkTiming": run.get("benchmarkTiming"),
            "terms": terms,
            "technicalTermRecall": sum(term["matched"] for term in terms) / total if total else None,
            "silenceOutputWords": len(words(hypothesis)) if is_silence else None,
        })
    return results


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("manifest", type=Path)
    parser.add_argument("fixture")
    parser.add_argument("report", type=Path)
    args = parser.parse_args()
    manifest = json.loads(args.manifest.read_text(encoding="utf-8"))
    fixture = next((f for f in manifest["fixtures"] if f["id"] == args.fixture), None)
    if fixture is None:
        parser.error("Unknown fixture")
    audio = args.manifest.parent / fixture["audio"]
    if hashlib.sha256(audio.read_bytes()).hexdigest() != fixture["sha256"]:
        parser.error("Fixture audio checksum mismatch")
    report = json.loads(args.report.read_text(encoding="utf-8"))
    try:
        results = evaluate(fixture, report)
    except ValueError as error:
        parser.error(str(error))
    print(json.dumps(results, ensure_ascii=False, indent=2))


if __name__ == "__main__":
    main()
