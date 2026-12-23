#import "FFRadioAudioConnection.h"

@implementation FFRadioAudioConnection

- (instancetype)initWithPinnedUID:(NSString *)uid error:(NSError **)error {
    self = [super init];
    if (!self) return nil;

    NSString *message;
    @try {
        _renderer = [[AVSampleBufferAudioRenderer alloc] init];
        _clock = [[AVSampleBufferRenderSynchronizer alloc] init];
        if (_renderer && _clock) {
            [_clock addRenderer:_renderer];
            // A new renderer already follows Mac Sound. Even assigning nil
            // enters the device setter, which can raise an Objective-C exception.
            if (uid.length > 0) _renderer.audioOutputDeviceUniqueID = uid;
            return self;
        }
        message = @"The Mac audio playback service is unavailable.";
    } @catch (NSException *exception) {
        message = [NSString stringWithFormat:@"macOS could not open the audio output. %@",
                   exception.reason ?: exception.name];
    }
    if (error) {
        *error = [NSError errorWithDomain:@"RadioAudioRouting.output" code:1
                                 userInfo:@{NSLocalizedDescriptionKey: message}];
    }
    return nil;
}
@end
