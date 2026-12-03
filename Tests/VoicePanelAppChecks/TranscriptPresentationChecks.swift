import AppKit
import Foundation
import VoicePanelCore

private enum PresentationCheckFailure: Error {
    case failed(String)
}

@MainActor
private func require(_ condition: @autoclosure () -> Bool, _ message: String) throws {
    guard condition() else { throw PresentationCheckFailure.failed(message) }
}

@MainActor
private func update(
    id: UUID, sequence: Int, text: String, kind: TranscriptSegmentUpdateKind = .partial
) -> RecognitionUpdate {
    RecognitionUpdate(
        segment: TranscriptSegmentUpdate(
            segmentID: id, sequence: sequence,
            stableText: kind == .partial ? "" : text,
            partialText: kind == .partial ? text : "", kind: kind
        ),
        shouldDimPartialText: kind == .partial
    )
}

@MainActor
private func chunk() -> AudioChunk {
    AudioChunk(samples: Array(repeating: 0.1, count: 160), sampleRate: 160, boundaryReason: .silence)
}

@MainActor
private func pending(_ state: AppState) -> Bool {
    state.pendingFeedbackPresentation(maximumItemCount: 8).hasVisibleItems
}

@MainActor
private func render(_ view: TranscriptTextViewportView) throws -> NSBitmapImageRep {
    guard
        let bitmap = NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: Int(view.bounds.width), pixelsHigh: Int(view.bounds.height),
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
        ), let graphics = NSGraphicsContext(bitmapImageRep: bitmap)
    else {
        throw PresentationCheckFailure.failed("Could not create a native viewport bitmap")
    }
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = graphics
    graphics.cgContext.clear(view.bounds)
    view.draw(view.bounds)
    NSGraphicsContext.restoreGraphicsState()
    return bitmap
}

@MainActor
private func compareRightEdge(_ left: NSBitmapImageRep, _ right: NSBitmapImageRep, width: Int = 60) throws {
    try require(left.pixelsWide == right.pixelsWide && left.pixelsHigh == right.pixelsHigh, "Bitmap dimensions differ")
    var difference: CGFloat = 0
    var ink: CGFloat = 0
    for y in 0..<left.pixelsHigh {
        for x in (left.pixelsWide - width)..<left.pixelsWide {
            guard let a = left.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB),
                let b = right.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB)
            else { throw PresentationCheckFailure.failed("Could not sample viewport pixels") }
            difference += abs(a.alphaComponent - b.alphaComponent)
            ink += b.alphaComponent
        }
    }
    try require(ink > 5, "The latest text must actually draw visible glyphs")
    try require(difference / ink < 0.03, "The newest glyphs differ from the reference tail: \(difference / ink)")
}

