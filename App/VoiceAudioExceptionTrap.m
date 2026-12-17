#import "VoiceAudioExceptionTrap.h"
#import <math.h>

// AVFAudio can raise NSException (not NSError) if the route changes during setup.
// Keep the exception and the affected graph on this side of the Swift boundary.
static BOOL usable(AVAudioFormat *format) {
    return isfinite(format.sampleRate) && format.sampleRate > 0 && format.channelCount > 0;
}

AVAudioInputNode *HerdrVoiceInput(AVAudioEngine *engine) {
    @try {
        AVAudioInputNode *node = engine.inputNode;
        return usable([node inputFormatForBus:0]) && usable([node outputFormatForBus:0]) ? node : nil;
    } @catch (NSException *exception) {
        return nil;
    }
}

BOOL HerdrInstallVoiceTap(AVAudioNode *node, AVAudioNodeTapBlock tap) {
    @try {
        // nil follows the live bus format rather than forcing a stale sample rate.
        [node installTapOnBus:0 bufferSize:1024 format:nil block:tap];
        return YES;
    } @catch (NSException *exception) {
        return NO;
    }
}

BOOL HerdrStartVoiceEngine(AVAudioEngine *engine) {
    @try {
        [engine prepare];
        return [engine startAndReturnError:nil];
    } @catch (NSException *exception) {
        return NO;
    }
}

void HerdrStopVoiceEngine(AVAudioEngine *engine, AVAudioNode *node) {
    @try {
        [node removeTapOnBus:0];
    } @catch (NSException *exception) {
        // A disconnected input may already have lost the tap. Still stop the engine.
    }
    [engine stop];
}
