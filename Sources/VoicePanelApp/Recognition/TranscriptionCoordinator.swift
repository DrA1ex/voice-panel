import AppKit
import Combine
import CoreAudio
import VoicePanelCore

private final class LatestCaptureMetricsMailbox: @unchecked Sendable {
    struct PendingMetrics {
        let operationID: UUID
        let metrics: AudioCaptureMetrics
    }

    private let lock = NSLock()
    private var pending: PendingMetrics?

    func submit(_ metrics: AudioCaptureMetrics, operationID: UUID) {
        lock.performMetricsMailboxLocked {
            pending = PendingMetrics(operationID: operationID, metrics: metrics)
        }
    }

    func takeLatest() -> PendingMetrics? {
        lock.performMetricsMailboxLocked {
            defer { pending = nil }
            return pending
        }
    }
}

extension NSLock {
    fileprivate func performMetricsMailboxLocked<T>(_ body: () throws -> T) rethrows -> T {
        lock()
        defer { unlock() }
        return try body()
    }
}

@MainActor
final class TranscriptionCoordinator {
    let state: AppState
    let settings: AppSettings

    var onShowCompactPanel: (() -> Void)?
    var onHideCompactPanel: (() -> Void)?
    var onShowFullTranscript: (() -> Void)?
    var onHideFullTranscript: (() -> Void)?

    private let dictationDelivery = DictationDeliveryService()
    private let textNaturalizer = LocalTextNaturalizer()
    private(set) var dictationTarget: DictationTarget?
    private var lastDictation = ""
    private var applicationSession = ApplicationDictationSession<AppSettings.DictationSessionConfiguration>()
    private var applicationConfiguration: AppSettings.DictationSessionConfiguration? {
        applicationSession.configuration
    }

    private func endApplicationSession() {
        applicationSession.end()
        state.sessionUsesAppleSpeechDraft = nil
    }

    private var currentVADConfiguration: VoiceActivityDetector.Configuration {
        applicationConfiguration?.effective.voiceActivityConfiguration ?? settings.makeVADConfiguration()
    }

    private var currentDetectionMode: VoiceActivityDetectionMode {
        applicationConfiguration?.effective.tuning.voiceActivityDetectionMode
            ?? settings.effectiveVoiceActivityDetectionMode
    }

    private var currentHallucinationGuardConfiguration: RecognitionHallucinationGuard.Configuration {
        applicationConfiguration?.hallucinationGuard ?? settings.hallucinationGuardConfiguration
    }

    private let audioCapture: AudioCaptureService
    private let history: HistoryModel
    private let whisperModels: WhisperModelManager
    private let whisperRuntime: WhisperRuntimeManager
    private let whisperDraftRuntime: WhisperRuntimeManager
    private let gigaAMModels: GigaAMModelManager
    private let gigaAMRuntime: GigaAMRuntimeManager
    private let gigaAMDraftRuntime: GigaAMRuntimeManager
    private let localONNXModels: LocalONNXModelManager
    private let localONNXRuntime: LocalONNXRuntimeManager
    private let sileroVADModels: SileroVADModelManager
    private let russianCorrectionModels: RussianCorrectionModelManager
    private let russianCorrectionRuntime: RussianTextCorrectionRuntimeManager
    private let inputDeviceMonitor = AudioInputDeviceMonitor()
    private let diagnostics = DiagnosticLogger.shared
    private let captureMetricsMailbox = LatestCaptureMetricsMailbox()
    private let liveBenchmarkEnabled = ProcessInfo.processInfo.environment["VOICEPANEL_ASR_BENCHMARK"] == "1"
    private var liveBenchmark: RecognitionLiveBenchmark?
    private let debugAudioRecordingStore = DebugAudioRecordingStore()
    private var capturedAudioSessionID: UUID?
    private var historyAudioCapture: HistoryAudioCaptureBuffer?
    private var pendingHistoryAudio: Data?
    private var retainsHistoryAudioForSession = false
    private var historyModelIdentifier: String?
    private var historyProfileIdentifier: String?
    private var sourceHistoryRecordID: UUID?
    private var recognitionEngine: RecognitionEngine?
    private var localFileRequest: LocalFileTranscriptionSession?
    private var recognitionState: AppState {
        localFileRequest?.state ?? state
    }

    private var startTask: Task<Void, Never>?
    private var inputReconnectTask: Task<Void, Never>?
    private var inputRecoveryID = UUID()
    private var cancellables = Set<AnyCancellable>()
    private var lastHistoryCheckpointText = ""
    private var lastHistoryCheckpointAt = Date.distantPast
    private var hotKeyReleaseStopTask: Task<Void, Never>?
    private var finalizationTimeoutTask: Task<Void, Never>?
    private var finalizationCompletionTask: Task<Void, Never>?
    private var transcriptPostProcessingTask: Task<Void, Never>?
    private var operationID = UUID()
    private var finalizedOperationID: UUID?
    private var recordingInitiator: RecordingControlSource?
    private var recordingStartedAt: Date?
    private var currentHistoryRecordID: UUID?
    private var importedAudioDuration: TimeInterval?
    private var importedChunkWaiters: [UUID: CheckedContinuation<RecognitionChunkOutcome, Never>] = [:]
    private var importFallbackDescription: String?
    private var pendingRecognitionUpdates: [RecognitionUpdate] = []
    private var recognitionUpdateFlushTask: Task<Void, Never>?
    private var stopAfterPreparation = false
    private var currentEngineName = "Apple Speech"
    private var engineDidFinish = false
    private var finalizationStartedAt: Date?
    private let minimumAcceptedRecordingDuration = RecordingStopPolicy.defaultMinimumDuration
    private let minimumFinalizationFeedbackDuration: TimeInterval = 0.35

    var canToggleRecordingFromMenu: Bool {
        state.exclusiveRecognitionAdmission == nil
            && recordingInitiator?.requiresManualStop == true
            && (state.phase == .preparing || state.phase == .listening)
    }

    /// C's benchmark runner holds this lease through actual native cleanup.
    /// Its own running flag and UI phase are not termination acknowledgements.
    func beginBenchmarkAdmission() -> UUID? {
        guard !audioCapture.hasActiveSession else { return nil }
        return state.reserveRecognitionAdmission {
            audioCapture.closeLingeringMicrophone()
        }
    }

    func endBenchmarkAdmission(_ id: UUID) {
        state.releaseRecognitionAdmission(id)
    }

    init(
        state: AppState,
        settings: AppSettings,
        history: HistoryModel,
        whisperModels: WhisperModelManager,
        whisperRuntime: WhisperRuntimeManager,
        whisperDraftRuntime: WhisperRuntimeManager,
        gigaAMModels: GigaAMModelManager,
        gigaAMRuntime: GigaAMRuntimeManager,
        gigaAMDraftRuntime: GigaAMRuntimeManager,
        localONNXModels: LocalONNXModelManager,
        localONNXRuntime: LocalONNXRuntimeManager,
        sileroVADModels: SileroVADModelManager,
        russianCorrectionModels: RussianCorrectionModelManager,
        russianCorrectionRuntime: RussianTextCorrectionRuntimeManager,
        audioCapture: AudioCaptureService = AudioCaptureService(),
        monitorsAudioInputDevices: Bool = true
    ) {
        self.state = state
        self.settings = settings
        self.history = history
        self.whisperModels = whisperModels
        self.whisperRuntime = whisperRuntime
        self.whisperDraftRuntime = whisperDraftRuntime
        self.gigaAMModels = gigaAMModels
        self.gigaAMRuntime = gigaAMRuntime
        self.gigaAMDraftRuntime = gigaAMDraftRuntime
        self.localONNXModels = localONNXModels
        self.localONNXRuntime = localONNXRuntime
        self.sileroVADModels = sileroVADModels
        self.russianCorrectionModels = russianCorrectionModels
        self.russianCorrectionRuntime = russianCorrectionRuntime
        self.audioCapture = audioCapture
        if monitorsAudioInputDevices {
            inputDeviceMonitor.onChange = { [weak self] event in
                Task { @MainActor in self?.audioInputDeviceDidChange(event) }
            }
            inputDeviceMonitor.start()
        }
        // This must run independently of display refreshes: a hidden panel or
        // an empty metrics mailbox must not disable stalled-input recovery.
        Timer.publish(every: 0.25, on: .main, in: .common)
            .autoconnect()
            .sink { [weak self] _ in self?.checkAudioCaptureLiveness() }
            .store(in: &cancellables)
        settings.$recognitionVocabularyLearningEnabled
            .sink { [weak self] enabled in
                if !enabled { self?.state.clearVocabularyLearning() }
            }
            .store(in: &cancellables)
        settings.$textNaturalizationUnloadPolicy
            .sink { [weak self] policy in self?.textNaturalizer.setUnloadPolicy(policy) }
            .store(in: &cancellables)
        settings.$textNaturalizationEnabled.dropFirst()
            .sink { [weak self] enabled in
                if !enabled { self?.textNaturalizer.unload() }
            }
            .store(in: &cancellables)
        settings.$textNaturalizationModel.dropFirst()
            .sink { [weak self] _ in self?.textNaturalizer.unload() }
            .store(in: &cancellables)
        settings.$outputScriptEnabled.dropFirst()
            .sink { [weak self] enabled in
                if enabled { self?.textNaturalizer.unload() }
            }
            .store(in: &cancellables)
        settings.$voiceProcessingEnabled.dropFirst()
            .sink { [weak self] _ in
                self?.audioCapture.closeLingeringMicrophone()
                self?.audioCapture.resetVoiceProcessingFailure()
                self?.state.inputDeviceWarning = nil
            }
            .store(in: &cancellables)
        settings.$microphoneLingerEnabled.dropFirst()
            .sink { [weak self] _ in self?.audioCapture.closeLingeringMicrophone() }
            .store(in: &cancellables)
        settings.$microphonePrePressEnabled.dropFirst()
            .sink { [weak self] _ in self?.audioCapture.closeLingeringMicrophone() }
            .store(in: &cancellables)
        settings.$selectedInputDeviceID.dropFirst()
            .sink { [weak self] _ in
                self?.audioCapture.closeLingeringMicrophone()
                self?.audioCapture.resetVoiceProcessingFailure()
            }
            .store(in: &cancellables)
        let workspaceNotifications = NSWorkspace.shared.notificationCenter
        workspaceNotifications.publisher(for: NSWorkspace.willSleepNotification)
            .merge(with: workspaceNotifications.publisher(for: NSWorkspace.didWakeNotification))
            .sink { [weak self] _ in self?.audioCapture.closeLingeringMicrophone() }
            .store(in: &cancellables)
        observeRuntimePreparation()
    }

    func unloadNaturalizationModel() {
        textNaturalizer.unload()
    }

    func closeLingeringMicrophone() {
        audioCapture.closeLingeringMicrophone()
    }

    func startHotKeyRecording() {
        guard state.exclusiveRecognitionAdmission == nil else { return }
        if state.phase == .monitoring { stopMonitoring() }
        if stopAfterPreparation,
            recordingInitiator == .hotKeyHold,
            state.phase == .preparing
        {
            do {
                guard
                    try audioCapture.resumeCaptureAfterDeferredStop(
                        selectedDeviceID: validatedInputSelection()
                    )
                else { throw AudioCaptureError.noDeferredCapture }
                stopAfterPreparation = false
                liveBenchmark?.clearRelease()
                state.statusMessage = "Recording · preparing recognizer"
                diagnostics.info("Deferred preparation stop cancelled by a new hot-key press")
            } catch {
                diagnostics.error(
                    "Could not resume preparation capture",
                    metadata: ["error": error.localizedDescription]
                )
                cancelCurrentSession()
                state.fail(error.localizedDescription)
            }
            return
        }
        if hotKeyReleaseStopTask != nil,
            recordingInitiator == .hotKeyHold,
            state.phase == .preparing || state.phase == .listening
        {
            hotKeyReleaseStopTask?.cancel()
            hotKeyReleaseStopTask = nil
            audioCapture.cancelAdaptiveReleaseTail()
            liveBenchmark?.clearRelease()
            state.statusMessage =
                state.phase == .preparing
                ? "Preparing · hold hot key to record"
                : "Hold hot key to record · \(recognitionEngine?.displayName ?? currentEngineName)"
            diagnostics.info("Scheduled hot-key release stop cancelled by a new press")
            return
        }
        applyRecordingDecision(for: .hotKeyPressed)
    }

