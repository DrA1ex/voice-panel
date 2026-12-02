import AVFoundation
import AudioToolbox
import Darwin

enum AudioInputCaptureError: LocalizedError {
    case coreAudio(operation: String, status: OSStatus)
    case unsupportedFormat

    var errorDescription: String? {
        switch self {
        case .coreAudio(let operation, let status):
            return "Microphone capture could not \(operation) (Core Audio error \(status))."
        case .unsupportedFormat:
            return "The selected microphone format is not supported by VoicePanel."
        }
    }
}

/// The Core Audio boundary is injectable so capture lifecycle and routing can
/// be checked without opening a microphone or disturbing the user's playback.
struct AudioInputCaptureAPI {
    var create: (inout AudioUnit?) -> OSStatus = { unit in
        var description = AudioComponentDescription(
            componentType: kAudioUnitType_Output,
            componentSubType: kAudioUnitSubType_HALOutput,
            componentManufacturer: kAudioUnitManufacturer_Apple,
            componentFlags: 0,
            componentFlagsMask: 0
        )
        guard let component = AudioComponentFindNext(nil, &description) else {
            return kAudio_ParamError
        }
        return AudioComponentInstanceNew(component, &unit)
    }
    var setProperty:
        (AudioUnit, AudioUnitPropertyID, AudioUnitScope, AudioUnitElement, UnsafeRawPointer, UInt32) -> OSStatus =
            { AudioUnitSetProperty($0, $1, $2, $3, $4, $5) }
    var getProperty:
        (AudioUnit, AudioUnitPropertyID, AudioUnitScope, AudioUnitElement, UnsafeMutableRawPointer, inout UInt32) ->
            OSStatus =
            { AudioUnitGetProperty($0, $1, $2, $3, $4, &$5) }
    var initialize: (AudioUnit) -> OSStatus = { AudioUnitInitialize($0) }
    var start: (AudioUnit) -> OSStatus = { AudioOutputUnitStart($0) }
    var stop: (AudioUnit) -> OSStatus = { AudioOutputUnitStop($0) }
    var uninitialize: (AudioUnit) -> OSStatus = { AudioUnitUninitialize($0) }
    var dispose: (AudioUnit) -> OSStatus = { AudioComponentInstanceDispose($0) }
    var render:
        (
            AudioUnit, UnsafeMutablePointer<AudioUnitRenderActionFlags>, UnsafePointer<AudioTimeStamp>, UInt32,
            UInt32, UnsafeMutablePointer<AudioBufferList>
        ) -> OSStatus = { AudioUnitRender($0, $1, $2, $3, $4, $5) }
}

/// A standalone, input-only AUHAL. AVAudioEngine can involve the default output
/// even with only an input tap, coupling microphone startup to Bluetooth playback.
/// Disable hardware output before selecting the microphone or initializing I/O.
final class AudioInputCapture {
    private let api: AudioInputCaptureAPI
    private var unit: AudioUnit?
    private let processingQueue = DispatchQueue(label: "VoicePanel.audio.input", qos: .userInitiated)
    private let processingQueueKey = DispatchSpecificKey<Bool>()
    private let buffersLock = NSLock()
    private var availableBuffers: [AVAudioPCMBuffer] = []
    private var initialized = false
    private var started = false
    // Accessed only on processingQueue; failed start cannot publish PCM.
    private var deliveryEnabled = false
    private let onBuffer: (AVAudioPCMBuffer, UInt64?) -> Void

    var isRunning: Bool { started }

    init(
        api: AudioInputCaptureAPI = .init(),
        onBuffer: @escaping (AVAudioPCMBuffer, UInt64?) -> Void
    ) {
        self.api = api
        self.onBuffer = onBuffer
        processingQueue.setSpecific(key: processingQueueKey, value: true)
    }

    deinit {
        stop()
    }

