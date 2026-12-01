import Foundation

/// Offline comparison only. Replaces the segmented candidate with one exact
/// contiguous utterance when the baseline established reliable speech evidence.
public enum RecognitionShortUtteranceExperiment {
    public static let maximumDuration: TimeInterval = 10

    public static func candidate(
        samples: [Float],
        sampleRate: Double,
        baseline: RecognitionPipelineValidator.Result
    ) -> RecognitionPipelineValidator.Result {
        guard sampleRate.isFinite, sampleRate > 0, !samples.isEmpty,
            Double(samples.count) / sampleRate <= maximumDuration,
            baseline.summary.acceptedByRecordingPolicy,
            !baseline.chunks.isEmpty
        else { return baseline }

        var speechStart = samples.count
        var speechEnd = 0
        for chunk in baseline.chunks {
            guard chunk.sampleRate == sampleRate, chunk.speechEvidenceAnalyzed else {
                return baseline
            }
            guard let speechRange = chunk.speechRange else { continue }
            guard !speechRange.isEmpty, speechRange.lowerBound >= 0,
                speechRange.upperBound <= chunk.samples.count,
                let captureRange = chunk.captureTimeRange
            else { return baseline }

            let start = (captureRange.lowerBound * sampleRate).rounded()
            guard start.isFinite, start >= 0, start <= Double(samples.count) else {
                return baseline
            }
            let offset = Int(start)
            guard chunk.samples.count <= samples.count - offset,
                samples[offset..<(offset + chunk.samples.count)].elementsEqual(chunk.samples)
            else { return baseline }
            speechStart = min(speechStart, offset + speechRange.lowerBound)
            speechEnd = max(speechEnd, offset + speechRange.upperBound)
        }
        guard speechStart < speechEnd else { return baseline }

        let duration = Double(samples.count) / sampleRate
        let chunk = AudioChunk(
            samples: samples,
            sampleRate: sampleRate,
            boundaryReason: .stopped,
            speechRange: speechStart..<speechEnd,
            speechEvidenceAnalyzed: true,
            captureTimeRange: 0..<duration
        )
        return RecognitionPipelineValidator.Result(
            chunks: [chunk],
            summary: RecognitionPipelineValidationSummary(
                capturedDuration: baseline.summary.capturedDuration,
                minimumAcceptedDuration: baseline.summary.minimumAcceptedDuration,
                acceptedByRecordingPolicy: true,
                chunks: [
                    RecognitionPipelineValidationChunk(
                        boundaryReason: .stopped,
                        duration: duration,
                        speechDuration: Double(speechEnd - speechStart) / sampleRate
                    )
                ]
            )
        )
    }
}
