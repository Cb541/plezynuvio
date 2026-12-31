#import <Foundation/Foundation.h>
#import <CoreMedia/CoreMedia.h>

NS_ASSUME_NONNULL_BEGIN
// Modes mirror NuvioClarity. Zero disables processing immediately.
void NuvioPictureSetMode(int32_t mode);
void NuvioPictureReset(void);
NSString *NuvioPictureStatus(void);
CMSampleBufferRef _Nullable NuvioPictureCopyProcessedSample(CMSampleBufferRef sample) CF_RETURNS_RETAINED;
NS_ASSUME_NONNULL_END
