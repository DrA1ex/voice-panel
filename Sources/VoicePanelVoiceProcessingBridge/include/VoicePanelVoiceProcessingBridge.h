#ifndef VOICE_PANEL_VOICE_PROCESSING_BRIDGE_H
#define VOICE_PANEL_VOICE_PROCESSING_BRIDGE_H

#import <AVFoundation/AVFoundation.h>
#import <CoreAudio/CoreAudio.h>

NS_ASSUME_NONNULL_BEGIN

// A nil error string indicates success. Objective-C exceptions are contained
// on the native side; no exception unwinds through Swift stack frames.
NSString * _Nullable VPConfigureVoiceProcessing(
    AVAudioEngine *engine,
    AudioDeviceID deviceID,
    AVAudioNodeTapBlock tap
);
NSString * _Nullable VPStartVoiceProcessing(AVAudioEngine *engine, AudioDeviceID deviceID);
void VPStopVoiceProcessing(AVAudioEngine *engine);

NS_ASSUME_NONNULL_END

#endif
