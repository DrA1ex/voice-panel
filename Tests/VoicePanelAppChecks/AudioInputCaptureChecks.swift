import AVFoundation
import AudioToolbox
import Foundation

private func expect(_ condition: @autoclosure () -> Bool, _ message: String) {
    guard condition() else { fatalError(message) }
}

private final class InputFixture {
    let unit = AudioUnit(bitPattern: 1)!
    var events: [String] = []
    var failingEvent: String?
    let failure: OSStatus = -12345
    var inputEnabled = false
    var outputEnabled = true
    var selectedDevice: AudioDeviceID?
    var callback: AURenderCallbackStruct?
    var hardwareRate: Double = 48_000
    var hardwareChannels: UInt32 = 2
    var clientFormat: AudioStreamBasicDescription?
    var deliverDuringStart = false
    var expectClearedBuffer = false

    func event(_ name: String) -> OSStatus {
        events.append(name)
        return failingEvent == name ? failure : noErr
    }

    var api: AudioInputCaptureAPI {
        var api = AudioInputCaptureAPI()
        api.create = { unit in
            unit = self.unit
            return self.event("create")
        }
        api.setProperty = { unit, property, scope, bus, data, _ in
            expect(unit == self.unit, "Properties must target this capture's audio unit")
            let status = self.event("set:\(property):\(scope):\(bus)")
            guard status == noErr else { return status }
            switch property {
            case kAudioOutputUnitProperty_EnableIO:
                let enabled = data.load(as: UInt32.self) != 0
                if scope == kAudioUnitScope_Output && bus == 0 {
                    self.outputEnabled = enabled
                } else if scope == kAudioUnitScope_Input && bus == 1 {
                    self.inputEnabled = enabled
                } else {
                    fatalError("Unexpected I/O route")
                }
            case kAudioOutputUnitProperty_CurrentDevice:
                expect(!self.outputEnabled && self.inputEnabled, "Disable output before selecting any device")
                expect(scope == kAudioUnitScope_Global && bus == 0, "Select the AUHAL input device")
                self.selectedDevice = data.load(as: AudioDeviceID.self)
            case kAudioUnitProperty_StreamFormat:
                expect(scope == kAudioUnitScope_Output && bus == 1, "Never write a hardware or playback format")
                self.clientFormat = data.load(as: AudioStreamBasicDescription.self)
            case kAudioOutputUnitProperty_SetInputCallback:
                self.callback = data.load(as: AURenderCallbackStruct.self)
            default:
                fatalError("Unexpected property write: \(property)")
            }
            return noErr
        }
        api.getProperty = { _, property, scope, bus, data, size in
            let status = self.event("get:\(property):\(scope):\(bus)")
            guard status == noErr else { return status }
            switch property {
            case kAudioUnitProperty_StreamFormat:
                expect(self.selectedDevice != nil, "Read the chosen microphone's format after selection")
                expect(scope == kAudioUnitScope_Input && bus == 1, "Only inspect the input hardware format")
                var format = AudioStreamBasicDescription()
                format.mSampleRate = self.hardwareRate
                format.mChannelsPerFrame = self.hardwareChannels
                data.storeBytes(of: format, as: AudioStreamBasicDescription.self)
                size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
            case kAudioUnitProperty_MaximumFramesPerSlice:
                data.storeBytes(of: UInt32(4096), as: UInt32.self)
                size = UInt32(MemoryLayout<UInt32>.size)
            default:
                fatalError("Unexpected property read: \(property)")
            }
            return noErr
        }
        api.initialize = { _ in
            expect(!self.outputEnabled && self.inputEnabled, "Initialization must never open playback")
            return self.event("initialize")
        }
        api.start = { _ in
            if self.deliverDuringStart {
                expect(self.deliver(frames: 32, hostTime: 123) == noErr, "Render during native startup")
            }
            return self.event("start")
        }
        api.stop = { _ in self.event("stop") }
        api.uninitialize = { _ in self.event("uninitialize") }
        api.dispose = { _ in self.event("dispose") }
        api.render = { _, _, _, bus, frames, buffers in
            expect(bus == 1, "Render only microphone input")
            let status = self.event("render")
            guard status == noErr else { return status }
            for buffer in UnsafeMutableAudioBufferListPointer(buffers) {
                expect(buffer.mDataByteSize == frames * 4, "Restore buffer byte counts for each render")
                let samples = buffer.mData!.assumingMemoryBound(to: Float.self)
                if self.expectClearedBuffer {
                    expect((0..<Int(frames)).allSatisfy { samples[$0] == 0 }, "Recycled PCM must be cleared")
                }
                for index in 0..<Int(frames) { samples[index] = Float(index) / Float(frames) }
            }
            return noErr
        }
        return api
    }

