#import <Foundation/Foundation.h>
#import <CoreVideo/CoreVideo.h>

@class MLMultiArray;
NS_ASSUME_NONNULL_BEGIN
@interface Detector : NSObject
- (NSDictionary<NSString *, id> *)observe:(CVPixelBufferRef)buffer settings:(NSDictionary<NSString *, id> *)settings;
+ (BOOL)prepareImage:(CVPixelBufferRef)buffer transform:(NSArray<NSNumber *> *)coefficients tensor:(MLMultiArray *)tensor NS_SWIFT_NAME(prepare(_:transform:tensor:));
- (NSString *)marker:(NSInteger)number family:(NSInteger)family;
@end
NS_ASSUME_NONNULL_END
