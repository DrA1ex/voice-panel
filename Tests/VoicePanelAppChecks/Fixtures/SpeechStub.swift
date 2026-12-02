import AVFoundation
import Foundation

public enum SFSpeechRecognizerAuthorizationStatus { case notDetermined, authorized }

public final class SFSpeechAudioBufferRecognitionRequest {
    public var shouldReportPartialResults = false
    public var taskHint: SFSpeechRecognitionTaskHint = .dictation
    public var contextualStrings: [String] = []
    public var addsPunctuation = false
    public var requiresOnDeviceRecognition = false
    public private(set) var ended = false
    public private(set) var appendedBuffers = 0
    public init() {}
    public private(set) var lastAppendedBuffer: AVAudioPCMBuffer?
    public func append(_ buffer: AVAudioPCMBuffer) {
        appendedBuffers += 1
        lastAppendedBuffer = buffer
    }
    public func endAudio() { ended = true }
}

public enum SFSpeechRecognitionTaskHint { case dictation }

public enum SFSpeechRecognitionTaskState { case running, canceling, completed }

public final class SFSpeechRecognitionTask {
    private let lock = NSLock()
    private var currentState = SFSpeechRecognitionTaskState.running
    private var holdsCompletion = false
    public var state: SFSpeechRecognitionTaskState {
        lock.lock()
        defer { lock.unlock() }
        return currentState
    }
    public func holdCompletion() {
        lock.lock()
        holdsCompletion = true
        lock.unlock()
    }
    public func complete() {
        lock.lock()
        currentState = .completed
        lock.unlock()
    }
    public func cancel() {
        lock.lock()
        if currentState != .completed {
            currentState = holdsCompletion ? .canceling : .completed
        }
        lock.unlock()
    }
}

public struct SFTranscription {
    public let formattedString: String
    public let segments: [SFTranscriptionSegment]
}

public struct SFTranscriptionSegment {
    public let substringRange: NSRange
    public let timestamp: TimeInterval
    public let duration: TimeInterval
}

/// Apple attaches metadata when it closes an utterance after a pause.
public final class SFSpeechRecognitionMetadata {}

public struct SFSpeechRecognitionResult {
    public let bestTranscription: SFTranscription
    public let isFinal: Bool
    public let speechRecognitionMetadata: SFSpeechRecognitionMetadata?
    public init(
        text: String, isFinal: Bool, segments: [SFTranscriptionSegment] = [], closesUtterance: Bool = false
    ) {
        bestTranscription = SFTranscription(formattedString: text, segments: segments)
        self.isFinal = isFinal
        speechRecognitionMetadata = closesUtterance ? SFSpeechRecognitionMetadata() : nil
    }
}

public enum SpeechStub {
    public static var requests: [SFSpeechAudioBufferRecognitionRequest] = []
    public static var tasks: [SFSpeechRecognitionTask] = []
    public static var callbacks: [(SFSpeechRecognitionResult?, Error?) -> Void] = []
    public static func reset() {
        requests = []
        tasks = []
        callbacks = []
    }
    public static func emit(_ index: Int, text: String, final: Bool = false, closesUtterance: Bool = false) {
        if final { tasks[index].complete() }
        callbacks[index](SFSpeechRecognitionResult(text: text, isFinal: final, closesUtterance: closesUtterance), nil)
    }
    public static func fail(_ index: Int) {
        tasks[index].complete()
        callbacks[index](nil, NSError(domain: "SpeechStub", code: 1))
    }
    public static func emitTimed(
        _ index: Int, words: [(String, TimeInterval, TimeInterval)], final: Bool = false,
        closesUtterance: Bool = false
    ) {
        let text = words.map { $0.0 }.joined(separator: " ")
        var offset = 0
        let segments = words.map { word, timestamp, duration in
            let length = (word as NSString).length
            let segment = SFTranscriptionSegment(
                substringRange: NSRange(location: offset, length: length), timestamp: timestamp, duration: duration)
            offset += length + 1
            return segment
        }
        if final { tasks[index].complete() }
        callbacks[index](
            SFSpeechRecognitionResult(
                text: text, isFinal: final, segments: segments, closesUtterance: closesUtterance), nil)
    }
}

public final class SFSpeechRecognizer {
    public var isAvailable = true
    public var supportsOnDeviceRecognition = true
    public init?(locale: Locale) {}
    public static func authorizationStatus() -> SFSpeechRecognizerAuthorizationStatus { .authorized }
    public static func requestAuthorization(_ callback: (SFSpeechRecognizerAuthorizationStatus) -> Void) {
        callback(.authorized)
    }
    public func recognitionTask(
        with request: SFSpeechAudioBufferRecognitionRequest,
        resultHandler: @escaping (SFSpeechRecognitionResult?, Error?) -> Void
    ) -> SFSpeechRecognitionTask {
        SpeechStub.requests.append(request)
        SpeechStub.callbacks.append(resultHandler)
        let task = SFSpeechRecognitionTask()
        SpeechStub.tasks.append(task)
        return task
    }
}
