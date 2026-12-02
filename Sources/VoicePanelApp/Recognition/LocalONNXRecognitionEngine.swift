import Foundation
import VoicePanelCore

final class LocalONNXRecognitionEngine: RecognitionEngine, @unchecked Sendable {
    let audioInputMode: RecognitionAudioInputMode = .vadChunks
    let finalizationTimeout: TimeInterval = 300

    var onUpdate: ((RecognitionUpdate) -> Void)?
    var onFinished: (() -> Void)?
    var onMetrics: ((RecognitionPerformanceMetrics) -> Void)?
    var onChunkOutcome: ((RecognitionChunkOutcome) -> Void)?
    var onError: ((Error) -> Void)?

    var displayName: String { model.title }

    private let model: LocalONNXModelID
    private let runtime: LocalONNXRuntime
    private let policy: OfflineASRChunkPolicy
    private let hallucinationGuardConfiguration: RecognitionHallucinationGuard.Configuration
    private let hallucinationGuard = RecognitionHallucinationGuard()
    private let queue = DispatchQueue(label: "VoicePanel.LocalONNXRecognition", qos: .userInitiated)
    private let lock = NSRecursiveLock()
    private let admittedWork = DispatchGroup()

    private var generation = 0
    private var active = false
    private var finishing = false
    private var pendingCount = 0
    private var nextSequence = 0

    init(
        model: LocalONNXModelID,
        runtime: LocalONNXRuntime,
        policy: OfflineASRChunkPolicy,
        hallucinationGuardConfiguration: RecognitionHallucinationGuard.Configuration = .disabled
    ) {
        self.model = model
        self.runtime = runtime
        self.policy = policy.normalized()
        self.hallucinationGuardConfiguration = hallucinationGuardConfiguration
    }

    func requestAuthorization() async throws {}

    func start(localeIdentifier: String) async throws {
        cancel()
        lock.performLocked {
            generation += 1
            active = true
            finishing = false
            pendingCount = 0
            nextSequence = 0
        }
    }

    func append(_ chunk: AudioChunk) {
        lock.performLocked {
            guard active, !finishing else { return }
            let workGeneration = generation
            let sequence = nextSequence
            nextSequence += 1
            pendingCount += 1
            // Admission and enqueue share the same lock; finish cannot overtake an admitted chunk.
            queue.async(group: admittedWork) { [weak self] in
                self?.process(chunk, generation: workGeneration, sequence: sequence)
            }
            publishMetrics(chunk: chunk, processingDuration: 0)
        }
    }

    private func process(_ chunk: AudioChunk, generation workGeneration: Int, sequence: Int) {
        guard canPublishAcceptedChunk(workGeneration) else { return }
        let started = Date()
        let result: Result<String, Error>
        do {
            result = .success(try transcribeWithRecovery(chunk, generation: workGeneration))
        } catch {
            result = .failure(error)
        }
        let elapsed = Date().timeIntervalSince(started)
        lock.performLocked {
            guard generation == workGeneration, active else { return }
            pendingCount = max(0, pendingCount - 1)
            publishMetrics(chunk: chunk, processingDuration: elapsed, queueDepth: pendingCount)
            guard generation == workGeneration, active else { return }
            switch result {
            case .success(let rawText):
                let text = self.hallucinationGuard.trimmingRepetitionTail(
                    from: rawText, configuration: self.hallucinationGuardConfiguration
                )
                if !text.isEmpty,
                    self.hallucinationGuard.rejectionReason(
                        for: text,
                        chunk: chunk,
                        configuration: self.hallucinationGuardConfiguration
                    ) == nil
                {
                    self.onUpdate?(
                        RecognitionUpdate(
                            segment: TranscriptSegmentUpdate(
                                segmentID: chunk.id,
                                sequence: sequence,
                                stableText: text,
                                partialText: "",
                                kind: .segmentFinal
                            ),
                            shouldDimPartialText: false
                        ))
                }
                guard self.generation == workGeneration, self.active else { return }
                self.onChunkOutcome?(.completed(chunk.id))
            case .failure(let error):
                guard self.generation == workGeneration, self.active else { return }
                self.onChunkOutcome?(.failed(chunk.id, message: error.localizedDescription))
            }
        }
    }