    func stopHotKeyRecording() {
        guard state.exclusiveRecognitionAdmission == nil else { return }
        if recordingInitiator == .hotKeyHold,
            state.phase == .preparing || state.phase == .listening
        {
            liveBenchmark?.released()
        }
        let adaptive = settings.hotKeyReleaseTailAdaptive
        let delay = HotKeyReleaseTailPolicy.scheduledDuration(
            isEnabled: settings.hotKeyReleaseTailEnabled,
            configuredDuration: adaptive
                ? HotKeyReleaseTailPolicy.Adaptive.baseDuration : settings.hotKeyReleaseTailDuration,
            phase: recordingControlPhase,
            source: recordingInitiator
        )
        guard delay > 0 else {
            applyRecordingDecision(for: .hotKeyReleased)
            return
        }

        hotKeyReleaseStopTask?.cancel()
        if adaptive {
            audioCapture.beginAdaptiveReleaseTail()
        } else {
            audioCapture.cancelAdaptiveReleaseTail()
        }
        let expectedOperationID = operationID
        state.statusMessage = "Capturing the end of the phrase…"
        diagnostics.info(
            "Hot-key release tail scheduled",
            metadata: ["delaySeconds": String(format: "%.3f", delay), "adaptive": String(adaptive)]
        )
        hotKeyReleaseStopTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard let self else { return }
            while adaptive, !Task.isCancelled, self.operationID == expectedOperationID,
                self.recordingControlPhase == .preparing || self.recordingControlPhase == .listening,
                !self.audioCapture.adaptiveReleaseTailShouldFinish
            {
                try? await Task.sleep(for: .milliseconds(20))
            }
            guard !Task.isCancelled, self.operationID == expectedOperationID else { return }
            self.hotKeyReleaseStopTask = nil
            self.audioCapture.cancelAdaptiveReleaseTail()
            self.applyRecordingDecision(for: .hotKeyReleased)
        }
    }

    func latchHotKeyRecording() {
        guard state.exclusiveRecognitionAdmission == nil else { return }
        hotKeyReleaseStopTask?.cancel()
        hotKeyReleaseStopTask = nil
        audioCapture.cancelAdaptiveReleaseTail()
        if stopAfterPreparation,
            recordingInitiator == .hotKeyHold,
            state.phase == .preparing
        {
            do {
                guard
                    try audioCapture.resumeCaptureAfterDeferredStop(
                        selectedDeviceID: validatedInputSelection()
                    )
                else { throw AudioCaptureError.noDeferredCapture }
            } catch {
                diagnostics.error(
                    "Could not resume capture before latching",
                    metadata: ["error": error.localizedDescription]
                )
                cancelCurrentSession()
                state.fail(error.localizedDescription)
                return
            }
        }
        stopAfterPreparation = false
        applyRecordingDecision(for: .latchHotKey)
    }

    func toggleMenuRecording() {
        guard state.exclusiveRecognitionAdmission == nil else { return }
        if state.phase == .monitoring { stopMonitoring() }
        applyRecordingDecision(for: .menuToggle)
    }

    private func applyRecordingDecision(for event: RecordingControlEvent) {
        switch RecordingControlPolicy.decide(
            event: event,
            phase: recordingControlPhase,
            activeSource: recordingInitiator
        ) {
        case .start(let source): startRecording(initiator: source)
        case .stop: stopRecording()
        case .cancelPreparation: cancelCurrentSession()
        case .finishPreparationThenStop:
            guard audioCapture.hasActiveSession else {
                diagnostics.info("Hot key released before microphone capture started")
                cancelCurrentSession(showFeedback: false)
                break
            }
            stopAfterPreparation = true
            audioCapture.pauseCaptureForDeferredStop()
            state.statusMessage = "Finishing captured audio when the recognizer is ready…"
            diagnostics.info("Hot-key release deferred until preparation finishes")
        case .latchHotKey:
            liveBenchmark?.clearRelease()
            stopAfterPreparation = false
            recordingInitiator = .hotKeyLatched
            state.latchHotKeyRecording()
            state.statusMessage =
                state.phase == .preparing
                ? "Preparing · release the hot key"
                : "Recording · press Stop when finished"
            diagnostics.info("Hot-key recording latched for manual stop")
        case .none: break
        }
    }

    private var recordingControlPhase: RecordingControlPhase {
        switch state.phase {
        case .idle, .result, .failed, .cancelled, .monitoring: return .idle
        case .preparing: return .preparing
        case .listening: return .listening
        case .stopping, .finalizing: return .finalizing
        }
    }

    func startRecording(initiator: RecordingControlSource = .menu) {
        guard state.canStartRecording else { return }
        let requestedAt = AudioCaptureService.captureClockNow

        persistEditedResultIfNeeded()
        inputReconnectTask?.cancel()
        inputReconnectTask = nil
        hotKeyReleaseStopTask?.cancel()
        hotKeyReleaseStopTask = nil
        audioCapture.cancelAdaptiveReleaseTail()
        finalizationTimeoutTask?.cancel()
        finalizationTimeoutTask = nil
        finalizationCompletionTask?.cancel()
        finalizationCompletionTask = nil
        transcriptPostProcessingTask?.cancel()
        transcriptPostProcessingTask = nil
        finalizationStartedAt = nil
        dictationDelivery.cancelPending()
        operationID = UUID()
        finalizedOperationID = nil
        liveBenchmark = liveBenchmarkEnabled ? RecognitionLiveBenchmark() : nil
        recordingInitiator = initiator
        dictationTarget = DictationDeliveryService.foregroundTarget()
        applicationSession.begin(
            bundleIdentifier: dictationTarget?.bundleIdentifier,
            profiles: settings.applicationDictationProfiles,
            resolve: settings.makeDictationSessionConfiguration
        )
        stopAfterPreparation = false
        recordingStartedAt = nil
        currentHistoryRecordID = nil
        prepareHistorySession()
        lastHistoryCheckpointText = ""
        lastHistoryCheckpointAt = .distantPast
        importedAudioDuration = nil
        importFallbackDescription = nil
        cancelImportedChunkWaiters()
        cancelRecognitionUpdateFlush(discardPending: true)
        engineDidFinish = false
        diagnostics.info(
            "Recording preparation started",
            metadata: [
                "backend": settings.recognitionBackend.rawValue,
                "initiator": String(describing: initiator),
                "microphoneActive": "false",
            ]
        )

        let currentOperationID = operationID
        state.resetForNewSession(source: initiator)
        state.sessionUsesAppleSpeechDraft = applicationConfiguration?.usesAppleSpeechDraft
        state.inputDeviceWarning = nil
        state.phase = .preparing
        state.activeEngineName = settings.recognitionBackend.title
        state.updatePreparation(
            status: initialRecordingPreparationStatus,
            waitingForRecognizer: true
        )

        startTask?.cancel()
        startTask = Task { [weak self] in
            guard let self else { return }
            do {
                try await AudioCaptureService.requestMicrophonePermission()
                try Task.checkCancellation()
                guard self.operationID == currentOperationID else { return }

                self.beginDebugAudioRecordingIfEnabled(sessionID: currentOperationID)
                let vadConfiguration = self.currentVADConfiguration
                self.configureAudioCallbacks(sendToRecognizer: false, engine: nil)
                self.state.currentLevelDB = -90
                self.state.noiseFloorDB = vadConfiguration.initialNoiseFloorDB
                self.state.thresholdDB = vadConfiguration.threshold(
                    for: vadConfiguration.initialNoiseFloorDB
                )
                self.state.voiceActivityState = .silence
                try self.audioCapture.startPreparationCapture(
                    selectedDeviceID: self.validatedInputSelection(),
                    vadConfiguration: vadConfiguration,
                    voiceProcessingEnabled: self.settings.voiceProcessingEnabled,
                    reuseLingeringMicrophone: self.settings.microphoneLingerEnabled,
                    requestedAt: requestedAt,
                    includePrePressAudio: initiator == .hotKeyHold && self.settings.microphonePrePressEnabled
                )
                if let warning = self.audioCapture.currentVoiceProcessingWarning {
                    self.state.inputDeviceWarning = warning
                }
                self.recordingStartedAt = Date()
                self.onShowCompactPanel?()
                self.state.updatePreparation(
                    status: "Recording · preparing recognizer…",
                    waitingForRecognizer: true
                )
                self.diagnostics.info(
                    "Audio capture started before recognition engine",
                    metadata: [
                        "backend": self.settings.recognitionBackend.rawValue,
                        "inputDevice": String(self.settings.selectedInputDeviceID),
                    ]
                )

                self.liveBenchmark?.preparingEngine()
                let engine = try await self.makeRecognitionEngine()
                try Task.checkCancellation()
                guard self.operationID == currentOperationID else {
                    await engine.cancelAndDrain()
                    return
                }

                self.recognitionEngine = engine
                self.currentEngineName = engine.displayName
                self.state.activeEngineName = engine.displayName
                self.configureRecognitionCallbacks(for: engine)
                self.diagnostics.info(
                    "Recognition engine prepared while microphone capture continued",
                    metadata: [
                        "engine": engine.displayName,
                        "inputMode": String(describing: engine.audioInputMode),
                    ]
                )

                try await engine.requestAuthorization()
                try Task.checkCancellation()
                self.state.recognitionUsesAudioChunks = engine.audioInputMode != .continuousBuffers
                try await engine.start(localeIdentifier: self.settings.activeLanguageIdentifier)
                try Task.checkCancellation()
                guard self.operationID == currentOperationID else {
                    await engine.cancelAndDrain()
                    return
                }
                self.state.hasLiveDraftText = engine.providesLiveDraft

                self.state.updatePreparation(
                    status: "Preparing voice detection…",
                    waitingForRecognizer: true
                )
                let sileroVAD = try await self.prepareVoiceActivityRuntime()
                try Task.checkCancellation()
                guard self.operationID == currentOperationID else {
                    await engine.cancelAndDrain()
                    return
                }

                self.configureAudioCallbacks(sendToRecognizer: true, engine: engine)
                let segmenterConfiguration = self.segmenterConfiguration()
                let detectionMode = self.currentDetectionMode
                let suppressSilence =
                    (engine.audioInputMode == .continuousBuffers
                        || engine.audioInputMode == .continuousBuffersAndVADChunks)
                    && self.settings.suppressDetectedSilence
                let minimumChunkDeliveryDuration =
                    engine.audioInputMode == .continuousBuffers
                    ? 0
                    : self.minimumAcceptedRecordingDuration
                let includeExtendedPreparationAudio =
                    self.settings.includeAudioCapturedWhilePreparing
                let audioCapture = self.audioCapture
                let activation = await Task.detached(priority: .userInitiated) {
                    audioCapture.activatePreparedCapture(
                        vadConfiguration: vadConfiguration,
                        segmenterConfiguration: segmenterConfiguration,
                        detectionMode: detectionMode,
                        sileroVAD: sileroVAD,
                        suppressSilenceInRecognizer: suppressSilence,
                        minimumChunkDeliveryDuration: minimumChunkDeliveryDuration,
                        includeExtendedPreparationAudio: includeExtendedPreparationAudio
                    )
                }.value

                guard self.operationID == currentOperationID else {
                    _ = self.audioCapture.stop(flushFinalChunk: false)
                    await engine.cancelAndDrain()
                    return
                }

                self.liveBenchmark?.recognizerReady()
                self.state.clearPreparation()
                self.state.phase = .listening
                self.diagnostics.info(
                    "Prepared audio activated for recognition",
                    metadata: [
                        "engine": engine.displayName,
                        "capturedSeconds": String(format: "%.3f", activation.capturedDuration),
                        "includedSeconds": String(format: "%.3f", activation.includedDuration),
                        "discardedSeconds": String(format: "%.3f", activation.discardedDuration),
                        "bufferTruncated": String(activation.wasTruncated),
                    ]
                )
                self.state.statusMessage =
                    initiator == .hotKeyHold
                    ? "Hold hot key to record · \(engine.displayName)"
                    : "Listening · \(engine.displayName)"
                if !self.audioCapture.isCapturingAudio, !self.stopAfterPreparation {
                    self.state.statusMessage =
                        "Microphone unavailable · recording preserved; waiting for input…"
                }
                if self.settings.showFullTranscriptAutomatically {
                    self.onShowFullTranscript?()
                }
                if self.stopAfterPreparation {
                    self.stopAfterPreparation = false
                    self.stopRecording()
                }
            } catch is CancellationError {
                self.endDebugAudioRecording(sessionID: currentOperationID)
                if self.operationID == currentOperationID {
                    self.cancelCurrentSession(showFeedback: false)
                }
                return
            } catch {
                guard self.operationID == currentOperationID else { return }
                _ = self.audioCapture.stop(flushFinalChunk: false)
                self.endDebugAudioRecording()
                self.inputReconnectTask?.cancel()
                self.retireOrdinaryRecognition(
                    self.recognitionEngine, waitingFor: [self.startTask, self.inputReconnectTask]
                )
                self.recognitionEngine = nil
                self.stopAfterPreparation = false
                self.diagnostics.error(
                    "Recording preparation failed",
                    metadata: ["error": error.localizedDescription]
                )
                self.endApplicationSession()
                self.onShowCompactPanel?()
                self.state.fail(error.localizedDescription)
            }
        }
    }

    /// Cancelled UI sessions hold recognition admission until their tasks
    /// and all admitted native engine work have terminated.
    private func retireOrdinaryRecognition(
        _ engine: RecognitionEngine?,
        waitingFor tasks: [Task<Void, Never>?]
    ) {
        engine?.cancel()
        guard let admission = state.reserveRecognitionAdmission(forCleanup: true) else { return }

        if recognitionEngine === engine { recognitionEngine = nil }
        Task { [weak self] in
            for task in tasks { await task?.value }
            if let engine { await engine.cancelAndDrain() }
            self?.state.releaseRecognitionAdmission(admission)
        }
    }

    /// The listener is constructed only by an explicitly enabled application
    /// lifecycle, once the production drain and benchmark binding are verified.
    func makeLocalTranscriptionService() throws -> LocalTranscriptionService {
        return try LocalTranscriptionService(
            canStart: { [weak self] in self?.canStartLocalFileRequest ?? false },
            start: { [weak self] id, url, completion in
                self?.startLocalFileRequest(id: id, url: url, completion: completion) ?? false
            },
            cancel: { [weak self] id in self?.cancelLocalFileRequest(id: id) }
        )
    }

    var canStartLocalFileRequest: Bool {
        localFileRequest == nil
            && state.phase == .idle
            && state.canStartRecording
            && !audioCapture.hasActiveSession
            && recognitionEngine == nil
    }

    @discardableResult
    func startLocalFileRequest(
        id: UUID,
        url: URL,
        completion: @escaping LocalTranscriptionService.Completion
    ) -> Bool {
        guard canStartLocalFileRequest,
            LocalTranscriptionInput.fileURL(path: url.path) != nil,
            let admissionID = state.reserveRecognitionAdmission()
        else { return false }

        localFileRequest = LocalFileTranscriptionSession(
            id: id, admissionID: admissionID, completion: completion
        )
        // Public state exposes only busy status. All text/progress from the
        // file import is stored in the private session state.
        state.phase = .finalizing
        state.statusMessage = "Local transcription in progress"
        startFileImport(source: .file(url))
        return true
    }

    func cancelLocalFileRequest(id: UUID) {
        guard localFileRequest?.id == id else { return }
        finishLocalFileRequest(.cancelled)
    }

    private func finishLocalFileRequest(_ outcome: LocalTranscriptionOutcome) {
        guard let request = localFileRequest, request.beginTermination(outcome) else { return }

        // Immediately invalidate callbacks, but keep the admission lease until
        // both coordinator tasks and the actual engine have terminated.
        operationID = UUID()
        let importTask = startTask
        let postProcessingTask = transcriptPostProcessingTask
        let engine = recognitionEngine
        importTask?.cancel()
        postProcessingTask?.cancel()
        finalizationTimeoutTask?.cancel()
        finalizationCompletionTask?.cancel()
        finalizationTimeoutTask = nil
        finalizationCompletionTask = nil
        startTask = nil
        transcriptPostProcessingTask = nil
        engine?.cancel()
        recognitionEngine = nil
        cancelImportedChunkWaiters()
        cancelRecognitionUpdateFlush(discardPending: true)

        Task { [weak self] in
            await importTask?.value
            await postProcessingTask?.value
            if let engine { await engine.cancelAndDrain() }
            guard let self, self.localFileRequest === request else { return }
            self.localFileRequest = nil
            self.recordingInitiator = nil
            self.recordingStartedAt = nil
            self.importedAudioDuration = nil
            self.importFallbackDescription = nil
            self.engineDidFinish = false
            self.finalizationStartedAt = nil
            self.state.phase = .idle
            self.state.statusMessage = "Ready"
            request.completeAfterDrain(releasing: self.state)
        }
    }

    private enum ImportedAudioSource {
        case file(URL)
        case history(UUID, Data)

        var fileURL: URL? {
            guard case .file(let url) = self else { return nil }
            return url
        }

        var historyRecordID: UUID? {
            guard case .history(let id, _) = self else { return nil }
            return id
        }

        var displayName: String {
            fileURL?.lastPathComponent ?? "history audio"
        }
    }

    func transcribeAudioFile(at url: URL) {
        guard state.canStartRecording else { return }
        persistEditedResultIfNeeded()
        startFileImport(source: .file(url))
    }

    @discardableResult
    func retryHistoryAudio(id: UUID, audio: Data) -> Bool {
        guard state.canStartRecording else { return false }
        persistEditedResultIfNeeded()
        startFileImport(source: .history(id, audio))
        return true
    }

    // Public entry points have checked admission. Private file requests
    // already hold the exclusive token; do not check canStartRecording again.
    private func startFileImport(source: ImportedAudioSource) {
        audioCapture.closeLingeringMicrophone()
        hotKeyReleaseStopTask?.cancel()
        hotKeyReleaseStopTask = nil
        audioCapture.cancelAdaptiveReleaseTail()
        finalizationTimeoutTask?.cancel()
        finalizationTimeoutTask = nil
        finalizationCompletionTask?.cancel()
        finalizationCompletionTask = nil
        transcriptPostProcessingTask?.cancel()
        transcriptPostProcessingTask = nil
        finalizationStartedAt = nil
        dictationDelivery.cancelPending()
        operationID = UUID()
        finalizedOperationID = nil
        liveBenchmark = nil
        recordingInitiator = .menu
        dictationTarget = nil
        endApplicationSession()
        recordingStartedAt = Date()
        currentHistoryRecordID = nil
        if localFileRequest == nil {
            prepareHistorySession(sourceID: source.historyRecordID)
        } else {
            discardHistoryAudio()
            retainsHistoryAudioForSession = false
            sourceHistoryRecordID = nil
            historyModelIdentifier = nil
            historyProfileIdentifier = nil
        }
        lastHistoryCheckpointText = ""
        lastHistoryCheckpointAt = .distantPast
        importedAudioDuration = nil
        importFallbackDescription = nil
        cancelImportedChunkWaiters()
        cancelRecognitionUpdateFlush(discardPending: true)
        engineDidFinish = false

        let currentOperationID = operationID
        let importRoute = WhisperFileImportPolicy.route(
            isWhisper: settings.recognitionBackend == .whisper,
            mode: settings.whisperFileTranscriptionMode
        )
        let displayName = localFileRequest == nil ? source.displayName : "local audio"
        let url = source.fileURL
        recognitionState.resetForNewSession(source: .menu)
        recognitionState.phase = .preparing
        recognitionState.activeEngineName = settings.recognitionBackend.title
        recognitionState.updatePreparation(
            status: "Waiting for the recognizer before importing \(displayName)…",
            waitingForRecognizer: false,
            importingAudioFile: true
        )
        recognitionState.updateAudioImportProgress(AudioImportProgress(stage: .preparing))
        if localFileRequest == nil { onShowCompactPanel?() }
        diagnostics.info(
            "Audio file transcription preparation started",
            metadata: [
                "backend": settings.recognitionBackend.rawValue,
                "file": displayName,
            ]
        )

        startTask?.cancel()
        startTask = Task { [weak self] in
            guard let self else { return }
            let accessedSecurityScope = url?.startAccessingSecurityScopedResource() ?? false
            defer {
                if accessedSecurityScope {
                    url?.stopAccessingSecurityScopedResource()
                }
            }

            do {
                let outcome = try await WhisperFileImportExecutor.execute(
                    route: importRoute,
                    prepareEngine: { boundaryStrategyOverride in
                        let engine = try await self.prepareImportedRecognitionEngine(
                            boundaryStrategyOverride: boundaryStrategyOverride,
                            operationID: currentOperationID
                        )
                        try Task.checkCancellation()
                        guard self.operationID == currentOperationID else {
                            await engine.cancelAndDrain()
                            throw CancellationError()
                        }
                        return engine
                    },
                    decode: {
                        switch source {
                        case .file(let url):
                            return try await self.decodeImportedAudio(
                                at: url,
                                displayName: displayName,
                                operationID: currentOperationID
                            )
                        case .history(_, let audio):
                            try Task.checkCancellation()
                            guard self.operationID == currentOperationID else { throw CancellationError() }
                            guard let samples = HistoryAudioPCM.decode(audio) else {
                                throw AudioFileDecoderError.unsupportedFormat
                            }
                            let decoded = DecodedAudioFile(samples: samples, sampleRate: HistoryAudioPCM.sampleRate)
                            self.importedAudioDuration = decoded.duration
                            if self.localFileRequest == nil, self.retainsHistoryAudioForSession {
                                self.pendingHistoryAudio = audio
                            }
                            return decoded
                        }
                    },
                    transcribeContinuous: { engine, decoded in
                        try await self.transcribeContinuousImportedAudio(
                            decoded,
                            with: engine,
                            displayName: displayName,
                            operationID: currentOperationID
                        )
                    },
                    transcribeSegmented: { engine, decoded, isFallback in
                        try await self.transcribeSegmentedImportedAudio(
                            decoded,
                            with: engine,
                            displayName: displayName,
                            operationID: currentOperationID,
                            isFallback: isFallback
                        )
                    },
                    cancelEngine: { engine in
                        await engine.cancelAndDrain()
                        if self.recognitionEngine === engine {
                            self.recognitionEngine = nil
                        }
                    },
                    beginFallback: { reason in
                        self.beginImportedAudioFallback(reason)
                    }
                )
                guard outcome == .completed else { throw CancellationError() }
            } catch is CancellationError {
                if self.operationID == currentOperationID {
                    self.cancelCurrentSession(showFeedback: false)
                }
                return
            } catch {
                guard self.operationID == currentOperationID else { return }
                if self.localFileRequest != nil {
                    self.finishLocalFileRequest(.failed)
                    return
                }
                self.cancelImportedChunkWaiters()
                self.retireOrdinaryRecognition(self.recognitionEngine, waitingFor: [self.startTask])
                self.recognitionEngine = nil
                self.discardHistoryAudio()
                self.diagnostics.error(
                    "Audio file transcription failed",
                    metadata: [
                        "file": displayName,
                        "error": error.localizedDescription,
                    ]
                )
                self.recognitionState.fail(error.localizedDescription)
            }
        }
    }

    private func prepareImportedRecognitionEngine(
        boundaryStrategyOverride: WhisperBoundaryStrategy?,
        operationID expectedOperationID: UUID
    ) async throws -> RecognitionEngine {
        let engine = try await makeRecognitionEngine(
            includeDraft: false,
            boundaryStrategyOverride: boundaryStrategyOverride
        )
        try Task.checkCancellation()
        guard operationID == expectedOperationID else { throw CancellationError() }
        do {
            recognitionEngine = engine
            currentEngineName = engine.displayName
            recognitionState.activeEngineName = engine.displayName
            configureRecognitionCallbacks(for: engine)
            try await engine.requestAuthorization()
            try Task.checkCancellation()
            recognitionState.hasLiveDraftText = engine.providesLiveDraft
            recognitionState.recognitionUsesAudioChunks = engine.audioInputMode != .continuousBuffers
            try await engine.start(localeIdentifier: settings.activeLanguageIdentifier)
            try Task.checkCancellation()
            return engine
        } catch {
            if localFileRequest?.isTerminating != true {
                await engine.cancelAndDrain()
            }
            if recognitionEngine === engine { recognitionEngine = nil }
            throw error
        }
    }

    private func decodeImportedAudio(
        at url: URL,
        displayName: String,
        operationID expectedOperationID: UUID
    ) async throws -> DecodedAudioFile {
        recognitionState.updatePreparation(
            status: "Converting \(displayName)…",
            progress: 0,
            waitingForRecognizer: false,
            importingAudioFile: true
        )
        let limit = localFileRequest == nil ? nil : LocalTranscriptionProtocol.maximumDecodedSamples
        if limit != nil, LocalTranscriptionInput.fileURL(path: url.path) == nil {
            throw AudioFileDecoderError.inputLimitExceeded
        }
        let decoded = try await AudioFileDecoder.decode(url: url, maximumSamples: limit) { [weak self] progress in
            Task { @MainActor in
                guard let self,
                    self.operationID == expectedOperationID,
                    self.recognitionState.phase == .preparing
                else { return }
                self.recognitionState.updatePreparation(
                    status: "Converting \(displayName)… \(Int(progress * 100))%",
                    progress: progress,
                    waitingForRecognizer: false,
                    importingAudioFile: true
                )
                self.recognitionState.updateAudioImportProgress(
                    AudioImportProgress(
                        stage: .converting,
                        fallbackDescription: self.importFallbackDescription
                    )
                )
            }
        }
        try Task.checkCancellation()
        guard operationID == expectedOperationID else { throw CancellationError() }
        importedAudioDuration = decoded.duration
        if localFileRequest == nil, retainsHistoryAudioForSession {
            pendingHistoryAudio = HistoryAudioPCM.encode(
                samples: decoded.samples,
                maximumBytes: HistoryModel.maximumSourceAudioBytes
            )
        }
        return decoded
    }

    private func transcribeContinuousImportedAudio(
        _ decoded: DecodedAudioFile,
        with engine: RecognitionEngine,
        displayName: String,
        operationID expectedOperationID: UUID
    ) async throws -> WhisperContinuousAttemptOutcome {
        try Task.checkCancellation()
        guard operationID == expectedOperationID else { throw CancellationError() }
        let chunks = WhisperFileImportPolicy.continuousChunks(
            samples: decoded.samples,
            sampleRate: decoded.sampleRate
        )
        guard chunks.count == 1, let chunk = chunks.first else {
            throw AudioFileDecoderError.emptyAudio
        }

        beginImportedAudioTranscription()
        let startedAt = Date()
        publishImportedAudioProgress(
            currentChunk: 1,
            completedChunks: 0,
            totalChunks: 1,
            completedAudioDuration: 0,
            totalAudioDuration: chunk.duration,
            startedAt: startedAt
        )
        recognitionState.emittedChunkCount += 1
        recognitionState.queueRecognitionChunk(chunk)
        let outcome = await appendImportedChunkAndWait(chunk, to: engine)
        try Task.checkCancellation()
        guard operationID == expectedOperationID else { throw CancellationError() }

        let resolution = WhisperFileImportOutcomeInterpreter.continuousResolution(
            after: outcome,
            recoverFailure: { id in
                recognitionState.recoverRecognitionChunkFailure(id: id)
            }
        )

        switch resolution.outcome {
        case .completed:
            publishImportedAudioProgress(
                currentChunk: 1,
                completedChunks: 1,
                totalChunks: 1,
                completedAudioDuration: chunk.duration,
                totalAudioDuration: chunk.duration,
                startedAt: startedAt
            )
            finalizeImportedAudio(
                decoded,
                chunks: chunks,
                with: engine,
                displayName: displayName
            )
            return .completed
        case .failed:
            return .failed
        case .cancelled:
            return .cancelled
        }
    }

    private func transcribeSegmentedImportedAudio(
        _ decoded: DecodedAudioFile,
        with engine: RecognitionEngine,
        displayName: String,
        operationID expectedOperationID: UUID,
        isFallback: Bool
    ) async throws {
        setPreparationStatus("Preparing voice detection for imported audio…")
        let screensForcedWhisperChunks = settings.recognitionBackend == .whisper
        let requiresNeuralVAD = currentDetectionMode != .energy
        let sileroVAD: SileroVADRuntime?
        if screensForcedWhisperChunks, !requiresNeuralVAD {
            sileroVAD = try? await prepareVoiceActivityRuntime(force: true)
        } else {
            sileroVAD = try await prepareVoiceActivityRuntime()
        }
        try Task.checkCancellation()
        guard operationID == expectedOperationID else { throw CancellationError() }

        recognitionState.updatePreparation(
            status: "Detecting speech and splitting audio…",
            waitingForRecognizer: false,
            importingAudioFile: true
        )
        recognitionState.updateAudioImportProgress(
            AudioImportProgress(
                stage: .analyzing,
                fallbackDescription: importFallbackDescription
            )
        )
        sileroVAD?.reset()
        let vadConfiguration = currentVADConfiguration
        let segmenterConfiguration = segmenterConfiguration()
        let detectionMode = currentDetectionMode
        let pipeline = await Task.detached(priority: .userInitiated) {
            let segmented = RecognitionPipelineValidator.process(
                samples: decoded.samples,
                sampleRate: decoded.sampleRate,
                vadConfiguration: vadConfiguration,
                segmenterConfiguration: segmenterConfiguration,
                detectionMode: detectionMode,
                minimumAcceptedDuration: 0.10,
                neuralSpeechDetector: { frame, sampleRate in
                    sileroVAD?.process(samples: frame, sampleRate: sampleRate)
                }
            )
            let merged = WhisperFileImportPolicy.mergingShortForcedTail(
                in: segmented,
                segmenterConfiguration: segmenterConfiguration
            )
            guard screensForcedWhisperChunks, let sileroVAD else { return merged }
            return WhisperFileImportPolicy.screeningForcedChunks(
                in: merged,
                detectsIsolatedSpeech: { sileroVAD.detectsSpeech(in: $0) }
            ).result
        }.value
        try Task.checkCancellation()
        guard operationID == expectedOperationID else { throw CancellationError() }
        guard pipeline.summary.detectedSpeech, !pipeline.chunks.isEmpty else {
            throw AudioFileDecoderError.noSpeechDetected
        }

        beginImportedAudioTranscription()
        let chunks = pipeline.chunks
        let totalChunkDuration = chunks.reduce(0) { $0 + $1.duration }
        let transcriptionStartedAt = Date()
        var completedChunks = 0
        var completedAudioDuration: TimeInterval = 0

        publishImportedAudioProgress(
            currentChunk: 1,
            completedChunks: 0,
            totalChunks: chunks.count,
            completedAudioDuration: 0,
            totalAudioDuration: totalChunkDuration,
            startedAt: transcriptionStartedAt
        )

        for (index, chunk) in chunks.enumerated() {
            try Task.checkCancellation()
            guard operationID == expectedOperationID else { throw CancellationError() }
            publishImportedAudioProgress(
                currentChunk: index + 1,
                completedChunks: completedChunks,
                totalChunks: chunks.count,
                completedAudioDuration: completedAudioDuration,
                totalAudioDuration: totalChunkDuration,
                startedAt: transcriptionStartedAt
            )
            recognitionState.emittedChunkCount += 1

            let outcome: RecognitionChunkOutcome?
            switch engine.audioInputMode {
            case .continuousBuffers:
                guard let buffer = chunk.makePCMBuffer() else {
                    throw AudioFileDecoderError.unsupportedFormat
                }
                engine.append(buffer)
                outcome = nil

            case .continuousBuffersAndVADChunks:
                guard let buffer = chunk.makePCMBuffer() else {
                    throw AudioFileDecoderError.unsupportedFormat
                }
                recognitionState.queueRecognitionChunk(chunk)
                engine.append(buffer)
                outcome = await appendImportedChunkAndWait(chunk, to: engine)

            case .vadChunks:
                recognitionState.queueRecognitionChunk(chunk)
                outcome = await appendImportedChunkAndWait(chunk, to: engine)
            }

            if case .cancelled? = outcome { throw CancellationError() }
            if let fallbackError = WhisperFileImportOutcomeInterpreter.segmentedFallbackError(
                after: outcome,
                isFallback: isFallback
            ) {
                throw fallbackError
            }
            completedChunks += 1
            completedAudioDuration += chunk.duration
            publishImportedAudioProgress(
                currentChunk: min(index + 2, chunks.count),
                completedChunks: completedChunks,
                totalChunks: chunks.count,
                completedAudioDuration: completedAudioDuration,
                totalAudioDuration: totalChunkDuration,
                startedAt: transcriptionStartedAt
            )
        }

        try Task.checkCancellation()
        guard operationID == expectedOperationID else { throw CancellationError() }
        finalizeImportedAudio(
            decoded,
            chunks: chunks,
            with: engine,
            displayName: displayName
        )
    }

    private func beginImportedAudioTranscription() {
        let state = recognitionState
        state.updatePreparation(
            status: "Transcribing imported audio…",
            waitingForRecognizer: false,
            importingAudioFile: true
        )
        state.phase = .finalizing
        state.finishAudioCapture()
        finalizationStartedAt = Date()
        engineDidFinish = false
    }

    private func finalizeImportedAudio(
        _ decoded: DecodedAudioFile,
        chunks: [AudioChunk],
        with engine: RecognitionEngine,
        displayName: String
    ) {
        let completedDuration = chunks.reduce(0) { $0 + $1.duration }
        recognitionState.statusMessage = "Assembling imported transcript…"
        recognitionState.updateAudioImportProgress(
            AudioImportProgress(
                stage: .finalizing,
                currentChunk: chunks.count,
                completedChunks: chunks.count,
                totalChunks: chunks.count,
                completedAudioDuration: completedDuration,
                totalAudioDuration: completedDuration,
                elapsedProcessingDuration: Date().timeIntervalSince(
                    finalizationStartedAt ?? Date()
                ),
                fallbackDescription: importFallbackDescription
            )
        )
        engine.finish()
        scheduleFinalizationTimeout(for: engine)
        diagnostics.info(
            "Audio file queued for transcription",
            metadata: [
                "file": displayName,
                "duration": String(format: "%.3f", decoded.duration),
                "chunks": String(chunks.count),
            ]
        )
    }

    private func beginImportedAudioFallback(_ reason: WhisperFileImportFallbackReason) {
        importFallbackDescription = WhisperFileImportPolicy.fallbackDescription(for: reason)
        recognitionState.phase = .preparing
        recognitionState.lastError = nil
        recognitionState.updateAudioImportProgress(
            AudioImportProgress(
                stage: .preparing,
                fallbackDescription: importFallbackDescription
            )
        )
        setPreparationStatus("Preparing Profile VAD fallback…")
    }

    private func appendImportedChunkAndWait(
        _ chunk: AudioChunk,
        to engine: RecognitionEngine
    ) async -> RecognitionChunkOutcome {
        await withCheckedContinuation { continuation in
            importedChunkWaiters[chunk.id] = continuation
            engine.append(chunk)
        }
    }

    private func publishImportedAudioProgress(
        currentChunk: Int,
        completedChunks: Int,
        totalChunks: Int,
        completedAudioDuration: TimeInterval,
        totalAudioDuration: TimeInterval,
        startedAt: Date
    ) {
        let elapsed = max(0, Date().timeIntervalSince(startedAt))
        let remaining = AudioImportProgress.estimateRemainingDuration(
            elapsedProcessingDuration: elapsed,
            completedAudioDuration: completedAudioDuration,
            totalAudioDuration: totalAudioDuration
        )
        let progress = AudioImportProgress(
            stage: .transcribing,
            currentChunk: currentChunk,
            completedChunks: completedChunks,
            totalChunks: totalChunks,
            completedAudioDuration: completedAudioDuration,
            totalAudioDuration: totalAudioDuration,
            elapsedProcessingDuration: elapsed,
            estimatedRemainingDuration: remaining,
            fallbackDescription: importFallbackDescription
        )
        recognitionState.updateAudioImportProgress(progress)
        recognitionState.statusMessage = importedAudioProgressStatus(progress)
    }

    private func importedAudioProgressStatus(_ progress: AudioImportProgress) -> String {
        guard progress.totalChunks > 0 else { return "Transcribing imported audio…" }
        let chunk = min(max(progress.currentChunk, 1), progress.totalChunks)
        var status = "Chunk \(chunk) of \(progress.totalChunks)"
        if let remaining = progress.estimatedRemainingDuration {
            status += " · about \(Self.compactDuration(remaining)) remaining"
        } else if progress.completedChunks == 0 {
            status += " · estimating remaining time…"
        }
        return status
    }

    private static func compactDuration(_ duration: TimeInterval) -> String {
        let seconds = max(0, Int(duration.rounded()))
        if seconds < 60 { return "\(max(1, seconds)) sec" }
        let minutes = seconds / 60
        if minutes < 60 {
            let remainder = seconds % 60
            return remainder >= 30 ? "\(minutes + 1) min" : "\(minutes) min"
        }
        let hours = minutes / 60
        let remainder = minutes % 60
        return remainder == 0 ? "\(hours) hr" : "\(hours) hr \(remainder) min"
    }

    private func resolveImportedChunkWaiter(_ outcome: RecognitionChunkOutcome, id: UUID) {
        importedChunkWaiters.removeValue(forKey: id)?.resume(returning: outcome)
    }

    private func cancelImportedChunkWaiters() {
        let waiters = importedChunkWaiters
        importedChunkWaiters.removeAll(keepingCapacity: true)
        for (id, waiter) in waiters {
            waiter.resume(returning: .cancelled(id))
        }
    }

    private var initialRecordingPreparationStatus: String {
        switch settings.recognitionBackend {
        case .appleSpeech:
            return "Preparing Apple Speech…"
        case .whisper:
            return whisperModels.isInstalled(settings.whisperModelID)
                ? "Waiting for \(settings.whisperModelID.title) to load…"
                : "Waiting for \(settings.whisperModelID.title) to download…"
        case .gigaAM:
            return gigaAMModels.isInstalled(settings.gigaAMModelID)
                ? "Waiting for \(settings.gigaAMModelID.title) to load…"
                : "Waiting for \(settings.gigaAMModelID.title) to download…"
        case .qwen3ASR, .parakeet:
            guard let model = settings.selectedLocalONNXModel else {
                return "Waiting for the selected local model…"
            }
            return localONNXModels.isInstalled(model)
                ? "Waiting for \(model.title) to load…"
                : "Waiting for \(model.title) to download…"
        }
    }

    private struct PreparationDisplay {
        let status: String
        let progress: Double?
    }

    private func observeRuntimePreparation() {
        whisperRuntime.$state
            .sink { [weak self] _ in
                Task { @MainActor in self?.refreshRuntimePreparationStatus() }
            }
            .store(in: &cancellables)
        whisperDraftRuntime.$state
            .sink { [weak self] _ in
                Task { @MainActor in self?.refreshRuntimePreparationStatus() }
            }
            .store(in: &cancellables)
        gigaAMRuntime.$state
            .sink { [weak self] _ in
                Task { @MainActor in self?.refreshRuntimePreparationStatus() }
            }
            .store(in: &cancellables)
        gigaAMDraftRuntime.$state
            .sink { [weak self] _ in
                Task { @MainActor in self?.refreshRuntimePreparationStatus() }
            }
            .store(in: &cancellables)
        localONNXRuntime.$state
            .sink { [weak self] _ in
                Task { @MainActor in self?.refreshRuntimePreparationStatus() }
            }
            .store(in: &cancellables)
    }

    private func refreshRuntimePreparationStatus() {
        guard recognitionState.phase == .preparing else { return }
        let display: PreparationDisplay?
        switch settings.recognitionBackend {
        case .appleSpeech:
            display = nil
        case .whisper:
            display =
                whisperPreparationDisplay(whisperRuntime.state, role: nil)
                ?? whisperPreparationDisplay(whisperDraftRuntime.state, role: "draft")
        case .gigaAM:
            display =
                gigaAMPreparationDisplay(gigaAMRuntime.state, role: nil)
                ?? gigaAMPreparationDisplay(gigaAMDraftRuntime.state, role: "draft")
        case .qwen3ASR, .parakeet:
            display = localONNXPreparationDisplay(localONNXRuntime.state)
        }
        guard let display else { return }
        setPreparationStatus(display.status, progress: display.progress)
    }

    private func setPreparationStatus(_ status: String, progress: Double? = nil) {
        recognitionState.updatePreparation(
            status: status,
            progress: progress,
            waitingForRecognizer: !recognitionState.isImportingAudioFile,
            importingAudioFile: recognitionState.isImportingAudioFile
        )
    }

    private func whisperPreparationDisplay(
        _ loadState: WhisperRuntimeLoadState,
        role: String?
    ) -> PreparationDisplay? {
        let prefix = role.map { "\($0.capitalized) " } ?? ""
        switch loadState {
        case .inactive, .ready:
            return nil
        case .notInstalled(let model):
            return PreparationDisplay(
                status: "Waiting to download \(prefix.lowercased())\(model.title)…",
                progress: nil
            )
        case .downloading(let model, let progress):
            return PreparationDisplay(
                status: "Downloading \(prefix.lowercased())\(model.title)… \(Int(progress * 100))%",
                progress: progress
            )
        case .verifying(let model):
            return PreparationDisplay(
                status: "Verifying \(prefix.lowercased())\(model.title)…",
                progress: 0.92
            )
        case .loading(let model, let progress):
            return PreparationDisplay(
                status: "Loading \(prefix.lowercased())\(model.title) into memory… \(Int(progress * 100))%",
                progress: progress
            )
        case .failed(let model, let message):
            return PreparationDisplay(
                status: "Could not prepare \(prefix.lowercased())\(model.title): \(message)",
                progress: nil
            )
        }
    }

    private func gigaAMPreparationDisplay(
        _ loadState: GigaAMRuntimeLoadState,
        role: String?
    ) -> PreparationDisplay? {
        let prefix = role.map { "\($0) " } ?? ""
        switch loadState {
        case .inactive, .ready:
            return nil
        case .notInstalled(let model):
            return PreparationDisplay(
                status: "Waiting to download \(prefix)\(model.title)…",
                progress: nil
            )
        case .downloading(let model, let progress):
            return PreparationDisplay(
                status: "Downloading \(prefix)\(model.title)… \(Int(progress * 100))%",
                progress: progress
            )
        case .verifying(let model, let progress):
            return PreparationDisplay(
                status: "Verifying \(prefix)\(model.title)… \(Int(progress * 100))%",
                progress: progress
            )
        case .loading(let model, let progress):
            return PreparationDisplay(
                status: "Loading \(prefix)\(model.title) into memory… \(Int(progress * 100))%",
                progress: progress
            )
        case .failed(let model, let message):
            return PreparationDisplay(
                status: "Could not prepare \(prefix)\(model.title): \(message)",
                progress: nil
            )
        }
    }

    private func localONNXPreparationDisplay(
        _ loadState: LocalONNXRuntimeLoadState
    ) -> PreparationDisplay? {
        switch loadState {
        case .inactive, .ready:
            return nil
        case .notInstalled(let model):
            return PreparationDisplay(
                status: "Waiting to download \(model.title)…",
                progress: nil
            )
        case .downloading(let model, let progress):
            return PreparationDisplay(
                status: "Downloading \(model.title)… \(Int(progress * 100))%",
                progress: progress
            )
        case .verifying(let model, let progress):
            return PreparationDisplay(
                status: "Verifying \(model.title)… \(Int(progress * 100))%",
                progress: progress
            )
        case .loading(let model, let progress):
            return PreparationDisplay(
                status: "Loading \(model.title) into memory… \(Int(progress * 100))%",
                progress: progress
            )
        case .failed(let model, let message):
            return PreparationDisplay(
                status: "Could not prepare \(model.title): \(message)",
                progress: nil
            )
        }
    }

    private func makeRecognitionEngine(
        includeDraft: Bool = true,
        boundaryStrategyOverride: WhisperBoundaryStrategy? = nil
    ) async throws -> RecognitionEngine {
        switch settings.recognitionBackend {
        case .appleSpeech:
            return makeAppleSpeechEngine()

        case .whisper:
            let finalModel = settings.whisperModelID
            let inferenceConfiguration = whisperInferenceConfiguration(
                boundaryStrategyOverride: boundaryStrategyOverride
            )
            setPreparationStatus(
                whisperModels.isInstalled(finalModel)
                    ? "Waiting for \(finalModel.title) to load…"
                    : "Waiting for \(finalModel.title) to download…"
            )
            let finalRuntime = try await whisperRuntime.prepare(
                finalModel,
                runtimeConfiguration: settings.whisperRuntimeConfiguration,
                installIfNeeded: true
            )
            let finalEngine = WhisperRecognitionEngine(
                model: finalModel,
                runtime: finalRuntime,
                inferenceConfiguration: inferenceConfiguration,
                hallucinationGuardConfiguration: currentHallucinationGuardConfiguration
            )
            guard includeDraft else { return finalEngine }

            switch applicationConfiguration?.whisperDraft ?? settings.effectiveWhisperDraftSource {
            case .none:
                diagnostics.info(
                    "Recognition path selected",
                    metadata: [
                        "backend": "whisper",
                        "draft": "none",
                        "textAuthority": "final-model-only",
                    ]
                )
                return finalEngine

            case .appleSpeech:
                return AppleDraftRefinementRecognitionEngine(
                    displayName: "Apple Draft → Whisper · \(finalModel.title)",
                    draftLocaleIdentifier: settings.appleSpeechLanguageIdentifier,
                    draft: makeAppleSpeechEngine(),
                    finalEngine: finalEngine
                )

            case .localWhisper:
                let draftModel = settings.whisperDraftModelID
                setPreparationStatus(
                    whisperModels.isInstalled(draftModel)
                        ? "Waiting for \(draftModel.title) draft to load…"
                        : "Waiting for \(draftModel.title) draft to download…"
                )
                let draftRuntime = try await whisperDraftRuntime.prepare(
                    draftModel,
                    runtimeConfiguration: settings.whisperRuntimeConfiguration,
                    installIfNeeded: true
                )
                let draftEngine = WhisperRecognitionEngine(
                    model: draftModel,
                    runtime: draftRuntime,
                    inferenceConfiguration: inferenceConfiguration
                )
                return ChunkDraftRefinementRecognitionEngine(
                    displayName: "\(draftModel.title) Draft → \(finalModel.title)",
                    draftLocaleIdentifier: settings.whisperLanguageCode,
                    finalLocaleIdentifier: settings.whisperLanguageCode,
                    draftEngine: draftEngine,
                    finalEngine: finalEngine
                )
            }

        case .gigaAM:
            let finalModel = settings.gigaAMModelID
            setPreparationStatus(
                gigaAMModels.isInstalled(finalModel)
                    ? "Waiting for \(finalModel.title) to load…"
                    : "Waiting for \(finalModel.title) to download…"
            )
            let finalRuntime = try await gigaAMRuntime.prepare(
                finalModel,
                installIfNeeded: true,
                numberOfThreads: settings.gigaAMThreadCount,
                provider: settings.gigaAMExecutionProvider.runtimeValue
            )
            let finalEngine = GigaAMRecognitionEngine(
                model: finalModel,
                runtime: finalRuntime,
                policy: settings.makeGigaAMChunkPolicy(),
                hallucinationGuardConfiguration: currentHallucinationGuardConfiguration
            )
            guard includeDraft else { return finalEngine }

            switch applicationConfiguration?.gigaAMDraft ?? settings.effectiveGigaAMDraftSource {
            case .none:
                return finalEngine

            case .appleSpeech:
                return AppleDraftRefinementRecognitionEngine(
                    displayName: "Apple Draft → GigaAM · \(finalModel.title)",
                    draftLocaleIdentifier: "ru-RU",
                    draft: makeAppleSpeechEngine(),
                    finalEngine: finalEngine
                )

            case .localGigaAM:
                let draftModel = settings.gigaAMDraftModelID
                setPreparationStatus(
                    gigaAMModels.isInstalled(draftModel)
                        ? "Waiting for \(draftModel.title) draft to load…"
                        : "Waiting for \(draftModel.title) draft to download…"
                )
                let draftRuntime = try await gigaAMDraftRuntime.prepare(
                    draftModel,
                    installIfNeeded: true,
                    numberOfThreads: settings.gigaAMThreadCount,
                    provider: settings.gigaAMExecutionProvider.runtimeValue
                )
                let draftEngine = GigaAMRecognitionEngine(
                    model: draftModel,
                    runtime: draftRuntime,
                    policy: settings.makeGigaAMChunkPolicy()
                )
                return ChunkDraftRefinementRecognitionEngine(
                    displayName: "\(draftModel.title) Draft → \(finalModel.title)",
                    draftLocaleIdentifier: "ru-RU",
                    finalLocaleIdentifier: "ru-RU",
                    draftEngine: draftEngine,
                    finalEngine: finalEngine
                )
            }
        case .qwen3ASR, .parakeet:
            guard let model = settings.selectedLocalONNXModel else {
                throw RecognitionEngineError.modelCouldNotBeLoaded(
                    settings.recognitionBackend.title
                )
            }
            setPreparationStatus(
                localONNXModels.isInstalled(model)
                    ? "Waiting for \(model.title) to load…"
                    : "Waiting for \(model.title) to download…"
            )
            let runtime = try await localONNXRuntime.prepare(
                model,
                installIfNeeded: true,
                numberOfThreads: settings.localONNXThreadCount,
                provider: settings.localONNXExecutionProvider.runtimeValue
            )
            let finalEngine = LocalONNXRecognitionEngine(
                model: model,
                runtime: runtime,
                policy: settings.makeLocalONNXChunkPolicy(),
                hallucinationGuardConfiguration: currentHallucinationGuardConfiguration
            )
            guard includeDraft else { return finalEngine }

            switch applicationConfiguration?.localONNXDraft ?? settings.effectiveLocalONNXDraftSource {
            case .none:
                return finalEngine
            case .appleSpeech:
                return AppleDraftRefinementRecognitionEngine(
                    displayName: "Apple Draft → \(model.shortTitle)",
                    draftLocaleIdentifier: settings.appleSpeechLanguageIdentifier,
                    draft: makeAppleSpeechEngine(),
                    finalEngine: finalEngine
                )
            }
        }
    }

    private func whisperInferenceConfiguration(
        boundaryStrategyOverride: WhisperBoundaryStrategy?
    ) -> WhisperInferenceConfiguration {
        let configured = applicationConfiguration?.whisperInference ?? settings.whisperInferenceConfiguration
        return WhisperInferenceConfiguration(
            numberOfThreads: configured.numberOfThreads,
            usesCustomDecoding: configured.usesCustomDecoding,
            decodingStrategy: configured.decodingStrategy,
            greedyBestOf: configured.greedyBestOf,
            beamSize: configured.beamSize,
            initialPrompt: configured.initialPrompt,
            boundaryStrategy: boundaryStrategyOverride ?? configured.boundaryStrategy,
            overlapDuration: configured.overlapDuration,
            contextPromptMode: configured.contextPromptMode
        )
    }

    private func makeAppleSpeechEngine() -> SystemSpeechRecognitionEngine {
        SystemSpeechRecognitionEngine(
            onDeviceOnly: settings.appleSpeechOnDeviceOnly,
            addsPunctuation: settings.appleSpeechAddsPunctuation,
            contextualPhrases: applicationConfiguration?.appleVocabulary ?? settings.appleSpeechVocabularyTerms
        )
    }

    private func segmenterConfiguration() -> AudioSegmenter.Configuration {
        applicationConfiguration?.segmenter ?? settings.makeRecognitionSegmenterConfiguration()
    }

    private func prepareVoiceActivityRuntime(
        force: Bool = false
    ) async throws -> SileroVADRuntime? {
        guard force || currentDetectionMode != .energy else { return nil }
        if !sileroVADModels.isInstalled {
            setPreparationStatus("Downloading Silero voice detection…")
        }
        let modelURL = try await sileroVADModels.ensureInstalled()
        return try SileroVADRuntime(
            modelURL: modelURL,
            configuration: applicationConfiguration?.silero ?? settings.sileroRuntimeConfiguration
        )
    }

    private func logAudioCaptureStopped(_ stopResult: AudioCaptureStopResult) {
        diagnostics.info(
            "Audio capture stopped",
            metadata: [
                "capturedSeconds": String(format: "%.3f", stopResult.capturedDuration),
                "deliveredChunks": String(stopResult.emittedChunkCount),
                "finalChunks": String(stopResult.finalChunks.count),
            ]
        )
    }

    private func setFinalizationStatus() {
        switch settings.recognitionBackend {
        case .appleSpeech: state.statusMessage = "Completing the last phrase…"
        case .whisper: state.statusMessage = "Processing remaining Whisper chunks…"
        case .gigaAM: state.statusMessage = "Refining the final Russian transcript with GigaAM…"
        case .qwen3ASR: state.statusMessage = "Refining the final transcript with Qwen3-ASR…"
        case .parakeet: state.statusMessage = "Processing remaining Parakeet chunks…"
        }
    }

    func stopRecording() {
        guard state.exclusiveRecognitionAdmission == nil else { return }
        inputReconnectTask?.cancel()
        hotKeyReleaseStopTask?.cancel()
        hotKeyReleaseStopTask = nil
        audioCapture.cancelAdaptiveReleaseTail()
        guard state.phase == .listening, let engine = recognitionEngine else { return }

        let capturedDuration = audioCapture.currentCapturedDurationExcludingPrePress
        guard
            RecordingStopPolicy.action(
                for: capturedDuration,
                minimumDuration: minimumAcceptedRecordingDuration
            ) == .flushAndFinalize
        else {
            discardTooShortRecording(engine: engine)
            return
        }

        state.phase = .stopping
        state.statusMessage = "Stopping recording…"
        state.finishAudioCapture()
        let stopResult = audioCapture.stop(
            flushFinalChunk: true,
            forceChunkIfDurationAtLeast: minimumAcceptedRecordingDuration,
            retainMicrophone: MicrophoneLingerPolicy.allowsRawLinger(
                enabled: settings.microphoneLingerEnabled,
                requestsVoiceProcessing: settings.voiceProcessingEnabled
            ),
            bufferPrePressAudio: settings.microphonePrePressEnabled
        )
        endDebugAudioRecording(retainHistoryAudio: true)
        logAudioCaptureStopped(stopResult)
        let acceptsFinalChunks =
            engine.audioInputMode == .vadChunks
            || engine.audioInputMode == .continuousBuffersAndVADChunks

        if acceptsFinalChunks, stopResult.emittedChunkCount == 0 {
            audioCapture.closeLingeringMicrophone()
            retireOrdinaryRecognition(engine, waitingFor: [startTask, inputReconnectTask])
            recognitionEngine = nil
            diagnostics.error(
                "Accepted recording produced no recognition chunks",
                metadata: [
                    "capturedSeconds": String(format: "%.3f", stopResult.capturedDuration),
                    "engine": engine.displayName,
                ]
            )
            endApplicationSession()
            discardHistoryAudio()
            state.fail("Recorded audio could not be queued for recognition. Please try again.")
            return
        }

        RecognitionStopHandoff.perform(
            finalChunks: stopResult.finalChunks,
            acceptsChunks: acceptsFinalChunks,
            append: { chunk in
                state.emittedChunkCount += 1
                state.queueRecognitionChunk(chunk)
                diagnostics.info(
                    "Final audio chunk queued",
                    metadata: [
                        "chunk": chunk.id.uuidString,
                        "duration": String(format: "%.3f", chunk.duration),
                        "boundary": chunk.boundaryReason.rawValue,
                        "overlapSeconds": String(
                            format: "%.3f",
                            chunk.trailingOverlapDuration
                        ),
                    ]
                )
                engine.append(chunk)
            },
            prepareToFinish: {
                state.phase = .finalizing
                finalizationStartedAt = Date()
                setFinalizationStatus()
                // State and pending work must be visible before finish(). Some
                // engines complete synchronously when their queue is empty.
                diagnostics.info(
                    "Recognition finish requested",
                    metadata: ["pendingChunks": String(state.pendingRecognitionWork.chunkCount)]
                )
            },
            finish: {
                engine.finish()
            }
        )

        scheduleFinalizationTimeout(for: engine)
    }

    private func scheduleFinalizationTimeout(for engine: RecognitionEngine) {
        let operationAtStop = operationID
        let timeout = engine.finalizationTimeout
        finalizationTimeoutTask?.cancel()
        finalizationTimeoutTask = Task { [weak self, weak engine] in
            try? await Task.sleep(for: .seconds(timeout))
            guard !Task.isCancelled,
                let self,
                let engine,
                self.recognitionEngine === engine,
                self.operationID == operationAtStop,
                self.recognitionState.phase == .finalizing
            else { return }
            guard RecognitionFinalizationPolicy.action(for: .timeout) == .fail else { return }
            if self.localFileRequest != nil {
                self.finishLocalFileRequest(.failed)
                return
            }
            engine.cancel()
            self.diagnostics.error(
                "Recognition finalization timed out",
                metadata: ["pendingChunks": String(self.recognitionState.pendingRecognitionWork.chunkCount)]
            )
            self.persistCurrentTranscriptCheckpoint(reason: "recognition timeout", force: true)
            self.retireOrdinaryRecognition(
                engine, waitingFor: [self.startTask, self.inputReconnectTask]
            )
            self.endApplicationSession()
            self.discardHistoryAudio()
            self.recognitionState.fail(
                "Recognition did not finish all queued audio in time. The partial transcript was preserved.")
        }
    }

    private func discardTooShortRecording(engine: RecognitionEngine?) {
        liveBenchmark = nil
        let stopResult = audioCapture.stop(flushFinalChunk: false)
        endDebugAudioRecording()
        let heldDuration = Date().timeIntervalSince(recordingStartedAt ?? Date())
        if !audioCapture.hasReceivedSessionAudio, heldDuration >= minimumAcceptedRecordingDuration {
            startTask?.cancel()
            retireOrdinaryRecognition(engine, waitingFor: [startTask, inputReconnectTask])
            recognitionEngine = nil
            engineDidFinish = false
            stopAfterPreparation = false
            diagnostics.error(
                "Recording ended without microphone audio",
                metadata: ["heldSeconds": String(format: "%.3f", heldDuration)]
            )
            onShowCompactPanel?()
            endApplicationSession()
            state.fail(AudioCaptureError.noAudioReceived.localizedDescription)
            return
        }
        diagnostics.info(
            "Audio capture discarded as an accidental tap",
            metadata: [
                "capturedSeconds": String(format: "%.3f", stopResult.capturedDuration),
                "heldSeconds": String(
                    format: "%.3f",
                    Date().timeIntervalSince(recordingStartedAt ?? Date())
                ),
                "minimumSeconds": String(format: "%.3f", minimumAcceptedRecordingDuration),
            ]
        )
        if engine == nil {
            startTask?.cancel()
        }
        retireOrdinaryRecognition(engine, waitingFor: [startTask, inputReconnectTask])
        recognitionEngine = nil
        engineDidFinish = false
        endApplicationSession()
        state.resetForNewSession()
        state.phase = .result
        state.completionPresentation = .tooShort
        state.statusMessage = "Recording too short"

        let discardedOperation = operationID
        Task { [weak self] in
            guard let self else { return }
            try? await Task.sleep(for: self.settings.panelFeedbackDelay(650))
            guard self.operationID == discardedOperation,
                self.state.phase == .result,
                self.state.completionPresentation == .tooShort
            else { return }
            self.onHideCompactPanel?()
            self.onHideFullTranscript?()
            self.state.phase = .idle
            self.state.completionPresentation = .none
            self.state.statusMessage = "Ready"
            self.recordingInitiator = nil
            self.dictationTarget = nil
        }
    }

    func cancelCurrentSession(showFeedback: Bool = true) {
        if let request = localFileRequest {
            cancelLocalFileRequest(id: request.id)
            return
        }
        guard state.exclusiveRecognitionAdmission == nil else { return }
        liveBenchmark = nil
        let tasks = [startTask, transcriptPostProcessingTask, inputReconnectTask]
        inputReconnectTask?.cancel()
        inputReconnectTask = nil
        dictationDelivery.cancelPending()
        operationID = UUID()
        stopAfterPreparation = false
        hotKeyReleaseStopTask?.cancel()
        hotKeyReleaseStopTask = nil
        audioCapture.cancelAdaptiveReleaseTail()
        startTask?.cancel()
        finalizationTimeoutTask?.cancel()
        finalizationTimeoutTask = nil
        finalizationCompletionTask?.cancel()
        finalizationCompletionTask = nil
        transcriptPostProcessingTask?.cancel()
        transcriptPostProcessingTask = nil
        finalizationStartedAt = nil
        startTask = nil
        _ = audioCapture.stop(flushFinalChunk: false)
        endDebugAudioRecording()
        discardHistoryAudio()
        retireOrdinaryRecognition(recognitionEngine, waitingFor: tasks)
        recognitionEngine = nil
        engineDidFinish = false
        recordingInitiator = nil
        dictationTarget = nil
        endApplicationSession()
        recordingStartedAt = nil
        currentHistoryRecordID = nil
        importedAudioDuration = nil
        cancelImportedChunkWaiters()
        cancelRecognitionUpdateFlush(discardPending: true)
        state.hasLiveDraftText = false
        state.clearRecordingContext()
        state.discardTranscriptContent()
        guard showFeedback else {
            onHideCompactPanel?()
            onHideFullTranscript?()
            state.phase = .idle
            state.statusMessage = "Ready"
            return
        }

        state.phase = .cancelled
        state.statusMessage = "Cancelled"

        Task { [weak self] in
            guard let self else { return }
            try? await Task.sleep(for: self.settings.panelFeedbackDelay(250))
            guard self.state.phase == .cancelled else { return }
            self.state.phase = .idle
            self.state.statusMessage = "Ready"
        }
    }

    func startMonitoring() {
        guard state.exclusiveRecognitionAdmission == nil else { return }
        guard state.phase == .idle || state.phase == .result || state.phase == .failed else { return }
        audioCapture.closeLingeringMicrophone()
        liveBenchmark = nil
        persistEditedResultIfNeeded()
        dictationDelivery.cancelPending()
        discardHistoryAudio()
        operationID = UUID()
        let currentOperationID = operationID
        state.phase = .preparing
        endApplicationSession()
        state.statusMessage = "Opening microphone…"

        startTask?.cancel()
        startTask = Task { [weak self] in
            guard let self else { return }
            do {
                try await AudioCaptureService.requestMicrophonePermission()
                try Task.checkCancellation()
                guard self.operationID == currentOperationID else { return }

                self.configureAudioCallbacks(sendToRecognizer: false, engine: nil)
                let vadConfiguration = self.currentVADConfiguration
                self.state.currentLevelDB = -90
                self.state.noiseFloorDB = vadConfiguration.initialNoiseFloorDB
                self.state.thresholdDB = vadConfiguration.threshold(
                    for: vadConfiguration.initialNoiseFloorDB
                )
                self.state.voiceActivityState = .silence
                let sileroVAD = try await self.prepareVoiceActivityRuntime()
                try Task.checkCancellation()
                guard self.operationID == currentOperationID else { return }
                try self.audioCapture.start(
                    selectedDeviceID: self.validatedInputSelection(),
                    vadConfiguration: vadConfiguration,
                    segmenterConfiguration: self.segmenterConfiguration(),
                    detectionMode: self.currentDetectionMode,
                    sileroVAD: sileroVAD,
                    suppressSilenceInRecognizer: false,
                    voiceProcessingEnabled: self.settings.voiceProcessingEnabled
                )
                if let warning = self.audioCapture.currentVoiceProcessingWarning {
                    self.state.inputDeviceWarning = warning
                }
                self.state.phase = .monitoring
                self.state.statusMessage = "Input test"
            } catch is CancellationError {
                if self.operationID == currentOperationID {
                    self.stopMonitoring()
                }
                return
            } catch {
                guard self.operationID == currentOperationID else { return }
                _ = self.audioCapture.stop(flushFinalChunk: false)
                self.retireOrdinaryRecognition(nil, waitingFor: [self.startTask])
                self.state.fail(error.localizedDescription)
            }
        }
    }

    func stopMonitoring() {
        guard state.exclusiveRecognitionAdmission == nil else { return }
        guard state.phase == .monitoring || state.phase == .preparing else { return }
        let wasPreparing = state.phase == .preparing
        let tasks = [startTask, inputReconnectTask]
        inputReconnectTask?.cancel()
        inputReconnectTask = nil
        dictationDelivery.cancelPending()
        operationID = UUID()
        hotKeyReleaseStopTask?.cancel()
        hotKeyReleaseStopTask = nil
        audioCapture.cancelAdaptiveReleaseTail()
        startTask?.cancel()
        startTask = nil
        _ = audioCapture.stop(flushFinalChunk: false)
        // Once monitoring is active, preparation has finished and synchronous
        // capture stop drains its callbacks. Preserve immediate recording
        // handoff; cancelled preparation still needs an admission lease.
        if wasPreparing { retireOrdinaryRecognition(nil, waitingFor: tasks) }
        state.phase = .idle
        state.statusMessage = "Ready"
    }

    func updateVADConfiguration() {
        let configuration = currentVADConfiguration
        audioCapture.updateVADConfiguration(
            configuration,
            detectionMode: currentDetectionMode
        )
        let displayedNoiseFloor =
            state.noiseFloorDB.isFinite
                && state.noiseFloorDB >= configuration.minimumNoiseObservationDB
            ? state.noiseFloorDB
            : configuration.initialNoiseFloorDB
        state.noiseFloorDB = displayedNoiseFloor
        state.thresholdDB = configuration.threshold(for: displayedNoiseFloor)
    }

    func selectedInputDeviceDidChange() {
        audioCapture.closeLingeringMicrophone()
        let selectedDeviceID = AudioDeviceID(settings.selectedInputDeviceID)
        if selectedDeviceID != 0, AudioInputDeviceManager.isInputDeviceAvailable(selectedDeviceID) {
            state.inputDeviceWarning = nil
        }
        guard audioCapture.hasActiveSession else { return }
        scheduleInputRecovery(
            change: .deviceListChanged,
            reason: "user selection changed",
            forceReconnect: true
        )
    }

    private func audioInputDeviceDidChange(_ event: AudioInputDeviceChangeEvent) {
        if event == .defaultOutputChanged {
            // Raw capture does not use output at all. Only hand off a running
            // processed graph when a Bluetooth playback route is selected.
            guard audioCapture.isUsingVoiceProcessing,
                AudioInputDeviceManager.defaultOutputDeviceID().map(AudioInputDeviceManager.isBluetooth) == true
            else { return }
            scheduleInputRecovery(
                change: .deviceListChanged, reason: "Bluetooth playback selected", forceReconnect: true)
            return
        }
        audioCapture.closeLingeringMicrophone()
        switch event {
        case .defaultOutputChanged: return
        case .defaultInputChanged(let defaultDeviceID):
            scheduleInputRecovery(
                change: .defaultInputChanged,
                reason: "system default changed to \(defaultDeviceID.map(String.init) ?? "none")",
                forceReconnect: false
            )
        case .deviceListChanged:
            scheduleInputRecovery(
                change: .deviceListChanged,
                reason: "input device topology changed",
                forceReconnect: false
            )
        }
    }

    private func validatedInputSelection() -> AudioDeviceID {
        let preferredDeviceID = AudioDeviceID(settings.selectedInputDeviceID)
        guard preferredDeviceID != 0,
            !AudioInputDeviceManager.isInputDeviceAvailable(preferredDeviceID)
        else { return preferredDeviceID }

        settings.selectedInputDeviceID = 0
        state.inputDeviceWarning =
            "The selected microphone was disconnected. VoicePanel switched to the system default input."
        diagnostics.warning(
            "Unavailable input preference repaired",
            metadata: ["missingDevice": String(preferredDeviceID)]
        )
        return 0
    }

    private func checkAudioCaptureLiveness() {
        audioCapture.expireLingeringMicrophoneIfNeeded()
        guard audioCapture.hasActiveSession,
            !stopAfterPreparation,
            inputReconnectTask == nil,
            state.phase == .preparing || state.phase == .listening || state.phase == .monitoring,
            audioCapture.captureLiveness == .stalled
        else { return }

        state.inputDeviceWarning = "Microphone audio stopped arriving. Reconnecting…"
        diagnostics.warning(
            "Audio input stopped delivering buffers",
            metadata: [
                "requestedDevice": audioCapture.currentDeviceSelection.map(String.init) ?? "none",
                "resolvedDevice": audioCapture.currentResolvedDeviceSelection.map(String.init) ?? "none",
                "capturedSeconds": String(format: "%.3f", audioCapture.currentCapturedDuration),
            ]
        )
        scheduleInputRecovery(
            change: .deviceListChanged,
            reason: "audio buffer timeout",
            forceReconnect: true
        )
    }

    private func scheduleInputRecovery(
        change: AudioInputTopologyChange,
        reason: String,
        forceReconnect: Bool
    ) {
        inputReconnectTask?.cancel()
        let expectedOperationID = operationID
        let recoveryID = UUID()
        inputRecoveryID = recoveryID
        inputReconnectTask = Task<Void, Never> { @MainActor [weak self] in
            guard let self else { return }
            await self.performInputRecovery(
                change: change,
                reason: reason,
                forceReconnect: forceReconnect,
                expectedOperationID: expectedOperationID,
                recoveryID: recoveryID
            )
        }
    }

    private func performInputRecovery(
        change: AudioInputTopologyChange,
        reason: String,
        forceReconnect: Bool,
        expectedOperationID: UUID,
        recoveryID: UUID
    ) async {
        defer { finishInputRecovery(id: recoveryID) }

        try? await Task.sleep(for: .milliseconds(180))
        guard !Task.isCancelled, !stopAfterPreparation else { return }

        let snapshot = AudioInputDeviceManager.snapshot()
        let preferredSelection = settings.selectedInputDeviceID
        var decision = makeInputRecoveryDecision(
            snapshot: snapshot,
            preferredSelection: preferredSelection,
            change: change
        )

        if decision.persistedSelection != preferredSelection {
            settings.selectedInputDeviceID = decision.persistedSelection
            state.inputDeviceWarning =
                "The selected microphone was disconnected. VoicePanel switched to the system default input."
            if state.phase == .idle || state.phase == .result || state.phase == .failed {
                state.statusMessage = "Microphone disconnected · using system default"
            }
            diagnostics.warning(
                "Selected audio input disappeared",
                metadata: [
                    "missingDevice": String(preferredSelection),
                    "fallbackDefault": snapshot.defaultDeviceID.map(String.init) ?? "none",
                ]
            )
        }

        guard operationID == expectedOperationID || !audioCapture.hasActiveSession else { return }

        if forceReconnect, audioCapture.hasActiveSession, decision.reconnectSelection != nil {
            decision = AudioInputRecoveryDecision(
                persistedSelection: decision.persistedSelection,
                reconnectSelection: decision.reconnectSelection,
                usesSystemFallback: decision.usesSystemFallback,
                shouldReconnect: true
            )
        }

        guard decision.shouldReconnect, let reconnectSelection = decision.reconnectSelection else {
            if audioCapture.hasActiveSession, decision.persistedSelection == 0, snapshot.defaultDeviceID == nil {
                audioCapture.pauseCaptureForDeferredStop()
                persistCurrentTranscriptCheckpoint(reason: "input unavailable")
                state.inputDeviceWarning = "No microphone is available. Connect an input device to continue."
                state.statusMessage = "Microphone unavailable · recording preserved"
            }
            return
        }

        guard
            state.phase == .preparing
                || state.phase == .listening
                || state.phase == .monitoring,
            audioCapture.hasActiveSession
        else { return }

        persistCurrentTranscriptCheckpoint(reason: "audio input handoff")
        let previousResolvedDeviceID = audioCapture.currentResolvedDeviceSelection
        let intendedResolvedDeviceID: AudioDeviceID? =
            reconnectSelection == 0
            ? snapshot.defaultDeviceID
            : AudioDeviceID(reconnectSelection)
        var closeCurrentInputTail = previousResolvedDeviceID != intendedResolvedDeviceID
        let retryDelays: [Duration] = [.zero, .milliseconds(180), .milliseconds(420), .milliseconds(900)]
        var lastError: Error?

        for (attempt, delay) in retryDelays.enumerated() {
            if delay != .zero {
                try? await Task.sleep(for: delay)
            }
            guard !Task.isCancelled, !stopAfterPreparation, operationID == expectedOperationID,
                state.phase == .preparing
                    || state.phase == .listening
                    || state.phase == .monitoring
            else { return }

            let currentSnapshot = AudioInputDeviceManager.snapshot()
            let targetSelection: AudioDeviceID
            if reconnectSelection == 0 {
                guard currentSnapshot.defaultDeviceID != nil else {
                    lastError = AudioCaptureError.noDefaultInputDevice
                    continue
                }
                targetSelection = 0
            } else {
                guard currentSnapshot.availableDeviceIDs.contains(reconnectSelection) else {
                    lastError = AudioCaptureError.inputDeviceUnavailable(AudioDeviceID(reconnectSelection))
                    continue
                }
                targetSelection = AudioDeviceID(reconnectSelection)
            }

            state.statusMessage =
                decision.usesSystemFallback
                ? "Selected microphone disconnected · switching to system input…"
                : "Refreshing microphone connection…"
            diagnostics.info(
                "Audio input handoff started",
                metadata: [
                    "reason": reason,
                    "attempt": String(attempt + 1),
                    "targetSelection": String(targetSelection),
                    "capturedSeconds": String(
                        format: "%.3f",
                        audioCapture.currentCapturedDuration
                    ),
                ]
            )

            do {
                let resolvedDeviceID = try audioCapture.reconnect(
                    selectedDeviceID: targetSelection,
                    closeCurrentInputTail: closeCurrentInputTail
                )
                // Core Audio can report a successful start without delivering
                // any input. Only complete the handoff after a real PCM buffer.
                closeCurrentInputTail = false
                try await waitForInputBuffer(expectedOperationID: expectedOperationID)
                if let warning = audioCapture.currentVoiceProcessingWarning {
                    state.inputDeviceWarning = warning
                } else if !decision.usesSystemFallback {
                    state.inputDeviceWarning = nil
                }
                restoreStatusAfterInputReconnect(usingFallback: decision.usesSystemFallback)
                diagnostics.info(
                    "Audio input handoff completed",
                    metadata: [
                        "requestedDevice": String(targetSelection),
                        "resolvedDevice": String(resolvedDeviceID),
                        "capturedSeconds": String(
                            format: "%.3f",
                            audioCapture.currentCapturedDuration
                        ),
                    ]
                )
                return
            } catch is CancellationError {
                return
            } catch {
                lastError = error
                closeCurrentInputTail = false
                diagnostics.warning(
                    "Audio input handoff attempt failed",
                    metadata: [
                        "attempt": String(attempt + 1),
                        "targetSelection": String(targetSelection),
                        "error": error.localizedDescription,
                    ]
                )
            }
        }

        audioCapture.pauseCaptureForDeferredStop()
        state.inputDeviceWarning =
            "The microphone is not delivering audio. Check its connection or select another input."
        persistCurrentTranscriptCheckpoint(reason: "audio input handoff suspended")
        state.statusMessage = "Microphone unavailable · recording preserved; waiting for input…"
        diagnostics.warning(
            "Audio input handoff suspended",
            metadata: [
                "error": lastError?.localizedDescription ?? "No input device is available",
                "capturedSeconds": String(
                    format: "%.3f",
                    audioCapture.currentCapturedDuration
                ),
            ]
        )
    }

    private func waitForInputBuffer(expectedOperationID: UUID) async throws {
        let deadline = ProcessInfo.processInfo.systemUptime + 1.5
        while true {
            try Task.checkCancellation()
            guard operationID == expectedOperationID, !stopAfterPreparation,
                audioCapture.hasActiveSession,
                state.phase == .preparing || state.phase == .listening || state.phase == .monitoring
            else { throw CancellationError() }
            if audioCapture.captureLiveness == .receiving { return }
            guard ProcessInfo.processInfo.systemUptime < deadline else {
                throw AudioCaptureError.noAudioReceived
            }
            try await Task.sleep(for: .milliseconds(50))
        }
    }

    private func makeInputRecoveryDecision(
        snapshot: AudioInputDeviceSnapshot,
        preferredSelection: UInt32,
        change: AudioInputTopologyChange
    ) -> AudioInputRecoveryDecision {
        let availableDeviceIDs: Set<UInt32> = snapshot.availableDeviceIDs
        let defaultDeviceID: UInt32? = snapshot.defaultDeviceID
        let currentRequestedSelection: UInt32? = audioCapture.currentDeviceSelection
        let currentResolvedDeviceID: UInt32? = audioCapture.currentResolvedDeviceSelection
        let hasActiveSession: Bool = audioCapture.hasActiveSession
        let isCapturing: Bool = audioCapture.isCapturingAudio

        return AudioInputRecoveryPolicy.decision(
            preferredSelection: preferredSelection,
            availableDeviceIDs: availableDeviceIDs,
            defaultDeviceID: defaultDeviceID,
            currentRequestedSelection: currentRequestedSelection,
            currentResolvedDeviceID: currentResolvedDeviceID,
            hasActiveSession: hasActiveSession,
            isCapturing: isCapturing,
            change: change
        )
    }

    private func finishInputRecovery(id: UUID) {
        guard inputRecoveryID == id else { return }
        inputReconnectTask = nil
    }

    private func restoreStatusAfterInputReconnect(usingFallback: Bool) {
        switch state.phase {
        case .monitoring:
            state.statusMessage = usingFallback ? "Input test · system fallback" : "Input test"
        case .preparing:
            state.statusMessage =
                usingFallback
                ? "Recording · system fallback · preparing recognizer…"
                : "Recording · preparing recognizer…"
        case .listening:
            let prefix = usingFallback ? "Recording · system fallback" : "Recording"
            state.statusMessage =
                recordingInitiator == .hotKeyHold
                ? "\(prefix) · hold hot key"
                : "\(prefix) · press Stop when finished"
        default:
            break
        }
    }

    private func isCurrentResultDelivery(
        operation: UUID, snapshot: AppState.ResultDeliverySnapshot
    ) -> Bool {
        guard operationID == operation, state.phase == snapshot.phase else { return false }
        guard state.resultDeliverySnapshot == snapshot else {
            if state.phase == .result {
                state.completionPresentation = .interactive
                state.statusMessage =
                    state.preOutputTransformationText == nil
                    ? "Transcript changed · copy again" : "Review transformed transcript"
            }
            return false
        }
        return true
    }

    func copyResultToPasteboard(onSuccess: @escaping @MainActor () -> Void = {}) {
        guard localFileRequest == nil else { return }
        guard state.phase == .result || state.phase == .failed else {
            switch state.phase {
            case .stopping, .finalizing:
                state.statusMessage = "Finishing transcript before copying…"
            default:
                break
            }
            return
        }
        let text = currentResultText
        guard !text.isEmpty else { return }
        let expectedOperation = operationID
        let snapshot = state.resultDeliverySnapshot
        dictationDelivery.submit(
            text,
            mode: .copy,
            isCurrent: { [weak self] in
                guard let self else { return false }
                return self.isCurrentResultDelivery(operation: expectedOperation, snapshot: snapshot)
                    && self.currentResultText.utf8.elementsEqual(text.utf8)
            },
            completion: { [weak self] outcome in
                guard let self,
                    self.isCurrentResultDelivery(operation: expectedOperation, snapshot: snapshot),
                    self.currentResultText.utf8.elementsEqual(text.utf8)
                else { return }
                if outcome == .copied {
                    if snapshot.preOutputTransformationText != nil {
                        self.state.acceptOutputTransformationReview()
                        self.persistEditedResultIfNeeded()
                    }
                    self.state.statusMessage = "Copied"
                    onSuccess()
                } else {
                    self.state.statusMessage = "Could not copy transcript"
                    if self.state.phase == .result {
                        self.state.completionPresentation = .interactive
                    }
                }
            }
        )
    }

    func requestPasteAccessibility(explicitRetry: Bool = false) {
        dictationDelivery.requestAccessibilityIfNeeded(explicitRetry: explicitRetry)
    }

    func pasteLastDictation() {
        guard localFileRequest == nil, settings.pasteLastEnabled, !state.phase.isRecordingRelated,
            !lastDictation.isEmpty
        else { return }
        let expectedOperation = operationID
        dictationDelivery.submit(
            lastDictation,
            mode: .paste(target: DictationDeliveryService.foregroundTarget(), restore: true),
            isCurrent: { [weak self] in
                guard let self, self.operationID == expectedOperation else { return false }
                return self.localFileRequest == nil
                    && self.settings.pasteLastEnabled && !self.state.phase.isRecordingRelated
            },
            completion: { [weak self] outcome in
                if outcome == .failed {
                    self?.diagnostics.warning("Could not deliver last dictation; transcript retained")
                }
            }
        )
    }

    func clearLastDictationIfDisabled() {
        if !settings.pasteLastEnabled { lastDictation = "" }
    }

    func copyFromTranscriptWindow() {
        guard localFileRequest == nil else { return }
        if state.phase == .result || state.phase == .failed { copyAndDismissResult() } else { copyResultToPasteboard() }
    }

    func copyAndDismissResult() {
        guard localFileRequest == nil else { return }
        persistEditedResultIfNeeded()
        guard !currentResultText.isEmpty else {
            dismissResult()
            return
        }
        copyResultToPasteboard { [weak self] in self?.dismissResult() }
    }

    func copyResultWithFeedback() {
        guard localFileRequest == nil else { return }
        persistEditedResultIfNeeded()
        let text = currentResultText
        guard !text.isEmpty else { return }
        copyResultToPasteboard { [weak self] in self?.state.completionPresentation = .copied }
    }

    func dismissResult() {
        guard localFileRequest == nil else { return }
        persistEditedResultIfNeeded()
        discardHistoryAudio()
        if state.phase == .result || state.phase == .failed {
            state.phase = .idle
            state.completionPresentation = .none
            state.statusMessage = "Ready"
        }
        onHideCompactPanel?()
        onHideFullTranscript?()
        recordingInitiator = nil
        dictationTarget = nil
        endApplicationSession()
        state.clearRecordingContext()
        recognitionEngine = nil
        engineDidFinish = false
        currentHistoryRecordID = nil
        importedAudioDuration = nil
        cancelImportedChunkWaiters()
        cancelRecognitionUpdateFlush(discardPending: true)
        state.discardTranscriptContent()
    }

    func closeFullTranscript() {
        if state.phase == .result || state.phase == .failed { dismissResult() } else { onHideFullTranscript?() }
    }

    private var currentResultText: String {
        if recognitionState.phase == .result {
            return recognitionState.resultTextForDelivery
        }
        let source: String
        if recognitionEngine?.finalTextPolicy == .finalizedSegmentsOnly {
            source = recognitionState.transcriptSession.finalizedText
        } else {
            source = recognitionState.transcriptSession.combinedText
        }
        return source.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func finalizeCurrentResult() {
        guard recognitionState.phase == .finalizing, finalizedOperationID != operationID else { return }
        finalizationTimeoutTask?.cancel()
        finalizationTimeoutTask = nil
        finalizationCompletionTask?.cancel()
        finalizationCompletionTask = nil
        finalizationStartedAt = nil
        finalizedOperationID = operationID

        let finalizationOperationID = operationID
        let preparation = startTask
        let recovery = inputReconnectTask
        let finalEngine = recognitionEngine
        let finalizedSegmentsOnly = finalEngine?.finalTextPolicy == .finalizedSegmentsOnly
        let segments = recognitionState.transcriptSession.segments.compactMap {
            segment -> TranscriptPostProcessingSegment? in
            let text: String?
            if finalizedSegmentsOnly {
                text = segment.finalText
            } else {
                text = segment.displayText
            }
            guard let text else { return nil }
            return TranscriptPostProcessingSegment(
                text: text,
                boundaryMetadata: recognitionState.boundaryMetadata(forTranscriptSegment: segment)
            )
        }
        let rawText =
            localFileRequest == nil
                && ((retainsHistoryAudioForSession && history.retainsSourceAudio) || sourceHistoryRecordID != nil)
            ? currentResultText : nil
        let cleanupConfiguration =
            applicationConfiguration?.postProcessing ?? settings.transcriptPostProcessingConfiguration
        let pronunciationDictionary = settings.pronunciationDictionary
        let shouldRunRussianCorrection =
            applicationConfiguration?.usesRussianCorrection ?? settings.usesGigaAMRussianCorrection
        let speechCleanup = settings.conservativeSpeechCleanup
        let scriptConfiguration = settings.outputScriptConfiguration
        let naturalizationConfiguration = settings.textNaturalizationConfiguration
        let naturalizationEligible = importedAudioDuration == nil && !scriptConfiguration.enabled
        recognitionState.statusMessage =
            cleanupConfiguration.isEnabled
            ? "Cleaning up transcript…"
            : "Preparing transcript…"

        transcriptPostProcessingTask?.cancel()
        transcriptPostProcessingTask = Task { [weak self] in
            guard let self else { return }

            let cleanup = TranscriptPostProcessor.process(
                segments: segments,
                configuration: cleanupConfiguration
            )
            var finalText = cleanup.text
            var correctionApplied = false
            var correctionFailure: String?

            // Do not ask the correction model to rewrite an utterance that
            // consists entirely of hesitation sounds.
            let fillerOnly = speechCleanup.isFillerOnly(finalText)
            if fillerOnly { finalText = "" }
            if shouldRunRussianCorrection, !finalText.isEmpty, !Task.isCancelled {
                self.recognitionState.statusMessage =
                    self.russianCorrectionModels.isInstalled(.sageFREDT5Int8)
                    ? "Correcting Russian text…"
                    : "Downloading Russian correction model…"
                do {
                    let runtime = try await self.russianCorrectionRuntime.prepare(
                        installIfNeeded: true,
                        numberOfThreads: max(1, min(4, self.settings.gigaAMThreadCount))
                    )
                    try Task.checkCancellation()
                    let correction = try await runtime.correct(finalText)
                    if !correction.text.isEmpty {
                        correctionApplied = correction.didChange
                        finalText = correction.text
                    }
                    self.diagnostics.info(
                        "Russian transcript edit filtering completed",
                        metadata: [
                            "proposedEdits": String(correction.proposedEditCount),
                            "acceptedEdits": String(correction.acceptedEditCount),
                            "rejectedEdits": String(correction.rejectedEditCount),
                            "rejectedMeaningChanges": String(
                                correction.rejectedMeaningChangingEditCount
                            ),
                        ]
                    )
                } catch is CancellationError {
                    guard !Task.isCancelled,
                        self.operationID == finalizationOperationID,
                        self.recognitionState.phase == .finalizing
                    else { return }
                    correctionFailure = "Russian correction preparation was cancelled."
                    self.diagnostics.warning(
                        "Russian transcript correction was cancelled; using the cleaned ASR result"
                    )
                } catch {
                    correctionFailure =
                        self.localFileRequest == nil ? error.localizedDescription : "Correction failed"
                    self.diagnostics.warning(
                        "Russian transcript correction failed; using the cleaned ASR result",
                        metadata: ["error": correctionFailure ?? ""]
                    )
                }
            }

            let beforeSpeechCleanup = finalText
            finalText = speechCleanup.process(finalText)
            let speechCleanupChanged = fillerOnly || beforeSpeechCleanup != finalText
            guard !Task.isCancelled,
                self.operationID == finalizationOperationID,
                self.recognitionState.phase == .finalizing
            else { return }

            finalText = pronunciationDictionary.replacing(in: finalText)
            if self.localFileRequest != nil {
                let outcome: LocalTranscriptionOutcome =
                    self.recognitionState.pendingRecognitionWork.failedChunkCount == 0
                    ? .completed(
                        ConservativeSpeechCleanup.deliveryText(
                            finalText, preservesLineBreaks: speechCleanup.formatsSpokenCommands))
                    : .failed
                self.finishLocalFileRequest(outcome)
                return
            }
            await preparation?.value
            await recovery?.value
            await finalEngine?.cancelAndDrain()
            guard !Task.isCancelled, self.operationID == finalizationOperationID else { return }
            var preOutputTransformationText: String?
            if naturalizationEligible, naturalizationConfiguration.enabled,
                self.state.pendingRecognitionWork.failedChunkCount == 0,
                self.settings.textNaturalizationConfiguration == naturalizationConfiguration,
                !self.settings.outputScriptEnabled,
                TextNaturalization.prompt(original: finalText, configuration: naturalizationConfiguration) != nil
            {
                self.state.statusMessage = "Naturalizing transcript…"
                let input = finalText
                let worker = Task {
                    await self.textNaturalizer.run(original: input, configuration: naturalizationConfiguration)
                }
                let revocation = self.settings.$textNaturalizationEnabled.sink { enabled in
                    if !enabled { worker.cancel() }
                }
                defer { revocation.cancel() }
                let result = await withTaskCancellationHandler {
                    await worker.value
                } onCancel: {
                    worker.cancel()
                }
                guard !Task.isCancelled,
                    self.operationID == finalizationOperationID,
                    self.state.phase == .finalizing
                else { return }
                if !worker.isCancelled, self.settings.textNaturalizationConfiguration == naturalizationConfiguration,
                    !self.settings.outputScriptEnabled, result.outcome == .applied
                {
                    preOutputTransformationText = input
                    finalText = result.text
                }
                self.diagnostics.info("Text naturalization completed", metadata: ["outcome": result.outcome.rawValue])
            }
            if scriptConfiguration.enabled, !finalText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                self.state.pendingRecognitionWork.failedChunkCount == 0,
                self.settings.outputScriptConfiguration == scriptConfiguration
            {
                self.state.statusMessage = "Running output script…"
                let scriptInput = finalText
                let worker = Task.detached(priority: .userInitiated) {
                    LocalOutputScriptRunner.run(original: scriptInput, configuration: scriptConfiguration) {
                        Task.isCancelled
                    }
                }
                // Consent revocation (including command edits) also stops the
                // current worker, not just future invocations.
                let revocation = self.settings.$outputScriptEnabled.sink { enabled in
                    if !enabled { worker.cancel() }
                }
                defer { revocation.cancel() }
                let result = await withTaskCancellationHandler {
                    await worker.value
                } onCancel: {
                    worker.cancel()
                }
                guard !Task.isCancelled,
                    self.operationID == finalizationOperationID,
                    self.state.phase == .finalizing
                else { return }
                if !worker.isCancelled, self.settings.outputScriptConfiguration == scriptConfiguration,
                    result.outcome == .applied, result.text != result.original
                {
                    preOutputTransformationText = result.original
                    finalText = result.text
                }
                self.diagnostics.info(
                    "Output script completed",
                    metadata: ["outcome": String(describing: result.outcome)]
                )
            }
            self.transcriptPostProcessingTask = nil
            self.state.finalizeResult(
                finalizedSegmentsOnly: finalizedSegmentsOnly,
                processedText: finalText,
                preOutputTransformationText: preOutputTransformationText,
                preservesSpokenLineBreaks: speechCleanup.formatsSpokenCommands
            )
            self.state.beginVocabularyLearning(
                sessionID: finalizationOperationID, enabled: self.settings.recognitionVocabularyLearningEnabled
            )
            if let benchmark = self.liveBenchmark {
                var timingMetadata = benchmark.finish(
                    hasText: !TranscriptTextMerger.isEffectivelyEmpty(self.currentResultText)
                ).mapValues { String(format: "%.6f", $0) }
                timingMetadata["operation"] = finalizationOperationID.uuidString
                timingMetadata["engine"] = self.currentEngineName
                self.diagnostics.info("ASR live benchmark completed", metadata: timingMetadata)
                self.liveBenchmark = nil
            }
            var metadata = [
                "characters": String(self.currentResultText.count),
                "finalizedOnly": String(finalizedSegmentsOnly),
                "failedChunks": String(self.recognitionState.pendingRecognitionWork.failedChunkCount),
                "segments": String(self.recognitionState.transcriptSession.segments.count),
                "cleanupEnabled": String(cleanupConfiguration.isEnabled),
                "spokenFormattingEnabled": String(speechCleanup.formatsSpokenCommands),
                "hesitationRemovalEnabled": String(speechCleanup.removesFillers),
                "speechCleanupChanged": String(speechCleanupChanged),
                "removedSegments": String(cleanup.removedSegmentCount),
                "stitchedBoundaries": String(cleanup.stitchedBoundaryCount),
                "russianCorrectionEnabled": String(shouldRunRussianCorrection),
                "russianCorrectionApplied": String(correctionApplied),
            ]
            if let correctionFailure { metadata["russianCorrectionFailure"] = correctionFailure }
            self.diagnostics.info("Recognition finalization completed", metadata: metadata)
            self.persistFinalResult(rawText: rawText)
            self.presentCompletedResult()
        }
    }

    private func presentCompletedResult() {
        defer { endApplicationSession() }
        let completionOperation = operationID
        let hasText = !currentResultText.isEmpty
        let hasChunkFailures = state.pendingRecognitionWork.failedChunkCount > 0
        if state.preOutputTransformationText != nil {
            state.completionPresentation = .interactive
            state.statusMessage = "Review transformed transcript"
            onHideCompactPanel?()
            onShowFullTranscript?()
            return
        }
        if importedAudioDuration != nil {
            switch WhisperFileImportPolicy.terminalPresentation(
                hasText: hasText,
                failedChunkCount: state.pendingRecognitionWork.failedChunkCount
            ) {
            case .partialIssue:
                state.completionPresentation = .partialIssue
                state.statusMessage = "Completed with an issue"
            case .interactive:
                state.completionPresentation = .interactive
                state.statusMessage = "Imported transcript ready"
                onHideCompactPanel?()
                onShowFullTranscript?()
            case .noSpeech:
                state.completionPresentation = .interactive
                state.statusMessage = "No speech recognized"
                onHideCompactPanel?()
                onShowFullTranscript?()
            }
            return
        }
        if hasChunkFailures {
            state.completionPresentation = .partialIssue
            state.statusMessage = "Completed with an issue"
            return
        }
        state.completionPresentation =
            hasText && recordingInitiator == .hotKeyHold ? .none : (hasText ? .success : .noSpeech)
        if hasText, settings.pasteLastEnabled { lastDictation = currentResultText }

        switch recordingInitiator {
        case .hotKeyHold:
            let behavior = applicationConfiguration?.hotKeyCompletion ?? settings.hotKeyCompletionBehavior
            let snapshot = state.resultDeliverySnapshot
            guard hasText else {
                finishHotKeyResult(
                    behavior: behavior, hasText: false, outcome: .copied,
                    completionOperation: completionOperation, snapshot: snapshot
                )
                return
            }

            let mode: DictationDeliveryService.Mode
            switch behavior {
            case .paste, .pasteAndRestore:
                mode = .paste(target: dictationTarget, restore: behavior == .pasteAndRestore)
            case .copyAndClose, .copyAndOpenEditor:
                mode = .copy
            }
            // Only publish success once the actual clipboard transaction has
            // completed, including an asynchronously delayed rapid paste.
            state.statusMessage = "Delivering transcript…"
            dictationDelivery.submit(
                currentResultText,
                mode: mode,
                isCurrent: { [weak self] in
                    guard let self else { return false }
                    return self.isCurrentResultDelivery(operation: completionOperation, snapshot: snapshot)
                },
                completion: { [weak self] outcome in
                    self?.finishHotKeyResult(
                        behavior: behavior, hasText: true, outcome: outcome,
                        completionOperation: completionOperation, snapshot: snapshot
                    )
                }
            )

        case .hotKeyLatched, .menu:
            switch applicationConfiguration?.menuCompletion ?? settings.menuCompletionBehavior {
            case .compactResult:
                state.completionPresentation = hasText ? .interactive : .noSpeech
                state.statusMessage = hasText ? "Transcript ready" : "No speech recognized"
            case .openEditor:
                state.completionPresentation = .interactive
                state.statusMessage = hasText ? "Ready to edit" : "No speech recognized"
                onHideCompactPanel?()
                onShowFullTranscript?()
            }

        case nil:
            state.completionPresentation = .interactive
        }
    }

    private func finishHotKeyResult(
        behavior: AppSettings.HotKeyCompletionBehavior,
        hasText: Bool,
        outcome: DictationDeliveryOutcome,
        completionOperation: UUID,
        snapshot: AppState.ResultDeliverySnapshot
    ) {
        guard isCurrentResultDelivery(operation: completionOperation, snapshot: snapshot) else { return }
        guard outcome != .failed else {
            state.completionPresentation = .interactive
            state.statusMessage = "Could not deliver transcript"
            onHideCompactPanel?()
            onShowFullTranscript?()
            return
        }
        let deliveryStatus = outcome == .pasteSubmitted ? "Paste submitted" : "Copied"
        if hasText {
            state.completionPresentation = .success
            state.statusMessage = deliveryStatus
        }
        Task { [weak self] in
            guard let self else { return }
            try? await Task.sleep(for: self.settings.panelFeedbackDelay(480))
            guard self.isCurrentResultDelivery(operation: completionOperation, snapshot: snapshot) else { return }

            if hasText {
                self.state.completionPresentation = .copied
                self.state.statusMessage = deliveryStatus
                try? await Task.sleep(for: self.settings.panelFeedbackDelay(650))
            } else {
                try? await Task.sleep(for: self.settings.panelFeedbackDelay(550))
            }

            guard self.isCurrentResultDelivery(operation: completionOperation, snapshot: snapshot) else { return }
            switch behavior {
            case .copyAndClose, .paste, .pasteAndRestore:
                self.onHideCompactPanel?()
                self.onHideFullTranscript?()
                self.state.phase = .idle
                self.state.completionPresentation = .none
                self.state.statusMessage = "Ready"
                self.recordingInitiator = nil
                self.dictationTarget = nil
                self.state.clearRecordingContext()
                self.recognitionEngine = nil
                self.currentHistoryRecordID = nil
                self.state.discardTranscriptContent()
            case .copyAndOpenEditor:
                self.state.completionPresentation = .interactive
                self.state.statusMessage = hasText ? "Ready to edit" : "No speech recognized"
                self.onHideCompactPanel?()
                self.onShowFullTranscript?()
            }
        }
    }

    private func persistFinalResult(rawText: String?) {
        defer { discardHistoryAudio() }
        // Never create a blank final record or attach source audio to an
        // earlier recovery checkpoint when final cleanup removed all speech.
        guard !state.resultTextForHistory.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            currentHistoryRecordID = nil
            return
        }
        guard
            persistCurrentTranscriptCheckpoint(
                reason: "final result", force: true, rawText: rawText, isFinalResult: true
            ), let id = currentHistoryRecordID, let audio = pendingHistoryAudio
        else { return }
        history.storeSourceAudio(audio, id: id)
    }

    @discardableResult
    private func persistCurrentTranscriptCheckpoint(
        reason: String,
        force: Bool = false,
        rawText: String? = nil,
        isFinalResult: Bool = false
    ) -> Bool {
        guard localFileRequest == nil, settings.historyStorageMode == .encrypted else { return false }
        guard
            TranscriptHistoryRetryPolicy.shouldPersist(
                sourceHistoryRecordID: sourceHistoryRecordID,
                isFinalResult: isFinalResult,
                failedChunkCount: state.pendingRecognitionWork.failedChunkCount
            )
        else { return false }
        flushRecognitionUpdates()
        let text =
            state.phase == .result
            ? state.resultTextForHistory.trimmingCharacters(in: .whitespacesAndNewlines)
            : currentResultText
        guard !text.isEmpty else { return false }
        // Keep real recovery text unchanged, but never checkpoint a draft
        // consisting solely of the fillers the user opted to remove.
        if !isFinalResult, settings.conservativeSpeechCleanup.isFillerOnly(text) { return false }

        let now = Date()
        guard
            force
                || text != lastHistoryCheckpointText
                || now.timeIntervalSince(lastHistoryCheckpointAt) >= 2
        else { return false }

        let startedAt = recordingStartedAt ?? now
        let id = currentHistoryRecordID ?? UUID()
        let existingPinned = history.records.first(where: { $0.id == id })?.isPinned ?? false
        let capturedDuration = max(
            state.recordingDuration,
            audioCapture.currentCapturedDuration
        )
        let record = TranscriptHistoryRecord(
            id: id,
            createdAt: startedAt,
            updatedAt: now,
            text: text,
            duration: importedAudioDuration
                ?? max(capturedDuration, now.timeIntervalSince(startedAt)),
            languageIdentifier: settings.activeLanguageIdentifier,
            engineName: currentEngineName,
            isPinned: existingPinned,
            rawText: rawText,
            modelIdentifier: historyModelIdentifier,
            profileIdentifier: historyProfileIdentifier,
            sourceHistoryRecordID: sourceHistoryRecordID
        )
        currentHistoryRecordID = id
        guard history.upsert(record) else {
            diagnostics.error(
                "Transcript recovery checkpoint failed",
                metadata: [
                    "reason": reason,
                    "characters": String(text.count),
                    "historyUnlocked": String(history.isUnlocked),
                    "error": history.lastError ?? "Unknown history write error",
                ]
            )
            return false
        }
        lastHistoryCheckpointText = text
        lastHistoryCheckpointAt = now
        diagnostics.info(
            "Transcript recovery checkpoint saved",
            metadata: [
                "reason": reason,
                "characters": String(text.count),
                "historyUnlocked": String(history.isUnlocked),
            ]
        )
        return true
    }

    private func persistEditedResultIfNeeded() {
        guard localFileRequest == nil, let currentHistoryRecordID, state.phase == .result,
            !state.resultTextForHistory.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else { return }
        history.updateText(id: currentHistoryRecordID, text: state.resultTextForHistory)
    }

    private func enqueueRecognitionUpdate(_ update: RecognitionUpdate) {
        pendingRecognitionUpdates.append(update)
        if update.segment.kind == .sessionFinal {
            flushRecognitionUpdates()
            return
        }
        guard recognitionUpdateFlushTask == nil else { return }
        let delay = importedAudioDuration == nil ? 0.08 : 0.30
        recognitionUpdateFlushTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard let self, !Task.isCancelled else { return }
            self.recognitionUpdateFlushTask = nil
            self.flushRecognitionUpdates()
        }
    }

    private func flushRecognitionUpdates() {
        recognitionUpdateFlushTask?.cancel()
        recognitionUpdateFlushTask = nil
        guard !pendingRecognitionUpdates.isEmpty else { return }
        let updates = pendingRecognitionUpdates
        pendingRecognitionUpdates.removeAll(keepingCapacity: true)
        recognitionState.applyRecognitionUpdates(updates)
        if localFileRequest == nil, let liveBenchmark,
            !TranscriptTextMerger.isEffectivelyEmpty(state.combinedTranscript)
        {
            liveBenchmark.publishedText()
        }
    }

    private func cancelRecognitionUpdateFlush(discardPending: Bool) {
        recognitionUpdateFlushTask?.cancel()
        recognitionUpdateFlushTask = nil
        if discardPending {
            pendingRecognitionUpdates.removeAll(keepingCapacity: true)
        } else {
            flushRecognitionUpdates()
        }
    }

    private func configureRecognitionCallbacks(for engine: RecognitionEngine) {
        engine.onUpdate = { [weak self, weak engine] update in
            DispatchQueue.main.async {
                guard let self, let engine, self.recognitionEngine === engine else { return }
                self.enqueueRecognitionUpdate(update)
            }
        }
        engine.onFinished = { [weak self, weak engine] in
            DispatchQueue.main.async {
                guard let self, let engine, self.recognitionEngine === engine,
                    self.recognitionState.phase == .finalizing,
                    RecognitionFinalizationPolicy.action(for: .engineFinished) == .complete
                else { return }
                self.flushRecognitionUpdates()
                self.engineDidFinish = true
                self.diagnostics.info("Recognition engine finished")
                let state = self.recognitionState
                state.finishRecognitionEngine()
                self.completeRecognitionIfReady()
            }
        }
        engine.onMetrics = { [weak self, weak engine] metrics in
            DispatchQueue.main.async {
                guard let self, let engine, self.recognitionEngine === engine else { return }
                let state = self.recognitionState
                state.applyRecognitionMetrics(metrics)
                if state.phase == .listening, metrics.queueDepth > 0 {
                    state.statusMessage = "Listening · \(metrics.engineName) · queue \(metrics.queueDepth)"
                } else if state.phase == .finalizing, self.importedAudioDuration == nil {
                    state.statusMessage =
                        metrics.queueDepth > 0
                        ? "Processing remaining \(metrics.engineName) chunks… queue \(metrics.queueDepth)"
                        : "Completing transcript…"
                }
            }
        }
        engine.onChunkOutcome = { [weak self, weak engine] outcome in
            DispatchQueue.main.async {
                guard let self, let engine, self.recognitionEngine === engine else { return }
                self.flushRecognitionUpdates()
                let chunkID: UUID
                switch outcome {
                case .completed(let id):
                    chunkID = id
                    self.diagnostics.info("Recognition chunk completed", metadata: ["chunk": id.uuidString])
                    self.recognitionState.resolveRecognitionChunk(id: id, failed: false)
                case .failed(let id, let message):
                    chunkID = id
                    self.diagnostics.error(
                        "Recognition chunk failed",
                        metadata: [
                            "chunk": id.uuidString,
                            "error": self.localFileRequest == nil ? message : "Recognition failed",
                        ]
                    )
                    self.recognitionState.resolveRecognitionChunk(id: id, failed: true)
                    self.recognitionState.lastError = self.localFileRequest == nil ? message : "Recognition failed"
                    self.recognitionState.statusMessage = "A chunk failed; continuing with the remaining audio…"
                case .cancelled(let id):
                    chunkID = id
                    self.recognitionState.resolveRecognitionChunk(id: id, failed: true)
                }
                self.resolveImportedChunkWaiter(outcome, id: chunkID)
                self.persistCurrentTranscriptCheckpoint(reason: "recognition chunk completed")
                self.completeRecognitionIfReady()
            }
        }
        engine.onError = { [weak self, weak engine] error in
            DispatchQueue.main.async {
                guard let self, let engine, self.recognitionEngine === engine else { return }
                if self.localFileRequest != nil {
                    self.finishLocalFileRequest(.failed)
                    return
                }
                self.flushRecognitionUpdates()
                self.diagnostics.error(
                    "Recognition engine error",
                    metadata: ["engine": engine.displayName, "error": error.localizedDescription]
                )
                self.cancelImportedChunkWaiters()
                self.persistCurrentTranscriptCheckpoint(reason: "recognition engine error", force: true)
                if self.importedAudioDuration == nil, self.recognitionState.phase == .finalizing {
                    self.recognitionState.lastError = error.localizedDescription
                    self.recognitionState.statusMessage = "A chunk failed; finishing the remaining recognition queue…"
                    return
                }

                // A terminal error can arrive while engine start, capture
                // activation or file preparation is suspended. Invalidate
                // that operation before retiring its engine; keep the exact
                // tasks admitted until their actual completion.
                self.operationID = UUID()
                let tasks = [self.startTask, self.inputReconnectTask, self.transcriptPostProcessingTask]
                for task in tasks { task?.cancel() }
                self.startTask = nil
                self.inputReconnectTask = nil
                self.transcriptPostProcessingTask = nil
                self.finalizationTimeoutTask?.cancel()
                self.finalizationTimeoutTask = nil
                self.finalizationCompletionTask?.cancel()
                self.finalizationCompletionTask = nil
                self.hotKeyReleaseStopTask?.cancel()
                self.hotKeyReleaseStopTask = nil
                _ = self.audioCapture.stop(flushFinalChunk: false)
                self.endDebugAudioRecording()
                self.discardHistoryAudio()
                self.endApplicationSession()
                self.retireOrdinaryRecognition(engine, waitingFor: tasks)
                self.recognitionState.fail(error.localizedDescription)
            }
        }
    }

    private func completeRecognitionIfReady() {
        guard recognitionState.phase == .finalizing,
            engineDidFinish,
            recognitionState.pendingRecognitionWork.chunkCount == 0
        else { return }

        let elapsed = Date().timeIntervalSince(finalizationStartedAt ?? Date())
        let remainingDelay = FinalizationFeedbackPolicy.remainingDelay(
            elapsed: elapsed,
            minimumVisibleDuration: settings.panelTransitionDuration(minimumFinalizationFeedbackDuration)
        )
        guard remainingDelay > 0 else {
            finalizationCompletionTask?.cancel()
            finalizationCompletionTask = nil
            finalizeCurrentResult()
            return
        }
        guard finalizationCompletionTask == nil else { return }

        let completionOperation = operationID
        finalizationCompletionTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(remainingDelay))
            guard let self,
                !Task.isCancelled,
                self.operationID == completionOperation,
                self.recognitionState.phase == .finalizing,
                self.engineDidFinish,
                self.recognitionState.pendingRecognitionWork.chunkCount == 0
            else { return }
            self.finalizationCompletionTask = nil
            self.finalizeCurrentResult()
        }
    }

    private func configureAudioCallbacks(sendToRecognizer: Bool, engine: RecognitionEngine?) {
        if sendToRecognizer, let engine,
            engine.audioInputMode == .continuousBuffers || engine.audioInputMode == .continuousBuffersAndVADChunks
        {
            audioCapture.onAudioBuffer = nil
            audioCapture.onTimedAudioBuffer = { [weak engine] buffer, range in
                engine?.append(buffer, captureTimeRange: range)
            }
        } else {
            audioCapture.onAudioBuffer = nil
            audioCapture.onTimedAudioBuffer = nil
        }

        let callbackOperationID = operationID
        let captureMetricsMailbox = captureMetricsMailbox
        let liveBenchmark = liveBenchmark
        audioCapture.onMetrics = { [captureMetricsMailbox, liveBenchmark] metrics in
            if metrics.recordingDuration > 0 {
                liveBenchmark?.capturedAudio()
            }
            captureMetricsMailbox.submit(metrics, operationID: callbackOperationID)
        }

        audioCapture.onChunk = { [weak self, weak engine] chunk in
            let shouldSend =
                sendToRecognizer
                && (engine?.audioInputMode == .vadChunks
                    || engine?.audioInputMode == .continuousBuffersAndVADChunks)
            if shouldSend {
                // append() must happen inside the audio callback. stop() drains
                // this callback before finish(), which guarantees the tail is
                // accepted without ever blocking the callback on the main actor.
                engine?.append(chunk)
            }
            DispatchQueue.main.async { [weak self, weak engine] in
                guard let self, self.operationID == callbackOperationID else { return }
                self.handleCapturedChunk(
                    chunk,
                    queuedForRecognition: shouldSend,
                    engine: engine
                )
            }
        }
    }

    private func prepareHistorySession(sourceID: UUID? = nil) {
        discardHistoryAudio()
        retainsHistoryAudioForSession = history.retainsSourceAudio
        sourceHistoryRecordID = sourceID
        historyProfileIdentifier =
            applicationConfiguration?.effective.recognitionProfile.rawValue ?? settings.recognitionProfile.rawValue
        switch settings.recognitionBackend {
        case .appleSpeech:
            historyModelIdentifier = settings.recognitionBackend.rawValue
        case .whisper:
            historyModelIdentifier = settings.whisperModelID.rawValue
        case .gigaAM:
            historyModelIdentifier = settings.gigaAMModelID.rawValue
        case .qwen3ASR, .parakeet:
            historyModelIdentifier = settings.selectedLocalONNXModel?.rawValue
        }
    }

    private func discardHistoryAudio() {
        historyAudioCapture?.discard()
        historyAudioCapture = nil
        pendingHistoryAudio = nil
    }

    private func beginDebugAudioRecordingIfEnabled(sessionID: UUID) {
        let debugEnabled = settings.debugAudioRecordingEnabled
        let historyCapture =
            retainsHistoryAudioForSession
            ? HistoryAudioCaptureBuffer(maximumBytes: HistoryModel.maximumSourceAudioBytes)
            : nil
        guard debugEnabled || historyCapture != nil else {
            audioCapture.onCapturedSamples = nil
            capturedAudioSessionID = nil
            return
        }
        capturedAudioSessionID = sessionID
        historyAudioCapture = historyCapture
        if debugEnabled { debugAudioRecordingStore.start(sessionID: sessionID) }
        audioCapture.onCapturedSamples = { [debugAudioRecordingStore] samples, sampleRate in
            if debugEnabled {
                debugAudioRecordingStore.append(
                    sessionID: sessionID,
                    samples: samples,
                    sampleRate: sampleRate
                )
            }
            historyCapture?.append(samples: samples, sampleRate: sampleRate)
        }
    }

    private func endDebugAudioRecording(retainHistoryAudio: Bool = false) {
        guard let sessionID = capturedAudioSessionID else {
            audioCapture.onCapturedSamples = nil
            if !retainHistoryAudio { discardHistoryAudio() }
            return
        }
        endDebugAudioRecording(sessionID: sessionID, retainHistoryAudio: retainHistoryAudio)
    }

    private func endDebugAudioRecording(sessionID: UUID, retainHistoryAudio: Bool = false) {
        guard capturedAudioSessionID == sessionID else { return }
        audioCapture.onCapturedSamples = nil
        capturedAudioSessionID = nil
        debugAudioRecordingStore.finish(sessionID: sessionID)
        if retainHistoryAudio {
            pendingHistoryAudio = historyAudioCapture?.finish()
            historyAudioCapture = nil
        } else {
            discardHistoryAudio()
        }
    }

    func flushCaptureMetricsForDisplay() {
        guard let pending = captureMetricsMailbox.takeLatest(),
            pending.operationID == operationID,
            state.phase == .preparing
                || state.phase == .listening
                || state.phase == .monitoring
        else { return }
        applyCaptureMetrics(pending.metrics)
    }

    private func applyCaptureMetrics(_ metrics: AudioCaptureMetrics) {
        state.currentLevelDB = metrics.rmsDB
        state.noiseFloorDB = metrics.vadSnapshot.noiseFloorDB
        state.thresholdDB = metrics.vadSnapshot.thresholdDB
        state.voiceActivityState = metrics.vadSnapshot.state
        state.updatePendingFeedbackVoiceActivity(
            recordingDuration: metrics.recordingDuration,
            voiceActivityState: metrics.vadSnapshot.state
        )
        state.updateCaptureProgress(
            recordingDuration: metrics.recordingDuration,
            pendingAudioDuration: metrics.pendingAudioDuration
        )
        state.appendAudioLevel(metrics.normalizedLevel, peakDB: metrics.peakDB)
    }

    private func handleCapturedChunk(
        _ chunk: AudioChunk,
        queuedForRecognition: Bool,
        engine: RecognitionEngine?
    ) {
        guard
            state.phase == .listening
                || state.phase == .stopping
                || state.phase == .finalizing
        else { return }

        state.emittedChunkCount += 1
        diagnostics.info(
            "Audio chunk emitted",
            metadata: [
                "chunk": chunk.id.uuidString,
                "duration": String(format: "%.3f", chunk.duration),
                "boundary": chunk.boundaryReason.rawValue,
                "overlapSeconds": String(format: "%.3f", chunk.trailingOverlapDuration),
            ]
        )
        guard queuedForRecognition else { return }
        guard
            let engine,
            recognitionEngine === engine,
            !engineDidFinish
        else { return }

        state.queueRecognitionChunk(chunk)
    }
}
