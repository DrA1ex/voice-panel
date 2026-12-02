import CoreAudio
import Foundation
import VoicePanelCore

struct AudioInputDevice: Identifiable, Hashable, Sendable {
    let id: AudioDeviceID
    let name: String
}

struct AudioInputDeviceSnapshot: Sendable {
    let devices: [AudioInputDevice]
    let defaultDeviceID: AudioDeviceID?

    var availableDeviceIDs: Set<UInt32> {
        Set(devices.map { UInt32($0.id) })
    }
}

enum AudioInputDeviceChangeEvent: Equatable, Sendable {
    case defaultInputChanged(AudioDeviceID?)
    case defaultOutputChanged
    case deviceListChanged
}

extension Notification.Name {
    static let voicePanelAudioInputDevicesDidChange = Notification.Name(
        "VoicePanelAudioInputDevicesDidChange"
    )
}

enum AudioInputDeviceManager {
    static func inputDevices() -> [AudioInputDevice] {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )

        var dataSize: UInt32 = 0
        guard
            AudioObjectGetPropertyDataSize(
                AudioObjectID(kAudioObjectSystemObject),
                &address,
                0,
                nil,
                &dataSize
            ) == noErr
        else {
            return []
        }

        let deviceCount = Int(dataSize) / MemoryLayout<AudioDeviceID>.size
        var deviceIDs = Array(repeating: AudioDeviceID(0), count: deviceCount)
        guard
            AudioObjectGetPropertyData(
                AudioObjectID(kAudioObjectSystemObject),
                &address,
                0,
                nil,
                &dataSize,
                &deviceIDs
            ) == noErr
        else {
            return []
        }

        return deviceIDs.compactMap { deviceID in
            guard inputChannelCount(for: deviceID) > 0 else { return nil }
            return AudioInputDevice(id: deviceID, name: deviceName(for: deviceID) ?? "Input \(deviceID)")
        }
        .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    static func defaultInputDeviceID() -> AudioDeviceID? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultInputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var deviceID = AudioDeviceID(0)
        var dataSize = UInt32(MemoryLayout<AudioDeviceID>.size)

        let status = AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &address,
            0,
            nil,
            &dataSize,
            &deviceID
        )
        return status == noErr && deviceID != 0 ? deviceID : nil
    }

    static func defaultOutputDeviceID() -> AudioDeviceID? {
        readUInt32(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyDefaultOutputDevice)
            .flatMap { $0 == 0 ? nil : $0 }
    }

    static func isBluetooth(_ device: AudioDeviceID) -> Bool {
        let transport = readUInt32(device, kAudioDevicePropertyTransportType)
        return transport == kAudioDeviceTransportTypeBluetooth || transport == kAudioDeviceTransportTypeBluetoothLE
    }

    static func voiceProcessingRoute(input: AudioDeviceID) -> AudioInputProcessingPolicy.Route {
        let output = defaultOutputDeviceID()
        return .init(input: input, output: output, bluetoothOutput: output.map(isBluetooth) ?? false)
    }

    private static func readUInt32(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector) -> UInt32? {
        var address = AudioObjectPropertyAddress(
            mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var value: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        let status = AudioObjectGetPropertyData(object, &address, 0, nil, &size, &value)
        return status == noErr && size == UInt32(MemoryLayout<UInt32>.size) ? value : nil
    }

    static func snapshot() -> AudioInputDeviceSnapshot {
        let devices = inputDevices()
        let systemDefault = defaultInputDeviceID()
        guard let systemDefault, isBluetooth(systemDefault) else {
            return AudioInputDeviceSnapshot(devices: devices, defaultDeviceID: systemDefault)
        }
        let transports = devices.map { (id: $0.id, kind: readUInt32($0.id, kAudioDevicePropertyTransportType)) }
        let builtIn = transports.filter { $0.kind == kAudioDeviceTransportTypeBuiltIn }.map(\.id)
        let otherHardware = transports.filter {
            $0.kind == kAudioDeviceTransportTypeUSB
                || $0.kind == kAudioDeviceTransportTypeThunderbolt
                || $0.kind == kAudioDeviceTransportTypePCI
        }.map(\.id)
        return AudioInputDeviceSnapshot(
            devices: devices,
            defaultDeviceID: AudioInputRecoveryPolicy.automaticDefault(
                systemDefault: systemDefault, bluetoothIDs: [systemDefault],
                builtInIDs: builtIn, otherHardwareIDs: otherHardware)
        )
    }

    static func isInputDeviceAvailable(_ deviceID: AudioDeviceID) -> Bool {
        inputDevices().contains(where: { $0.id == deviceID })
    }

    static func resolveInputDeviceID(_ requestedDeviceID: AudioDeviceID) throws -> AudioDeviceID {
        if requestedDeviceID != 0 {
            guard isInputDeviceAvailable(requestedDeviceID) else {
                throw AudioCaptureError.inputDeviceUnavailable(requestedDeviceID)
            }
            return requestedDeviceID
        }
        let snapshot = snapshot()
        guard let defaultDeviceID = snapshot.defaultDeviceID,
            snapshot.availableDeviceIDs.contains(defaultDeviceID)
        else {
            throw AudioCaptureError.noDefaultInputDevice
        }
        return defaultDeviceID
    }

    private static func deviceName(for deviceID: AudioDeviceID) -> String? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioObjectPropertyName,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var name: CFString = "" as CFString
        var dataSize = UInt32(MemoryLayout<CFString>.size)
        let status = withUnsafeMutablePointer(to: &name) { pointer in
            AudioObjectGetPropertyData(
                deviceID,
                &address,
                0,
                nil,
                &dataSize,
                pointer
            )
        }
        return status == noErr ? name as String : nil
    }

    private static func inputChannelCount(for deviceID: AudioDeviceID) -> UInt32 {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreamConfiguration,
            mScope: kAudioDevicePropertyScopeInput,
            mElement: kAudioObjectPropertyElementMain
        )
        var dataSize: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(deviceID, &address, 0, nil, &dataSize) == noErr,
            dataSize > 0
        else {
            return 0
        }

        let rawPointer = UnsafeMutableRawPointer.allocate(
            byteCount: Int(dataSize),
            alignment: MemoryLayout<AudioBufferList>.alignment
        )
        defer { rawPointer.deallocate() }

        guard
            AudioObjectGetPropertyData(
                deviceID,
                &address,
                0,
                nil,
                &dataSize,
                rawPointer
            ) == noErr
        else {
            return 0
        }

        let bufferList = rawPointer.bindMemory(to: AudioBufferList.self, capacity: 1)
        return UnsafeMutableAudioBufferListPointer(bufferList).reduce(0) { $0 + $1.mNumberChannels }
    }
}

