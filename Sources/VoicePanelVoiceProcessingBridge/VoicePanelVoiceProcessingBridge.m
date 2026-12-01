#import "VoicePanelVoiceProcessingBridge.h"

#import <AudioToolbox/AudioToolbox.h>
#include <math.h>

static NSString * _Nullable selectDevice(AVAudioInputNode *input, AudioDeviceID deviceID) {
    AudioUnit unit = input.audioUnit;
    if (unit == NULL) return @"No microphone audio unit.";
    OSStatus status = AudioUnitSetProperty(
        unit,
        kAudioOutputUnitProperty_CurrentDevice,
        kAudioUnitScope_Global,
        0,
        &deviceID,
        sizeof(deviceID)
    );
    if (status != noErr) {
        return [NSString stringWithFormat:@"Could not select microphone (%d).", (int)status];
    }
    return nil;
}

static BOOL usableFormat(AVAudioFormat *format) {
    return format != nil && isfinite(format.sampleRate)
        && format.sampleRate > 0 && format.channelCount > 0;
}

NSString * _Nullable VPConfigureVoiceProcessing(
    AVAudioEngine *engine,
    AudioDeviceID deviceID,
    AVAudioNodeTapBlock tap
) {
    @try {
        AVAudioInputNode *input = engine.inputNode;
        NSString *failure = selectDevice(input, deviceID);
        if (failure != nil) return failure;

        NSError *error = nil;
        if (![input setVoiceProcessingEnabled:YES error:&error]) {
            return error.localizedDescription ?: @"Could not enable voice processing.";
        }
        // Enabling processing can replace the underlying audio unit.
        failure = selectDevice(input, deviceID);
        if (failure != nil) return failure;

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

NSString * _Nullable VPStartVoiceProcessing(AVAudioEngine *engine, AudioDeviceID deviceID) {
    @try {
        [engine prepare];
        NSError *error = nil;
        if (![engine startAndReturnError:&error]) {
            return error.localizedDescription ?: @"Could not start voice-processing graph.";
        }

        // Do not admit startup PCM if AVAudioEngine silently changed input.
        AudioUnit unit = engine.inputNode.audioUnit;
        AudioDeviceID actualDevice = 0;
        UInt32 size = sizeof(actualDevice);
        if (unit == NULL || AudioUnitGetProperty(
                unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global,
                0, &actualDevice, &size
            ) != noErr || actualDevice != deviceID) {
            return @"Voice processing opened a different microphone.";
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