    func start(deviceID: AudioDeviceID) throws {
        stop()
        do {
            try check(api.create(&unit), operation: "create the input audio unit")
            guard let unit else { throw AudioInputCaptureError.unsupportedFormat }

            var disabled: UInt32 = 0
            try set(kAudioOutputUnitProperty_EnableIO, scope: kAudioUnitScope_Output, bus: 0, value: &disabled)
            var enabled: UInt32 = 1
            try set(kAudioOutputUnitProperty_EnableIO, scope: kAudioUnitScope_Input, bus: 1, value: &enabled)
            var selectedDeviceID = deviceID
            try set(
                kAudioOutputUnitProperty_CurrentDevice, scope: kAudioUnitScope_Global, bus: 0, value: &selectedDeviceID
            )

            var hardwareFormat = AudioStreamBasicDescription()
            try get(kAudioUnitProperty_StreamFormat, scope: kAudioUnitScope_Input, bus: 1, value: &hardwareFormat)
            guard hardwareFormat.mSampleRate > 0, hardwareFormat.mChannelsPerFrame > 0,
                let format = AVAudioFormat(
                    commonFormat: .pcmFormatFloat32,
                    sampleRate: hardwareFormat.mSampleRate,
                    channels: hardwareFormat.mChannelsPerFrame,
                    interleaved: false
                )
            else { throw AudioInputCaptureError.unsupportedFormat }

            // Only the client format changes. Never change a hardware sample rate
            // or consult the output route; recognition resamples independently.
            var clientFormat = format.streamDescription.pointee
            try set(kAudioUnitProperty_StreamFormat, scope: kAudioUnitScope_Output, bus: 1, value: &clientFormat)

            var callback = AURenderCallbackStruct(
                inputProc: { context, flags, timestamp, bus, frames, _ in
                    let capture = Unmanaged<AudioInputCapture>.fromOpaque(context).takeUnretainedValue()
                    return capture.receive(flags: flags, timestamp: timestamp, bus: bus, frames: frames)
                },
                inputProcRefCon: Unmanaged.passUnretained(self).toOpaque()
            )
            try set(kAudioOutputUnitProperty_SetInputCallback, scope: kAudioUnitScope_Global, bus: 0, value: &callback)
            try check(api.initialize(unit), operation: "initialize the microphone")
            initialized = true

            var maximumFrames: UInt32 = 0
            try get(
                kAudioUnitProperty_MaximumFramesPerSlice, scope: kAudioUnitScope_Global, bus: 0, value: &maximumFrames)
            guard maximumFrames > 0 else { throw AudioInputCaptureError.unsupportedFormat }
            for _ in 0..<32 {
                guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: maximumFrames) else {
                    throw AudioInputCaptureError.unsupportedFormat
                }
                availableBuffers.append(buffer)
            }

            started = true
            let status = processingQueue.sync {
                let status = api.start(unit)
                deliveryEnabled = status == noErr
                return status
            }
            try check(status, operation: "start the microphone")
        } catch {
            stop()
            throw error
        }
    }

    /// Stop hardware, then finish accepted audio before releasing the callback
    /// context and preallocated PCM storage. Called off the processing queue.
    func stop() {
        guard let unit else { return }
        if started { _ = api.stop(unit) }
        // A pending delivery can own the final reference during deinit. There
        // can be no later deliveries in that case, so avoid syncing to ourselves.
        if DispatchQueue.getSpecific(key: processingQueueKey) != true {
            processingQueue.sync { deliveryEnabled = false }
        } else {
            deliveryEnabled = false
        }
        if initialized { _ = api.uninitialize(unit) }
        _ = api.dispose(unit)
        self.unit = nil
        availableBuffers.removeAll()
        initialized = false
        started = false
    }

    /// Serialize a capture lifecycle transition after previously queued PCM
    /// without stopping the device. Call only off the processing queue.
    func withDrainedBuffers<Result>(_ body: () -> Result) -> Result {
        processingQueue.sync(execute: body)
    }

    private func receive(
        flags: UnsafeMutablePointer<AudioUnitRenderActionFlags>,
        timestamp: UnsafePointer<AudioTimeStamp>,
        bus: UInt32,
        frames: UInt32
    ) -> OSStatus {
        guard let unit else { return kAudioUnitErr_Uninitialized }
        buffersLock.lock()
        let available = availableBuffers.popLast()
        buffersLock.unlock()
        guard let buffer = available else {
            return kAudioUnitErr_CannotDoInCurrentContext
        }
        guard frames <= buffer.frameCapacity else {
            recycle(buffer)
            return kAudioUnitErr_TooManyFramesToProcess
        }
        // Reset frameLength on every callback: it also restores each buffer's
        // byte count after a preceding render with a different frame count.
        buffer.frameLength = frames
        let status = api.render(unit, flags, timestamp, bus, frames, buffer.mutableAudioBufferList)
        guard status == noErr else {
            recycle(buffer)
            return status
        }
        // VAD, recognition, and their allocations must never run on the device
        // I/O thread. The fixed pool also bounds memory if processing falls behind.
        // Copy the hardware timestamp before returning from the I/O callback.
        // Never substitute worker delivery time for an invalid host timestamp.
        let hostTime = timestamp.pointee.mFlags.contains(.hostTimeValid) ? timestamp.pointee.mHostTime : nil
        processingQueue.async { [self] in
            defer { recycle(buffer) }
            guard deliveryEnabled else { return }
            onBuffer(buffer, hostTime)
        }
        return noErr
    }

    private func recycle(_ buffer: AVAudioPCMBuffer) {
        // A retained microphone must not leave idle PCM in recycled pool slots.
        // Clear the entire allocation, even after a short or failed render.
        buffer.frameLength = buffer.frameCapacity
        for audioBuffer in UnsafeMutableAudioBufferListPointer(buffer.mutableAudioBufferList) {
            if let data = audioBuffer.mData {
                memset(data, 0, Int(audioBuffer.mDataByteSize))
            }
        }
        buffersLock.lock()
        availableBuffers.append(buffer)
        buffersLock.unlock()
    }

    private func set<Value>(
        _ property: AudioUnitPropertyID, scope: AudioUnitScope, bus: AudioUnitElement, value: inout Value
    ) throws {
        guard let unit else { throw AudioInputCaptureError.unsupportedFormat }
        let status = withUnsafePointer(to: &value) {
            api.setProperty(unit, property, scope, bus, $0, UInt32(MemoryLayout<Value>.size))
        }
        try check(status, operation: "configure input property \(property)")
    }

    private func get<Value>(
        _ property: AudioUnitPropertyID, scope: AudioUnitScope, bus: AudioUnitElement, value: inout Value
    ) throws {
        guard let unit else { throw AudioInputCaptureError.unsupportedFormat }
        var size = UInt32(MemoryLayout<Value>.size)
        let status = withUnsafeMutablePointer(to: &value) {
            api.getProperty(unit, property, scope, bus, $0, &size)
        }
        try check(status, operation: "read input property \(property)")
    }

    private func check(_ status: OSStatus, operation: String) throws {
        guard status == noErr else {
            throw AudioInputCaptureError.coreAudio(operation: operation, status: status)
        }
    }
}
