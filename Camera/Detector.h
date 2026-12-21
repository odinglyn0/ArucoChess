#import <Foundation/Foundation.h>
#import <CoreVideo/CoreVideo.h>

NS_ASSUME_NONNULL_BEGIN
@interface Detector : NSObject
- (NSDictionary<NSString *, id> *)observe:(CVPixelBufferRef)buffer settings:(NSDictionary<NSString *, id> *)settings capture:(BOOL)capture;
- (NSString *)marker:(NSInteger)number family:(NSInteger)family;
@end
NS_ASSUME_NONNULL_END