final class AudioInputDeviceMonitor: @unchecked Sendable {
    var onChange: ((AudioInputDeviceChangeEvent) -> Void)?

    private let systemObject = AudioObjectID(kAudioObjectSystemObject)
    private let queue = DispatchQueue.main
    private var defaultAddress = AudioObjectPropertyAddress(
        mSelector: kAudioHardwarePropertyDefaultInputDevice,
        mScope: kAudioObjectPropertyScopeGlobal,
        mElement: kAudioObjectPropertyElementMain
    )
    private var devicesAddress = AudioObjectPropertyAddress(
        mSelector: kAudioHardwarePropertyDevices,
        mScope: kAudioObjectPropertyScopeGlobal,
        mElement: kAudioObjectPropertyElementMain
    )
    private var outputAddress = AudioObjectPropertyAddress(
        mSelector: kAudioHardwarePropertyDefaultOutputDevice,
        mScope: kAudioObjectPropertyScopeGlobal,
        mElement: kAudioObjectPropertyElementMain
    )
    private var observesDefault = false
    private var observesDevices = false
    private var observesOutput = false
    private lazy var outputListener: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
        self?.publish(.defaultOutputChanged)
    }

    private lazy var defaultListener: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
        self?.publish(.defaultInputChanged(AudioInputDeviceManager.defaultInputDeviceID()))
    }
    private lazy var devicesListener: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
        self?.publish(.deviceListChanged)
    }

    deinit {
        stop()
    }

    func start() {
        guard !observesDefault, !observesDevices, !observesOutput else { return }
        observesOutput =
            AudioObjectAddPropertyListenerBlock(
                systemObject, &outputAddress, queue, outputListener
            ) == noErr
        observesDefault =
            AudioObjectAddPropertyListenerBlock(
                systemObject,
                &defaultAddress,
                queue,
                defaultListener
            ) == noErr
        observesDevices =
            AudioObjectAddPropertyListenerBlock(
                systemObject,
                &devicesAddress,
                queue,
                devicesListener
            ) == noErr
    }

    func stop() {
        if observesOutput {
            AudioObjectRemovePropertyListenerBlock(systemObject, &outputAddress, queue, outputListener)
            observesOutput = false
        }
        if observesDefault {
            AudioObjectRemovePropertyListenerBlock(
                systemObject,
                &defaultAddress,
                queue,
                defaultListener
            )
            observesDefault = false
        }
        if observesDevices {
            AudioObjectRemovePropertyListenerBlock(
                systemObject,
                &devicesAddress,
                queue,
                devicesListener
            )
            observesDevices = false
        }
    }

    private func publish(_ event: AudioInputDeviceChangeEvent) {
        onChange?(event)
        NotificationCenter.default.post(
            name: .voicePanelAudioInputDevicesDidChange,
            object: nil
        )
    }
}