    func deliver(frames: UInt32, hostTime: UInt64? = nil) -> OSStatus {
        guard let callback else { fatalError("The input callback was not installed") }
        var flags = AudioUnitRenderActionFlags()
        var timestamp = AudioTimeStamp()
        if let hostTime {
            timestamp.mFlags = .hostTimeValid
            timestamp.mHostTime = hostTime
        }
        return callback.inputProc!(callback.inputProcRefCon!, &flags, &timestamp, 1, frames, nil)
    }
}

@main
private enum AudioInputCaptureChecks {
    static func main() throws {
        try checkInputIsolationAndNativeFormats()
        try checkRenderingAndBufferReuse()
        try checkHardwareTimestampAndWarmTransition()
        try checkRecycledPCMIsCleared()
        try checkStartupDeliveryGate()
        try checkSlowProcessingDoesNotBlockHardware()
        try checkEveryStartupFailureCleansUp()
        try checkInvalidFormatsAndRestart()
        print("Input-only audio capture behavioral checks passed.")
    }

    private static func checkInputIsolationAndNativeFormats() throws {
        for rate in [16_000.0, 44_100, 48_000, 96_000] {
            let fixture = InputFixture()
            fixture.hardwareRate = rate
            let capture = AudioInputCapture(api: fixture.api) { _, _ in }
            try capture.start(deviceID: 42)
            expect(fixture.selectedDevice == 42, "Capture must use the explicitly resolved microphone")
            expect(!fixture.outputEnabled, "Playback must stay disabled throughout recording")
            expect(fixture.clientFormat?.mSampleRate == rate, "Use the microphone rate independently of playback")
            expect(fixture.clientFormat?.mChannelsPerFrame == 2, "Preserve input channel count")
            expect(
                fixture.clientFormat?.mFormatFlags == kAudioFormatFlagsNativeFloatPacked
                    | kAudioFormatFlagIsNonInterleaved,
                "Recognition requires noninterleaved native Float32 PCM")
            capture.stop()
            expect(
                Array(fixture.events.suffix(3)) == ["stop", "uninitialize", "dispose"], "Stop hardware before disposal")
            let count = fixture.events.count
            capture.stop()
            expect(fixture.events.count == count, "Stopping twice must be harmless")
        }
    }

    private static func checkRenderingAndBufferReuse() throws {
        let fixture = InputFixture()
        var received: [UInt32] = []
        let capture = AudioInputCapture(api: fixture.api) { buffer, _ in
            received.append(buffer.frameLength)
            expect(buffer.floatChannelData![0][1] > 0, "Deliver the microphone samples to recognition")
        }
        try capture.start(deviceID: 7)
        for frames: UInt32 in [1024, 256, 4096, 512] {
            expect(fixture.deliver(frames: frames) == noErr, "Valid input buffers must render")
        }
        expect(
            fixture.deliver(frames: 4097) == kAudioUnitErr_TooManyFramesToProcess, "Reject oversized callbacks safely")
        fixture.failingEvent = "render"
        expect(fixture.deliver(frames: 512) == fixture.failure, "Surface render failures to Core Audio")
        capture.stop()
        expect(received == [1024, 256, 4096, 512], "Drain accepted buffers in order and never forward failed renders")
    }

    private static func checkHardwareTimestampAndWarmTransition() throws {
        let fixture = InputFixture()
        var received: [UInt64?] = []
        let capture = AudioInputCapture(api: fixture.api) { _, hostTime in
            received.append(hostTime)
        }
        try capture.start(deviceID: 42)
        expect(capture.isRunning, "Successful input stays running")
        expect(fixture.deliver(frames: 32, hostTime: 101) == noErr, "Render timestamped audio")
        capture.withDrainedBuffers {
            expect(received == [101], "A warm transition drains previously queued samples")
        }
        expect(!fixture.events.contains("stop"), "Warm transition must not stop hardware")
        expect(fixture.deliver(frames: 32) == noErr, "Render with absent host timestamp")
        expect(fixture.deliver(frames: 32, hostTime: 202) == noErr, "Render subsequent timestamped audio")
        capture.stop()
        expect(!capture.isRunning, "Stop clears running state")
        expect(received == [101, nil, 202], "Preserve exact hardware timestamps and invalidity through queue drain")
    }

    private static func checkRecycledPCMIsCleared() throws {
        let fixture = InputFixture()
        let capture = AudioInputCapture(api: fixture.api) { _, _ in }
        try capture.start(deviceID: 42)
        expect(fixture.deliver(frames: 4096) == noErr, "Fill a full PCM slot")
        capture.withDrainedBuffers {}
        fixture.expectClearedBuffer = true
        expect(fixture.deliver(frames: 32) == noErr, "Reuse the cleared slot for a short render")
        capture.withDrainedBuffers {}
        expect(fixture.deliver(frames: 4096) == noErr, "No prior samples may remain past the short render")
        capture.stop()
    }

