#import <AVFoundation/AVFoundation.h>

NS_ASSUME_NONNULL_BEGIN
AVAudioInputNode * _Nullable HerdrVoiceInput(AVAudioEngine *engine);
BOOL HerdrInstallVoiceTap(AVAudioNode *node, AVAudioNodeTapBlock tap);
BOOL HerdrStartVoiceEngine(AVAudioEngine *engine);
void HerdrStopVoiceEngine(AVAudioEngine *engine, AVAudioNode *node);
NS_ASSUME_NONNULL_END
