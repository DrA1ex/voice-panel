#import "VoicePanelVoiceProcessingBridge.h"

#import <AudioToolbox/AudioToolbox.h>
#include <math.h>
#include <stdlib.h>

static NSString * _Nullable selectDevice(AVAudioIONode *node, AudioDeviceID deviceID) {
    AudioUnit unit = node.audioUnit;
    if (unit == NULL) return @"No audio unit for the selected route.";
    OSStatus status = AudioUnitSetProperty(
        unit,
        kAudioOutputUnitProperty_CurrentDevice,
        kAudioUnitScope_Global,
        0,
        &deviceID,
        sizeof(deviceID)
    );
    if (status != noErr) {
        return [NSString stringWithFormat:@"Could not select audio route (%d).", (int)status];
    }
    return nil;
}

static BOOL readUInt32(AudioObjectID object, AudioObjectPropertySelector selector, UInt32 *value) {
    AudioObjectPropertyAddress address = {
        selector, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain
    };
    UInt32 size = sizeof(*value);
    return AudioObjectGetPropertyData(object, &address, 0, NULL, &size, value) == noErr;
}

static BOOL hasOutput(AudioDeviceID device) {
    AudioObjectPropertyAddress address = {
        kAudioDevicePropertyStreams, kAudioDevicePropertyScopeOutput, kAudioObjectPropertyElementMain
    };
    UInt32 size = 0;
    return AudioObjectGetPropertyDataSize(device, &address, 0, NULL, &size) == noErr && size > 0;
}

// For built-in microphone + Bluetooth playback, keep the silent processing
// graph on a built-in output rather than engaging the Bluetooth duplex path.
// Never write the global default device. Zero means no special route needed.
static BOOL choosePinnedOutput(AudioDeviceID input, AudioDeviceID *output) {
    *output = 0;
    UInt32 inputTransport = 0, defaultOutput = 0, outputTransport = 0;
    if (!readUInt32(input, kAudioDevicePropertyTransportType, &inputTransport)
        || inputTransport != kAudioDeviceTransportTypeBuiltIn
        || !readUInt32(kAudioObjectSystemObject, kAudioHardwarePropertyDefaultOutputDevice, &defaultOutput)
        || !readUInt32(defaultOutput, kAudioDevicePropertyTransportType, &outputTransport)
        || (outputTransport != kAudioDeviceTransportTypeBluetooth
            && outputTransport != kAudioDeviceTransportTypeBluetoothLE)) {
        return YES;
    }
    if (hasOutput(input)) {
        *output = input;
        return YES;
    }

    AudioObjectPropertyAddress address = {
        kAudioHardwarePropertyDevices, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain
    };
    UInt32 size = 0;
    if (AudioObjectGetPropertyDataSize(kAudioObjectSystemObject, &address, 0, NULL, &size) != noErr
        || size == 0) return NO;
    AudioDeviceID *devices = malloc(size);
    if (devices == NULL) return NO;
    if (AudioObjectGetPropertyData(kAudioObjectSystemObject, &address, 0, NULL, &size, devices) == noErr) {
        for (UInt32 i = 0; i < size / sizeof(*devices); ++i) {
            UInt32 transport = 0;
            if (readUInt32(devices[i], kAudioDevicePropertyTransportType, &transport)
                && transport == kAudioDeviceTransportTypeBuiltIn && hasOutput(devices[i])) {
                *output = devices[i];
                break;
            }
        }
    }
    free(devices);
    return *output != 0;
}

static BOOL usesDevice(AVAudioIONode *node, AudioDeviceID deviceID) {
    AudioUnit unit = node.audioUnit;
    AudioDeviceID actual = 0;
    UInt32 size = sizeof(actual);
    return unit != NULL && AudioUnitGetProperty(
        unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0, &actual, &size
    ) == noErr && actual == deviceID;
}

static NSString * _Nullable pinOutput(AVAudioEngine *engine, AudioDeviceID deviceID) {
    return deviceID == 0 ? nil : selectDevice(engine.outputNode, deviceID);
}

static BOOL usableFormat(AVAudioFormat *format) {
    return format != nil && isfinite(format.sampleRate)
        && format.sampleRate > 0 && format.channelCount > 0;
}

