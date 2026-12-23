#import <AVFoundation/AVFoundation.h>

NS_ASSUME_NONNULL_BEGIN

@interface FFRadioAudioConnection : NSObject
@property(nonatomic, readonly) AVSampleBufferAudioRenderer *renderer;
@property(nonatomic, readonly) AVSampleBufferRenderSynchronizer *clock;
- (nullable instancetype)initWithPinnedUID:(nullable NSString *)uid error:(NSError **)error;
- (instancetype)init NS_UNAVAILABLE;
@end

NS_ASSUME_NONNULL_END