    private static func checkStartupDeliveryGate() throws {
        let fixture = InputFixture()
        fixture.deliverDuringStart = true
        var received: [UInt64?] = []
        let capture = AudioInputCapture(api: fixture.api) { _, hostTime in
            received.append(hostTime)
        }
        fixture.failingEvent = "start"
        do {
            try capture.start(deviceID: 42)
            fatalError("Failed startup must throw")
        } catch AudioInputCaptureError.coreAudio(_, let status) {
            expect(status == fixture.failure, "Preserve native startup failure")
        }
        expect(received.isEmpty, "Failed startup must never publish staged PCM")
        fixture.failingEvent = nil
        try capture.start(deviceID: 42)
        capture.stop()
        expect(received == [123], "Successful startup must drain its opening PCM")
    }

    private static func checkEveryStartupFailureCleansUp() throws {
        let baseline = InputFixture()
        let capture = AudioInputCapture(api: baseline.api) { _, _ in }
        try capture.start(deviceID: 42)
        let startup = baseline.events
        capture.stop()

        for failure in startup {
            let fixture = InputFixture()
            fixture.failingEvent = failure
            let capture = AudioInputCapture(api: fixture.api) { _, _ in fatalError("Failed startup delivered audio") }
            do {
                try capture.start(deviceID: 42)
                fatalError("Startup should fail at \(failure)")
            } catch AudioInputCaptureError.coreAudio(_, let status) {
                expect(status == fixture.failure, "Preserve the original Core Audio error")
            }
            expect(fixture.events.last == "dispose", "Release even partially configured units after \(failure)")
            if failure == "start" {
                expect(
                    Array(fixture.events.suffix(3)) == ["stop", "uninitialize", "dispose"],
                    "A failed start must also stop possibly activated hardware")
            }
            let count = fixture.events.count
            capture.stop()
            expect(fixture.events.count == count, "Failed startup must not leave a live unit")
        }
    }

    private static func checkSlowProcessingDoesNotBlockHardware() throws {
        let fixture = InputFixture()
        let processingStarted = DispatchSemaphore(value: 0)
        let releaseProcessing = DispatchSemaphore(value: 0)
        var count = 0
        let capture = AudioInputCapture(api: fixture.api) { _, _ in
            expect(!Thread.isMainThread, "Process microphone audio on a worker")
            if count == 0 {
                processingStarted.signal()
                releaseProcessing.wait()
            }
            count += 1
        }
        try capture.start(deviceID: 42)
        expect(fixture.deliver(frames: 1024) == noErr, "Hardware delivery must return before recognition finishes")
        expect(processingStarted.wait(timeout: .now() + 2) == .success, "The worker must begin processing")
        for _ in 0..<31 {
            expect(fixture.deliver(frames: 1024) == noErr, "Queue microphone buffers while recognition is busy")
        }
        expect(
            fixture.deliver(frames: 1024) == kAudioUnitErr_CannotDoInCurrentContext,
            "A stalled recognizer must not cause unbounded allocations on the hardware thread")
        releaseProcessing.signal()
        capture.stop()
        expect(count == 32, "Stop must finish every accepted buffer before returning")
    }

    private static func checkInvalidFormatsAndRestart() throws {
        for (rate, channels): (Double, UInt32) in [(0, 1), (48_000, 0)] {
            let fixture = InputFixture()
            fixture.hardwareRate = rate
            fixture.hardwareChannels = channels
            let capture = AudioInputCapture(api: fixture.api) { _, _ in }
            do {
                try capture.start(deviceID: 42)
                fatalError("An unavailable microphone format must fail")
            } catch AudioInputCaptureError.unsupportedFormat {}
            expect(!fixture.events.contains("start"), "Invalid formats must not start hardware")
            expect(fixture.events.last == "dispose", "Invalid formats must release their unit")
        }

        let fixture = InputFixture()
        let capture = AudioInputCapture(api: fixture.api) { _, _ in }
        try capture.start(deviceID: 42)
        let restartIndex = fixture.events.count
        try capture.start(deviceID: 77)
        expect(
            Array(fixture.events[restartIndex...].prefix(4)) == ["stop", "uninitialize", "dispose", "create"],
            "Device handoff must close the previous microphone first")
        expect(fixture.selectedDevice == 77 && !fixture.outputEnabled, "Handoff must preserve input-only routing")
        capture.stop()
    }
}