NSString * _Nullable VPConfigureVoiceProcessing(
    AVAudioEngine *engine,
    AudioDeviceID deviceID,
    AudioDeviceID *pinnedOutputDeviceID,
    AVAudioNodeTapBlock tap
) {
    @try {
        if (!choosePinnedOutput(deviceID, pinnedOutputDeviceID)) {
            return @"No built-in output is available for isolated voice processing.";
        }
        NSString *failure = pinOutput(engine, *pinnedOutputDeviceID);
        if (failure != nil) return failure;

        AVAudioInputNode *input = engine.inputNode;
        failure = selectDevice(input, deviceID);
        if (failure != nil) return failure;

        NSError *error = nil;
        if (![input setVoiceProcessingEnabled:YES error:&error]) {
            return error.localizedDescription ?: @"Could not enable voice processing.";
        }
        // Enabling processing can replace the underlying audio unit.
        failure = selectDevice(input, deviceID);
        if (failure != nil) return failure;
        failure = pinOutput(engine, *pinnedOutputDeviceID);
        if (failure != nil) return failure;
        if (*pinnedOutputDeviceID != 0
            && (!usesDevice(input, deviceID) || !usesDevice(engine.outputNode, *pinnedOutputDeviceID))) {
            return @"Voice processing cannot isolate the built-in microphone and output.";
        }

        AVAudioVoiceProcessingOtherAudioDuckingConfiguration ducking = {
            .enableAdvancedDucking = YES,
            .duckingLevel = AVAudioVoiceProcessingOtherAudioDuckingLevelMin,
        };
        input.voiceProcessingOtherAudioDuckingConfiguration = ducking;

        // Voice processing uses a duplex graph; silence the microphone's
        // output to avoid playback/feedback.
        AVAudioFormat *format = [input outputFormatForBus:0];
        if (!usableFormat(format)) return @"Invalid processed input format.";
        AVAudioMixerNode *mixer = engine.mainMixerNode;
        mixer.outputVolume = 0;
        [engine connect:input to:mixer format:format];
        [engine connect:mixer to:engine.outputNode format:[mixer outputFormatForBus:0]];
        format = [input outputFormatForBus:0];
        if (!usableFormat([input inputFormatForBus:0]) || !usableFormat(format)
            || !usableFormat([engine.outputNode outputFormatForBus:0])
            || format.commonFormat != AVAudioPCMFormatFloat32 || format.isInterleaved) {
            return @"Unsupported processed PCM format.";
        }
        [input installTapOnBus:0 bufferSize:1024 format:format block:tap];
        return nil;
    } @catch (NSException *exception) {
        return exception.reason ?: @"Could not configure voice-processing graph.";
    }
}

NSString * _Nullable VPStartVoiceProcessing(
    AVAudioEngine *engine, AudioDeviceID deviceID, AudioDeviceID pinnedOutputDeviceID
) {
    @try {
        [engine prepare];
        if (pinnedOutputDeviceID != 0 && !usesDevice(engine.outputNode, pinnedOutputDeviceID)) {
            return @"Voice processing changed the isolated output before start.";
        }
        NSError *error = nil;
        if (![engine startAndReturnError:&error]) {
            return error.localizedDescription ?: @"Could not start voice-processing graph.";
        }

        // Do not admit startup PCM if AVAudioEngine silently changed input.
        if (!usesDevice(engine.inputNode, deviceID)) {
            return @"Voice processing opened a different microphone.";
        }
        if (pinnedOutputDeviceID != 0 && !usesDevice(engine.outputNode, pinnedOutputDeviceID)) {
            return @"Voice processing opened a different playback device.";
        }
        return nil;
    } @catch (NSException *exception) {
        return exception.reason ?: @"Could not start voice-processing graph.";
    }
}

void VPStopVoiceProcessing(AVAudioEngine *engine) {
    // Cleanup is also guarded: a failed setup may have installed only part
    // of the graph. Still stop the engine if removing the tap fails.
    @try {
        [engine.inputNode removeTapOnBus:0];
    } @catch (NSException *exception) {
        (void)exception;
    }
    @try {
        [engine stop];
    } @catch (NSException *exception) {
        (void)exception;
    }
}