@MainActor
private func saveSnapshot(_ bitmap: NSBitmapImageRep, name: String) throws {
    guard let path = ProcessInfo.processInfo.environment["VOICEPANEL_TRANSCRIPT_CHECK_ARTIFACT_DIR"] else { return }
    let directory = URL(fileURLWithPath: path, isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    let image = NSImage(size: NSSize(width: bitmap.pixelsWide, height: bitmap.pixelsHigh))
    image.lockFocus()
    let bounds = NSRect(origin: .zero, size: image.size)
    NSColor.white.setFill()
    bounds.fill()
    if let cgImage = bitmap.cgImage, let context = NSGraphicsContext.current?.cgContext {
        context.setBlendMode(.normal)
        context.draw(cgImage, in: bounds)
    }
    image.unlockFocus()
    guard let tiff = image.tiffRepresentation,
        let flattened = NSBitmapImageRep(data: tiff),
        let data = flattened.representation(using: .png, properties: [:])
    else {
        throw PresentationCheckFailure.failed("Could not encode viewport snapshot")
    }
    try data.write(to: directory.appendingPathComponent(name))
}

@main
private struct TranscriptPresentationChecks {
    @MainActor
    static func main() async throws {
        _ = NSApplication.shared
        NSApp.setActivationPolicy(.prohibited)
        try checkExclusiveRecognitionAdmission()
        try checkAdmissionBeforeCaptureHandoff()
        try checkPrivateLocalImportResult()
        try await checkLocalServiceAdmission()
        try checkDraftAndFinalLifetime()
        try checkCallbackOrderingAndReset()
        try checkContinuousFinalAcknowledgement()
        try checkPendingDraftTimeline()
        try checkDraftStylingLifetime()
        try await checkScrollScheduling()
        try checkNativeSingleLineRendering()
        try checkNativeWrappedRendering()
        try checkAnimationCatchup()
        try checkLongTranscriptUpdates()
        try checkOutputScriptRestoration()
        try checkVocabularyLearningLifetime()
        try checkScriptVocabularyIsolation()
        try checkQueuedResultDeliverySnapshot()
        print("All 18 native transcript presentation checks passed.")
    }

    @MainActor
    private static func checkQueuedResultDeliverySnapshot() throws {
        let state = AppState()
        state.finalizeResult(processedText: "rewritten", preOutputTransformationText: "original")
        let requested = state.resultDeliverySnapshot
        var queue = PasteDeliveryQueue<AppState.ResultDeliverySnapshot>()
        queue.recordPaste(at: 10)
        queue.enqueue(requested)
        try require(queue.takeReady(at: 10.02) == nil, "Copy did not respect paste settling")
        state.editableText = "later edit"
        guard let delayed = queue.takeReady(at: 10.11) else {
            throw PresentationCheckFailure.failed("Queued copy was lost")
        }
        try require(delayed != state.resultDeliverySnapshot, "Later edit matched old copy request")
        try require(state.resultTextForHistory == "original", "Queued edit reached history before approval")

        let composed = "Read /tmp/\u{e9}"
        let decomposed = "Read /tmp/e\u{301}"
        try require(composed == decomposed, "Fixture must be canonically equivalent")
        state.editableText = composed
        queue.recordPaste(at: 20)
        queue.enqueue(state.resultDeliverySnapshot)
        state.editableText = decomposed
        guard let unicodeDelayed = queue.takeReady(at: 20.11) else {
            throw PresentationCheckFailure.failed("Queued Unicode copy was lost")
        }
        try require(unicodeDelayed != state.resultDeliverySnapshot, "Byte-distinct edit matched queued copy")
        try require(state.resultTextForHistory == "original", "Stale Unicode copy accepted script result")
        let originalComposed = AppState.ResultDeliverySnapshot(
            phase: .result, editableText: "rewritten", preOutputTransformationText: composed
        )
        let originalDecomposed = AppState.ResultDeliverySnapshot(
            phase: .result, editableText: "rewritten", preOutputTransformationText: decomposed
        )
        try require(originalComposed != originalDecomposed, "Byte-distinct original matched review snapshot")

        let edited = state.resultDeliverySnapshot
        state.restorePreOutputTransformationText()
        try require(edited != state.resultDeliverySnapshot, "Restored text matched stale review request")
        try require(state.resultTextForHistory == "original", "Restore changed history unexpectedly")

        state.finalizeResult(processedText: "rewritten", preOutputTransformationText: "original")
        let approved = state.resultDeliverySnapshot
        try require(approved == state.resultDeliverySnapshot, "Unchanged request did not match")
        state.acceptOutputTransformationReview()
        try require(approved != state.resultDeliverySnapshot, "Approval left old review snapshot current")
        try require(state.resultTextForHistory == "rewritten", "Successful review did not update history text")

        let automatic = state.resultDeliverySnapshot
        state.editableText = "edited during delivery feedback"
        try require(automatic != state.resultDeliverySnapshot, "Feedback could dismiss edited result")
        state.phase = .idle
        try require(automatic != state.resultDeliverySnapshot, "Dismissal left delivery current")
        state.resetForNewSession()
        try require(automatic != state.resultDeliverySnapshot, "New session matched stale delivery")
        print("PASS  Queued result delivery invalidates edited, restored, approved and dismissed snapshots")
    }

    @MainActor
    private static func checkOutputScriptRestoration() throws {
        let state = AppState()
        state.finalizeResult(processedText: "normal transcript")
        try require(state.editableText == "normal transcript", "Default finalization changed")
        try require(state.preOutputTransformationText == nil, "Disabled script retained an original")

        state.finalizeResult(processedText: "rewritten transcript", preOutputTransformationText: "original transcript")
        try require(state.editableText == "rewritten transcript", "Script result was not presented")
        try require(state.preOutputTransformationText == "original transcript", "Pre-script text was lost")
        try require(state.resultTextForHistory == "original transcript", "Unapproved script output reached history")
        state.restorePreOutputTransformationText()
        try require(state.editableText == "original transcript", "Restoration did not recover original")
        try require(state.preOutputTransformationText == nil, "Restoration left a stale original")
        state.editableText = "edited restored original"
        try require(state.resultTextForHistory == "edited restored original", "Restored edits did not reach history")

        state.finalizeResult(processedText: "rewritten transcript", preOutputTransformationText: "original transcript")
        state.editableText = "reviewed and edited transcript"
        try require(state.resultTextForHistory == "original transcript", "Unapproved edit reached history")
        state.acceptOutputTransformationReview()
        try require(
            state.resultTextForHistory == "reviewed and edited transcript", "Approved edit did not reach history")
        try require(state.preOutputTransformationText == nil, "Approval retained stale script input")
        state.finalizeResult(processedText: "rewritten again", preOutputTransformationText: "original again")
        state.phase = .idle
        try require(state.preOutputTransformationText == nil, "Leaving result retained script input")

        state.finalizeResult(processedText: "rewritten again", preOutputTransformationText: "original again")
        state.resetForNewSession()
        state.restorePreOutputTransformationText()
        try require(
            state.preOutputTransformationText == nil && state.editableText.isEmpty, "New session leaked script text"
        )
        state.finalizeResult(processedText: "rewritten again", preOutputTransformationText: "original again")
        state.discardTranscriptContent()
        state.restorePreOutputTransformationText()
        try require(
            state.preOutputTransformationText == nil && state.editableText.isEmpty, "Dismissal leaked script text"
        )
        print("PASS  Script result review, restoration, and session isolation")
    }

    @MainActor
    private static func checkVocabularyLearningLifetime() throws {
        let state = AppState()
        let id = UUID()
        state.finalizeResult(processedText: "Try swiftui today")
        state.beginVocabularyLearning(sessionID: id, enabled: false)
        try require(!state.canReviewVocabularyCorrection, "Disabled review captured a baseline")
        state.beginVocabularyLearning(sessionID: id, enabled: true)
        state.editableText = "Try SwiftUI today"
        guard let proposal = state.requestVocabularyReview(enabled: true) else {
            throw PresentationCheckFailure.failed("No proposal for explicit edit")
        }
        try require(proposal.canonical == "SwiftUI", "Unexpected proposed mapping")
        try require(state.pendingVocabularyProposal == proposal, "Pending review was not exposed")
        state.editableText = "Try SwiftUI tomorrow"
        try require(state.approveVocabularyReview(proposal, enabled: true) == nil, "Stale edit was approved")
        state.editableText = "Try SwiftUI today"
        _ = state.requestVocabularyReview(enabled: true)
        state.clearVocabularyLearning()
        try require(state.approveVocabularyReview(proposal, enabled: true) == nil, "Opt-out retained review")
        state.finalizeResult(processedText: "Try swiftui today")
        state.beginVocabularyLearning(sessionID: UUID(), enabled: true)
        state.editableText = "Try SwiftUI today"
        _ = state.requestVocabularyReview(enabled: true)
        state.phase = .idle
        try require(!state.canReviewVocabularyCorrection, "Dismissal retained baseline")
        try require(state.pendingVocabularyProposal == nil, "Dismissal retained pending proposal")
        state.finalizeResult(processedText: "Try swiftui today")
        state.beginVocabularyLearning(sessionID: UUID(), enabled: true)
        state.editableText = "Try SwiftUI today"
        _ = state.requestVocabularyReview(enabled: true)
        try require(state.approveVocabularyReview(proposal, enabled: true) == proposal, "Approval failed")
        try require(!state.canReviewVocabularyCorrection, "Approval retained baseline")
        print("PASS  Explicit vocabulary review, stale edit, opt-out and dismissal")
    }

    @MainActor
    private static func checkScriptVocabularyIsolation() throws {
        let state = AppState()
        let id = UUID()
        state.finalizeResult(processedText: "Try swiftui today")
        state.beginVocabularyLearning(sessionID: id, enabled: true)
        state.editableText = "Try SwiftUI today"
        guard let old = state.requestVocabularyReview(enabled: true) else {
            throw PresentationCheckFailure.failed("Expected initial proposal")
        }

        state.finalizeResult(processedText: "Try swiftui today", preOutputTransformationText: "Try SwiftUI today")
        state.beginVocabularyLearning(sessionID: id, enabled: true)
        try require(!state.canReviewVocabularyCorrection, "Script review exposed vocabulary learning")
        try require(state.pendingVocabularyProposal == nil, "Script review retained previous proposal")
        state.editableText = "Try SwiftUI today"
        try require(state.requestVocabularyReview(enabled: true) == nil, "Pending script review learned an edit")
        try require(state.approveVocabularyReview(old, enabled: true) == nil, "Pending script approved stale proposal")
        state.restorePreOutputTransformationText()
        try require(state.editableText == "Try SwiftUI today", "Restore lost pre-script text")
        try require(!state.canReviewVocabularyCorrection, "Restore reactivated learning")
        try require(state.requestVocabularyReview(enabled: true) == nil, "Automated restore was learned")

        state.finalizeResult(processedText: "Try swiftui today", preOutputTransformationText: "Try SwiftUI today")
        state.beginVocabularyLearning(sessionID: UUID(), enabled: true)
        state.acceptOutputTransformationReview()
        try require(!state.canReviewVocabularyCorrection, "Script acceptance reactivated learning")

        state.resetForNewSession()
        state.finalizeResult(processedText: "Try swiftui today")
        state.beginVocabularyLearning(sessionID: UUID(), enabled: true)
        state.editableText = "Try SwiftUI today"
        try require(state.requestVocabularyReview(enabled: true)?.canonical == "SwiftUI", "Next session lost learning")
        print("PASS  Script review and restoration cannot produce vocabulary mappings")
    }

    @MainActor
    private static func checkExclusiveRecognitionAdmission() throws {
        let state = AppState()
        for phase: AppState.Phase in [.preparing, .listening, .stopping, .finalizing, .monitoring] {
            state.phase = phase
            try require(state.reserveRecognitionAdmission() == nil, "admitted during active recognition")
        }
        guard let cleanup = state.reserveRecognitionAdmission(forCleanup: true) else {
            throw PresentationCheckFailure.failed("active operation could not retain cleanup admission")
        }
        state.phase = .failed
        try require(!state.canStartRecording, "failure presentation released native cleanup")
        try require(state.releaseRecognitionAdmission(cleanup), "drained cleanup could not release")
        state.phase = .monitoring
        try require(state.reserveRecognitionAdmission() == nil, "admitted during microphone test")
        state.phase = .idle
        guard let first = state.reserveRecognitionAdmission() else {
            throw PresentationCheckFailure.failed("idle owner could not reserve recognition")
        }
        try require(!state.canStartRecording, "recording enabled while another owner held admission")
        try require(state.reserveRecognitionAdmission() == nil, "admitted a concurrent operation")
        state.phase = .cancelled
        state.resetForNewSession()
        state.phase = .idle
        try require(!state.canStartRecording, "UI reset released live admission")
        try require(!state.releaseRecognitionAdmission(UUID()), "unrelated ID released recognition")
        try require(state.releaseRecognitionAdmission(first), "matching owner could not release")
        guard let second = state.reserveRecognitionAdmission() else {
            throw PresentationCheckFailure.failed("drained owner did not permit next operation")
        }
        try require(!state.releaseRecognitionAdmission(first), "stale completion released new owner")
        try require(state.releaseRecognitionAdmission(second), "second owner could not release")
        try require(state.canStartRecording, "recording was not restored after release")
    }

    @MainActor
    private static func checkAdmissionBeforeCaptureHandoff() throws {
        let state = AppState()
        var closeCount = 0
        var tokenAtClose: UUID?
        func closeIdleCapture() {
            closeCount += 1
            tokenAtClose = state.exclusiveRecognitionAdmission
        }
        for phase: AppState.Phase in [.preparing, .listening, .monitoring, .stopping, .finalizing] {
            state.phase = phase
            try require(
                state.reserveRecognitionAdmission(onAdmitted: closeIdleCapture) == nil,
                "active recognition admitted a capture handoff"
            )
        }
        try require(closeCount == 0, "rejected admission closed idle capture")
        state.phase = .idle
        guard let token = state.reserveRecognitionAdmission(onAdmitted: closeIdleCapture) else {
            throw PresentationCheckFailure.failed("idle capture handoff was not admitted")
        }
        try require(closeCount == 1, "admitted handoff did not synchronously close once")
        try require(tokenAtClose == token, "capture closed before exclusive admission was held")
        try require(!state.canStartRecording, "independent capture could start without exclusivity")
        try require(
            state.reserveRecognitionAdmission(onAdmitted: closeIdleCapture) == nil,
            "busy capture handoff admitted a second operation"
        )
        try require(closeCount == 1, "busy reservation closed capture again")
        try require(state.releaseRecognitionAdmission(token), "completed handoff could not release")
        guard let next = state.reserveRecognitionAdmission(onAdmitted: closeIdleCapture) else {
            throw PresentationCheckFailure.failed("next handoff rejected after drain")
        }
        try require(closeCount == 2 && tokenAtClose == next, "next handoff did not close under its own token")
        try require(!state.releaseRecognitionAdmission(token), "stale completion released next handoff")
        try require(state.releaseRecognitionAdmission(next), "next completed handoff could not release")
        print("PASS  Capture handoff follows successful exclusive recognition admission")
    }

    @MainActor
    private static func checkPrivateLocalImportResult() throws {
        let visible = AppState()
        visible.finalizeResult(processedText: "previous rewritten", preOutputTransformationText: "previous original")
        visible.restorePreOutputTransformationText()
        visible.phase = .idle
        visible.discardTranscriptContent()
        visible.editableText = "previous unrelated transcript"
        let previousDeliverySnapshot = visible.resultDeliverySnapshot
        guard let admission = visible.reserveRecognitionAdmission() else {
            throw PresentationCheckFailure.failed("could not reserve local import")
        }
        var outcomes: [LocalTranscriptionOutcome] = []
        let session = LocalFileTranscriptionSession(
            id: UUID(), admissionID: admission, completion: { outcomes.append($0) }
        )
        session.state.phase = .finalizing
        session.state.applyRecognitionUpdate(update(id: UUID(), sequence: 0, text: "private audio text"))
        try require(session.state.combinedTranscript == "private audio text", "private result was lost")
        try require(visible.combinedTranscript.isEmpty, "local text appeared in public state")
        try require(session.beginTermination(.completed("private audio text")), "termination was not started")
        try require(session.state.combinedTranscript.isEmpty, "private working transcript was retained")
        try require(outcomes.isEmpty, "completion escaped before drain")
        try require(!visible.canStartRecording, "termination released the recognition lease")
        try require(!session.beginTermination(.cancelled), "cancellation started another drain")
        session.completeAfterDrain(releasing: visible)
        session.completeAfterDrain(releasing: visible)
        try require(visible.canStartRecording, "drained lease did not release")
        try require(!session.beginTermination(.failed), "completed request restarted termination")
        try require(outcomes == [.cancelled], "cancelled private result escaped or completed twice")

        guard let nextAdmission = visible.reserveRecognitionAdmission() else {
            throw PresentationCheckFailure.failed("next local import was blocked after drain")
        }
        let next = LocalFileTranscriptionSession(
            id: UUID(), admissionID: nextAdmission, completion: { outcomes.append($0) }
        )
        try require(next.beginTermination(.completed("new private result")), "new completion was rejected")
        session.completeAfterDrain(releasing: visible)
        try require(!visible.canStartRecording, "stale result released the new admission")
        next.completeAfterDrain(releasing: visible)
        try require(outcomes == [.cancelled, .completed("new private result")], "new result was not delivered once")
        try require(visible.combinedTranscript.isEmpty, "successful local result leaked into public state")
        try require(visible.resultTextForHistory == "previous unrelated transcript", "private result reached history")
        try require(
            visible.resultDeliverySnapshot == previousDeliverySnapshot,
            "private completion changed the previous byte-exact delivery snapshot"
        )
        try require(visible.preOutputTransformationText == nil, "private result exposed script review")
        try require(!visible.canReviewVocabularyCorrection, "private result exposed a learning baseline")
        try require(visible.requestVocabularyReview(enabled: true) == nil, "private result proposed vocabulary")
    }

    @MainActor
    private static func checkLocalServiceAdmission() async throws {
        // Real private Unix socket and production service adapter, with a
        // controllable owner in place of native ASR. No real user socket or
        // audio file is touched.
        let directory = URL(fileURLWithPath: "/tmp/vp-service-\(UUID().uuidString.prefix(12))", isDirectory: true)
        let location = LocalTranscriptionSocketLocation(directory: directory)
        let fixture = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try Data([1]).write(to: fixture)
        defer { try? FileManager.default.removeItem(at: fixture) }
        let visible = AppState()
        var ownerID: UUID?
        var admission: UUID?
        var completion: LocalTranscriptionService.Completion?
        var starts = 0
        var cancellations = 0
        let service = try LocalTranscriptionService(
            location: location,
            canStart: { visible.canStartRecording },
            start: { id, _, finish in
                guard let token = visible.reserveRecognitionAdmission() else { return false }
                ownerID = id
                admission = token
                completion = finish
                starts += 1
                return true
            },
            cancel: { id in
                if ownerID == id { cancellations += 1 }
            }
        )
        defer { service.stop() }
        let token = try LocalTranscriptionSocketClient.credential(at: location)
        let first = UUID()
        let second = UUID()
        func exchange(_ command: LocalTranscriptionCommand, id: UUID) async throws -> LocalTranscriptionResponse {
            let request = LocalTranscriptionRequest(
                credential: token, command: command, requestID: id,
                filePath: command == .submit ? fixture.path : nil
            )
            return try await Task.detached {
                try LocalTranscriptionSocketClient.exchange(request, at: location)
            }.value
        }

        visible.phase = .listening
        let busy = try await exchange(.submit, id: first)
        try require(busy.status == .busy && starts == 0, "external request preempted dictation")
        visible.phase = .idle
        let accepted = try await exchange(.submit, id: first)
        try require(accepted.status == .accepted && starts == 1, "idle request not admitted")
        let wrongCancel = try await exchange(.cancel, id: second)
        try require(wrongCancel.status == .notFound && cancellations == 0, "wrong ID cancelled active owner")
        let cancel = try await exchange(.cancel, id: first)
        let repeatCancel = try await exchange(.cancel, id: first)
        try require(cancel.status == .cancelling && repeatCancel.status == .cancelling, "cancel lost pending state")
        try require(cancellations == 1, "native cancellation requested more than once")
        let stillBusy = try await exchange(.submit, id: second)
        try require(stillBusy.status == .busy && !visible.canStartRecording, "cancel released live admission")

        guard let firstAdmission = admission, let firstCompletion = completion else {
            throw PresentationCheckFailure.failed("fake owner lost active request")
        }
        try require(visible.releaseRecognitionAdmission(firstAdmission), "first drain did not release owner")
        firstCompletion(.completed("private late result"))
        let cancelled = try await exchange(.status, id: first)
        try require(cancelled.status == .cancelled && cancelled.text == nil, "cancelled text escaped over socket")

        let next = try await exchange(.submit, id: second)
        try require(next.status == .accepted && starts == 2, "next request was not admitted after drain")
        guard let secondAdmission = admission, let secondCompletion = completion else {
            throw PresentationCheckFailure.failed("fake owner lost second request")
        }
        service.stop()
        try require(cancellations == 2 && !visible.canStartRecording, "service stop released live owner")
        try require(visible.releaseRecognitionAdmission(secondAdmission), "stopped owner did not drain")
        secondCompletion(.completed("private stopped result"))
        try require(visible.combinedTranscript.isEmpty, "service result was published to UI")

        let deadline = Date().addingTimeInterval(4)
        while Date() < deadline {
            if !FileManager.default.fileExists(atPath: location.socket.path),
                !FileManager.default.fileExists(atPath: location.credential.path)
            {
                break
            }
            try await Task.sleep(for: .milliseconds(20))
        }
        try require(!FileManager.default.fileExists(atPath: location.socket.path), "service left its listener behind")
        try require(!FileManager.default.fileExists(atPath: location.credential.path), "service leaked credential")
        try FileManager.default.removeItem(at: directory)
    }

    @MainActor
    private static func checkDraftAndFinalLifetime() throws {
        let state = AppState()
        state.phase = .listening
        state.hasLiveDraftText = true
        state.recognitionUsesAudioChunks = true
        state.updatePendingFeedbackVoiceActivity(recordingDuration: 1, voiceActivityState: .speech)
        let first = chunk()
        state.applyRecognitionUpdate(update(id: first.id, sequence: 0, text: "Apple draft"))
        try require(pending(state), "Apple draft must not acknowledge pending final audio")
        state.queueRecognitionChunk(first)
        state.updatePendingFeedbackVoiceActivity(recordingDuration: 1.5, voiceActivityState: .speech)
        let activeDuration = state.activePendingFeedbackVoicedDuration
        state.applyRecognitionUpdate(update(id: first.id, sequence: 0, text: "Final text", kind: .segmentFinal))
        try require(
            state.activePendingFeedbackVoicedDuration == activeDuration, "An older final must not clear new speech")
        try require(state.frozenPendingFeedbackItemCount > 0, "Final text alone must not resolve a chunk")
        let second = chunk()
        state.queueRecognitionChunk(second)
        state.resolveRecognitionChunk(id: first.id, failed: false)
        try require(pending(state), "The last queued final chunk must keep the loader visible")
        state.phase = .stopping
        state.finishAudioCapture()
        try require(pending(state), "Stop must preserve queued final work")
        state.phase = .finalizing
        try require(pending(state), "Finalization must preserve queued final work")
        state.resolveRecognitionChunk(id: second.id, failed: false)
        try require(!pending(state), "The loader must clear after the last final outcome")
        state.finishRecognitionEngine()
        try require(state.pendingFeedbackItemExtent == 0, "Engine completion must clear all feedback")
        print("PASS  Draft, older finals, Stop, and finalization preserve the last pending chunk")
    }

    @MainActor
    private static func checkCallbackOrderingAndReset() throws {
        let state = AppState()
        state.phase = .listening
        state.recognitionUsesAudioChunks = true
        let completedEarly = chunk()
        state.resolveRecognitionChunk(id: completedEarly.id, failed: false)
        state.queueRecognitionChunk(completedEarly)
        try require(
            !pending(state) && !state.pendingRecognitionWork.hasWork, "Early completion must not leave phantom work")
        let failed = chunk()
        state.queueRecognitionChunk(failed)
        state.resolveRecognitionChunk(id: failed.id, failed: true)
        try require(!pending(state), "Failed final chunks must resolve their loader")
        state.updatePendingFeedbackVoiceActivity(recordingDuration: 2, voiceActivityState: .speech)
        state.finishAudioCapture()
        try require(pending(state), "The stopped live tail must stay pending until its final chunk is registered")
        let finalTail = chunk()
        state.queueRecognitionChunk(finalTail)
        try require(pending(state), "Stop handoff must preserve feedback")
        state.finishRecognitionEngine()
        try require(!pending(state), "Authoritative engine finish must remove stale bookkeeping")
        state.resetForNewSession()
        try require(!state.recognitionUsesAudioChunks && !pending(state), "A new session must reset presentation state")
        state.phase = .failed
        state.queueRecognitionChunk(chunk())
        try require(!pending(state), "Terminal phases must not show a pending loader")
        print("PASS  Callback races, failure, final-tail handoff, and session reset")
    }

    @MainActor
    private static func checkContinuousFinalAcknowledgement() throws {
        let state = AppState()
        state.phase = .listening
        state.updatePendingFeedbackVoiceActivity(recordingDuration: 0.5, voiceActivityState: .speech)
        let id = UUID()
        state.applyRecognitionUpdate(update(id: id, sequence: 0, text: "Interim"))
        try require(pending(state), "An interim Apple-only result is still awaiting finalization")
        state.applyRecognitionUpdate(update(id: id, sequence: 0, text: "Final", kind: .segmentFinal))
        try require(!pending(state), "A continuous recognizer's final must acknowledge its tail")
        print("PASS  Continuous Apple recognition acknowledges only final text")
    }

    @MainActor
    private static func checkPendingDraftTimeline() throws {
        let state = AppState()
        state.phase = .listening
        state.recognitionUsesAudioChunks = true
        let ids = (0..<4).map { _ in UUID() }

        func requireVisible(_ expected: String, drafts: [Bool]) throws {
            let presentation = state.transcriptPresentation
            try require(presentation.combinedText == expected, "The recording timeline changed unexpectedly")
            try require(
                presentation.runs.map(\.text).joined() == expected,
                "Full preview dropped or reordered text while final recognition was pending")
            try require(presentation.runs.map(\.isDraft) == drafts, "Draft styling moved to the wrong segment")
            try require(!presentation.multilineText.contains("\n"), "A chunk boundary inserted a newline")
        }

        state.applyRecognitionUpdate(update(id: ids[0], sequence: 0, text: "Начало записи"))
        state.applyRecognitionUpdate(update(id: ids[1], sequence: 1, text: "продолжение фразы"))
        try requireVisible("Начало записи продолжение фразы", drafts: [true, true])
        state.applyRecognitionUpdate(update(id: ids[2], sequence: 2, text: "следующие слова"))
        try requireVisible("Начало записи продолжение фразы следующие слова", drafts: [true, true, true])

        // Finals may arrive out of order while earlier drafts are still visible.
        state.applyRecognitionUpdate(update(id: ids[1], sequence: 1, text: "уточнённая фраза", kind: .segmentFinal))
        try requireVisible("Начало записи уточнённая фраза следующие слова", drafts: [true, false, true])
        try require(state.shouldDimPartialText, "An older final must not remove styling from pending drafts")
        state.applyRecognitionUpdate(update(id: ids[0], sequence: 0, text: "Начало записи.", kind: .segmentFinal))
        try requireVisible("Начало записи. уточнённая фраза следующие слова", drafts: [false, false, true])
        state.applyRecognitionUpdate(update(id: ids[3], sequence: 3, text: "следующие слова и конец"))
        try requireVisible(
            "Начало записи. уточнённая фраза следующие слова и конец", drafts: [false, false, true, true])

        // Explicit dictation line breaks remain intact in the full preview.
        state.applyRecognitionUpdate(update(id: ids[3], sequence: 3, text: "\nНовый абзац"))
        try require(
            state.transcriptPresentation.runs.map(\.text).joined() == state.combinedTranscript,
            "Full preview flattened an explicit line break")
        try require(state.combinedTranscript.hasSuffix("\nНовый абзац"), "An explicit dictation newline disappeared")
        print("PASS  Full preview retains multiple drafts, out-of-order finals, overlaps, and explicit newlines")
    }

    @MainActor
    private static func checkDraftStylingLifetime() throws {
        let state = AppState()
        state.phase = .listening
        let first = UUID()
        let second = UUID()
        state.applyRecognitionUpdates([
            update(id: first, sequence: 0, text: "Первый черновик"),
            update(id: second, sequence: 1, text: "Второй черновик"),
            update(id: first, sequence: 0, text: "Первый финал", kind: .segmentFinal),
        ])
        try require(
            state.transcriptPresentation.runs.map(\.shouldDim) == [false, true],
            "An older final changed live draft styling")
        state.applyRecognitionUpdate(update(id: second, sequence: 1, text: "Второй финал", kind: .segmentFinal))
        try require(!state.shouldDimPartialText, "Finalized text must not remain dimmed")
        state.applyRecognitionUpdate(update(id: UUID(), sequence: 2, text: "Новый черновик"))
        state.discardTranscriptContent()
        try require(
            !state.shouldDimPartialText && state.transcriptPresentation.runs.isEmpty, "Discard retained draft styling")
        state.resetForNewSession()
        state.applyRecognitionUpdate(
            RecognitionUpdate(
                segment: TranscriptSegmentUpdate(
                    segmentID: second, sequence: 0, stableText: "Apple Speech",
                    partialText: "", kind: .partial
                ), shouldDimPartialText: false
            )
        )
        try require(!state.transcriptPresentation.runs[0].shouldDim, "Standalone Speech inherited hybrid draft styling")
        print("PASS  Draft styling survives delayed finals and resets for standalone recognition")
    }

    @MainActor
    private static func checkScrollScheduling() async throws {
        let scroll = TranscriptScrollCoordinator(interval: .milliseconds(30))
        var events: [String] = []
        func waitForEvent(_ expected: String) async throws {
            let deadline = ContinuousClock.now.advanced(by: .seconds(2))
            while events.last != expected, ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(10))
            }
        }
        for index in 0..<12 {
            scroll.schedule { events.append("\(index)") }
            try await Task.sleep(for: .milliseconds(10))
        }
        try require(!events.isEmpty, "Continuous updates indefinitely postponed scrolling")
        try require(events.count < 12, "Rapid updates were not coalesced")
        try await waitForEvent("11")
        try require(events.last == "11", "The final pending scroll was lost")
        scroll.schedule { events.append("до") }
        scroll.schedule { events.append("да") }
        try await waitForEvent("да")
        try require(
            events.last == "да" && !events.contains("до"), "A same-length correction kept a stale scroll action")
        let count = events.count
        scroll.schedule { events.append("закрыто") }
        scroll.cancel()
        try await Task.sleep(for: .milliseconds(50))
        try require(events.count == count, "A closed preview executed a pending scroll")
        scroll.schedule { events.append("снова") }
        try await waitForEvent("снова")
        try require(events.last == "снова", "Reopening the preview did not resume scrolling")
        try require(
            events.count == count + 1 && !events.contains("закрыто"),
            "A cancelled scroll executed after reopening"
        )
        print("PASS  Continuous, same-length, cancelled, and resumed transcript scrolling")
    }

    @MainActor
    private static func checkLongTranscriptUpdates() throws {
        let state = AppState()
        state.phase = .listening
        state.recognitionUsesAudioChunks = true
        let old = UUID()
        state.applyRecognitionUpdate(
            update(
                id: old, sequence: 0, text: String(repeating: "Длинная запись.\n", count: 10_000), kind: .segmentFinal)
        )
        let live = UUID()
        for index in 0..<300 {
            state.applyRecognitionUpdate(
                update(id: live, sequence: 1, text: "Первый ряд\r\nВторой↵Последние слова \(index)")
            )
            try require(
                state.compactTranscriptText.hasSuffix("Последние слова \(index)"), "A rapid draft update disappeared")
            try require(state.compactTranscriptText.count <= 1_200, "Compact text must remain bounded")
            try require(!state.compactTranscriptText.contains(where: { $0.isNewline }), "Compact text must never wrap")
            try require(
                state.transcriptPresentation.multilineText.hasSuffix("Последние слова \(index)"),
                "Large panel tail is stale")
        }
        try require(state.combinedTranscript.count > 100_000, "Full transcript must retain the entire recording")
        state.finalizeResult()
        state.editableText += "\nПравка результата"
        try require(state.compactTranscriptText.hasSuffix("Правка результата"), "Result edits must update the viewport")
        print("PASS  300 Apple revisions after a 150,000-character multiline recording")
    }

    @MainActor
    private static func checkNativeSingleLineRendering() throws {
        let view = TranscriptTextViewportView(frame: NSRect(x: 0, y: 0, width: 300, height: 28))
        let reference = TranscriptTextViewportView(frame: view.frame)
        let prefix = String(repeating: "Старый текст. ", count: 1_000)
        for width: CGFloat in [170, 300, 540] {
            for fontSize: CGFloat in [14, 16, 19] {
                view.setFrameSize(NSSize(width: width, height: 32))
                reference.setFrameSize(view.frame.size)
                view.update(text: prefix + "\nКОНЕЦ 12345", fontSize: fontSize, reduceMotion: true)
                reference.update(
                    text: String(repeating: "Ж ", count: 200) + "КОНЕЦ 12345", fontSize: fontSize, reduceMotion: true)
                let actual = try render(view)
                try compareRightEdge(actual, render(reference))
                try saveSnapshot(actual, name: "compact-tail.png")
                view.update(text: prefix + "\u{2028}НОВЫЙ 67890", fontSize: fontSize, reduceMotion: true)
                reference.update(
                    text: String(repeating: "Ж ", count: 200) + "НОВЫЙ 67890", fontSize: fontSize, reduceMotion: true)
                try compareRightEdge(render(view), render(reference))
                try require(view.drawingOrigin < 0, "Overflow must follow the right edge")
            }
        }
        view.update(text: "Коротко", fontSize: 14)
        try require(view.drawingOrigin == 0, "A shorter correction must return to the leading edge immediately")
        print("PASS  Native glyph rendering follows updates, line separators, all font sizes, and resized bounds")
    }

    @MainActor
    private static func checkNativeWrappedRendering() throws {
        let view = TranscriptTextViewportView(frame: NSRect(x: 0, y: 0, width: 400, height: 90))
        let reference = TranscriptTextViewportView(frame: view.frame)
        let prefix = String(repeating: "Очень старый абзац\n", count: 1_000)
        for width: CGFloat in [220, 400, 600] {
            view.setFrameSize(NSSize(width: width, height: 90))
            reference.setFrameSize(view.frame.size)
            let tail = "Первый новый ряд\nВторой новый ряд\nПоследний ряд 67890"
            view.update(text: prefix + tail, fontSize: 19, maximumLines: 3)
            reference.update(text: tail, fontSize: 19, maximumLines: 3)
            let actual = try render(view)
            try saveSnapshot(actual, name: "large-tail.png")
            let expected = try render(reference)
            try require(
                actual.representation(using: .png, properties: [:])
                    == expected.representation(using: .png, properties: [:]),
                "Large panel must draw the last three lines, never the first three")
        }
        print("PASS  Native multiline panel draws the last three rows after wrapping and resizing")
    }

    @MainActor
    private static func checkAnimationCatchup() throws {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 300, height: 28), styleMask: [.borderless],
            backing: .buffered, defer: false)
        let view = TranscriptTextViewportView(frame: NSRect(x: 0, y: 0, width: 300, height: 28))
        window.contentView = view
        let base = String(repeating: "Текст ", count: 40)
        view.update(text: base, fontSize: 14)
        let previous = view.drawingOrigin
        view.update(text: base + "я", fontSize: 14)
        try require(view.drawingOrigin == previous, "A small append should begin its short animation")
        for index in 0..<20 {
            view.update(text: base + String(repeating: "я", count: index + 1), fontSize: 14)
        }
        RunLoop.main.run(until: Date().addingTimeInterval(0.13))
        _ = try render(view)
        let expected = min(0, view.bounds.width - view.intrinsicContentSize.width)
        try require(abs(view.drawingOrigin - expected) < 0.01, "Rapid updates must catch up within 130ms")
        view.update(text: base + " Совершенно новая длинная фраза", fontSize: 14)
        try require(
            view.drawingOrigin == min(0, view.bounds.width - view.intrinsicContentSize.width),
            "Large revisions must render immediately")
        view.update(text: base + " Совершенно новая длинная фраза я", fontSize: 14)
        view.update(text: base + " Совершенно новая длинная фраза я", fontSize: 14, reduceMotion: true)
        try require(
            view.drawingOrigin == min(0, view.bounds.width - view.intrinsicContentSize.width),
            "Reduced motion must cancel an in-progress animation")
        window.contentView = nil
        print("PASS  Rapid animation catch-up, immediate large revisions, and reduced motion")
    }
}