    func finish() {
        lock.performLocked {
            guard active, !finishing else { return }
            finishing = true
            let workGeneration = generation
            queue.async(group: admittedWork) { [weak self] in
                guard let self else { return }
                self.lock.performLocked {
                    guard self.generation == workGeneration, self.active else { return }
                    self.onUpdate?(
                        RecognitionUpdate(
                            segment: TranscriptSegmentUpdate(
                                segmentID: UUID(),
                                sequence: self.nextSequence,
                                stableText: "",
                                partialText: "",
                                kind: .sessionFinal
                            ),
                            shouldDimPartialText: false
                        ))
                    guard self.generation == workGeneration, self.active else { return }
                    self.active = false
                    self.finishing = false
                    self.onFinished?()
                }
            }
        }
    }

    func cancel() {
        lock.performLocked {
            generation += 1
            active = false
            finishing = false
            pendingCount = 0
        }
    }

    func cancelAndDrain() async {
        cancel()
        await withCheckedContinuation { continuation in
            admittedWork.notify(queue: .global()) { continuation.resume() }
        }
    }

    private func transcribeWithRecovery(_ chunk: AudioChunk, generation: Int) throws -> String {
        let boundedChunks = splitToSafeMaximum(chunk)
        var texts: [String] = []
        for bounded in boundedChunks {
            guard canPublishAcceptedChunk(generation) else { throw CancellationError() }
            texts.append(try transcribeWithRetry(bounded, generation: generation))
        }
        return TranscriptTextMerger.merge(texts)
    }

    private func transcribeWithRetry(_ chunk: AudioChunk, generation: Int) throws -> String {
        if hallucinationGuard.shouldSkipDecoding(chunk, configuration: hallucinationGuardConfiguration) {
            return ""
        }
        let samples = LinearAudioResampler.resampleMono(samples: chunk.samples, from: chunk.sampleRate)
        guard !samples.isEmpty else { return "" }

        var lastError: Error = RecognitionEngineError.localONNXInferenceFailed(model.title)
        for _ in 0...policy.retryCount {
            guard canPublishAcceptedChunk(generation) else { throw CancellationError() }
            do { return try runtime.transcribe(samples: samples) } catch { lastError = error }
        }

        let split = policy.split(
            AudioChunk(
                samples: samples,
                sampleRate: 16_000,
                boundaryReason: chunk.boundaryReason,
                trailingOverlapDuration: chunk.trailingOverlapDuration
            ))
        guard split.count > 1 else { throw lastError }
        return try TranscriptTextMerger.merge(
            split.map { part in
                guard canPublishAcceptedChunk(generation) else { throw CancellationError() }
                if hallucinationGuard.shouldSkipDecoding(part, configuration: hallucinationGuardConfiguration) {
                    return ""
                }
                return try runtime.transcribe(samples: part.samples)
            })
    }

    private func splitToSafeMaximum(_ chunk: AudioChunk) -> [AudioChunk] {
        let maxSamples = max(1, Int(policy.maximumDuration * chunk.sampleRate))
        guard chunk.samples.count > maxSamples else { return [chunk] }
        let overlap = max(0, Int(policy.overlapDuration * chunk.sampleRate))
        let step = max(1, maxSamples - overlap)
        var chunks: [AudioChunk] = []
        var start = 0
        while start < chunk.samples.count {
            let end = min(chunk.samples.count, start + maxSamples)
            chunks.append(
                AudioChunk(
                    samples: Array(chunk.samples[start..<end]),
                    sampleRate: chunk.sampleRate,
                    boundaryReason: end == chunk.samples.count ? chunk.boundaryReason : .maximumDuration,
                    trailingOverlapDuration: end == chunk.samples.count
                        ? chunk.trailingOverlapDuration
                        : Double(max(0, end - min(chunk.samples.count, start + step)))
                            / chunk.sampleRate
                ))
            if end == chunk.samples.count { break }
            start += step
        }
        return chunks
    }

    private func publishMetrics(
        chunk: AudioChunk,
        processingDuration: TimeInterval,
        queueDepth: Int? = nil
    ) {
        onMetrics?(
            RecognitionPerformanceMetrics(
                engineName: displayName,
                queueDepth: queueDepth ?? lock.performLocked { pendingCount },
                chunkDuration: chunk.duration,
                processingDuration: processingDuration
            ))
    }

    private func canPublishAcceptedChunk(_ expectedGeneration: Int) -> Bool {
        lock.performLocked {
            RecognitionQueuedResultPolicy.shouldPublish(
                generationMatches: generation == expectedGeneration,
                sessionIsActive: active
            )
        }
    }
}

extension NSRecursiveLock {
    fileprivate func performLocked<T>(_ body: () throws -> T) rethrows -> T {
        lock()
        defer { unlock() }
        return try body()
    }
}
