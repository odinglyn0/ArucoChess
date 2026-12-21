#include <opencv2/objdetect/aruco_detector.hpp>
#include <opencv2/imgproc.hpp>
#include <opencv2/imgcodecs.hpp>
#include <map>
#include <memory>
#import "Detector.h"

using namespace cv;
using namespace cv::aruco;
using Points = std::vector<Point2f>;

static Dictionary familyFor(int size) {
    return getPredefinedDictionary(size == 5 ? DICT_5X5_100 : size == 6 ? DICT_6X6_100 : DICT_4X4_100);
}

static NSString *png(const Mat &mat) {
    std::vector<uchar> bytes;
    imencode(".png", mat, bytes);
    return [[NSData dataWithBytes:bytes.data() length:bytes.size()] base64EncodedStringWithOptions:0];
}

static NSArray *pairs(const Points &points) {
    NSMutableArray *output = [NSMutableArray array];
    for (auto p : points) [output addObject:@[@(p.x), @(p.y)]];
    return output;
}

static Point2f centre(const Points &points) {
    Point2f a = points[2] - points[0], b = points[3] - points[1];
    double den = a.cross(b);
    return points[0] + a * (float)(den == 0 ? 0.5 : (points[1] - points[0]).cross(b) / den);
}

@implementation Detector {
    std::unique_ptr<ArucoDetector> _engine;
    int _family;
    int _minimum;
    bool _refine;
}

- (NSString *)marker:(NSInteger)number family:(NSInteger)family {
    if (number < 0 || number >= 100) return @"";
    Mat image;
    generateImageMarker(familyFor((int)family), (int)number, ((int)family + 2) * 40, image);
    return png(image);
}

- (NSDictionary<NSString *, id> *)observe:(CVPixelBufferRef)buffer settings:(NSDictionary<NSString *, id> *)settings capture:(BOOL)capture {
    if (CVPixelBufferLockBaseAddress(buffer, kCVPixelBufferLock_ReadOnly) != kCVReturnSuccess) return @{};
    NSDictionary *result = @{};
    try {
        bool planar = CVPixelBufferIsPlanar(buffer);
        Mat gray((int)CVPixelBufferGetHeight(buffer), (int)CVPixelBufferGetWidth(buffer), CV_8UC1,
                 planar ? CVPixelBufferGetBaseAddressOfPlane(buffer, 0) : CVPixelBufferGetBaseAddress(buffer),
                 planar ? CVPixelBufferGetBytesPerRowOfPlane(buffer, 0) : CVPixelBufferGetBytesPerRow(buffer));
        result = [self analyze:gray settings:settings capture:capture];
    } catch (const cv::Exception &error) {
        result = @{@"problem": [NSString stringWithUTF8String:error.what()]};
    }
    CVPixelBufferUnlockBaseAddress(buffer, kCVPixelBufferLock_ReadOnly);
    return result;
}

- (NSDictionary *)analyze:(const Mat &)gray settings:(NSDictionary *)settings capture:(BOOL)capture {
    int family = [settings[@"family"] intValue], minimum = [settings[@"minPixels"] intValue];
    bool refine = [settings[@"refine"] boolValue];
    if (!_engine || _family != family || _minimum != minimum || _refine != refine) {
        DetectorParameters params;
        params.cornerRefinementMethod = refine ? CORNER_REFINE_SUBPIX : CORNER_REFINE_NONE;
        params.minMarkerPerimeterRate = 4.0 * minimum / std::max(gray.cols, gray.rows);
        _engine = std::make_unique<ArucoDetector>(familyFor(family), params);
        _family = family;
        _minimum = minimum;
        _refine = refine;
    }
    std::vector<Points> corners;
    std::vector<int> ids;
    _engine->detectMarkers(gray, corners, ids);
    std::map<int, int> counts;
    std::map<int, Point2f> locations;
    for (size_t i = 0; i < ids.size(); ++i) {
        counts[ids[i]]++;
        locations[ids[i]] = centre(corners[i]);
    }
    NSArray *anchors = settings[@"anchors"];
    Points src;
    for (NSNumber *key in anchors) {
        if (counts[key.intValue] == 1) src.push_back(locations[key.intValue]);
    }
    Mat mapping;
    NSMutableArray *grid = [NSMutableArray array];
    double offset = [settings[@"offsetMM"] doubleValue] / [settings[@"squareMM"] doubleValue];
    float low = (float)-offset, high = (float)(8 + offset);
    Points dst = {{low,low},{high,low},{high,high},{low,high}};
    if (src.size() == 4 && isContourConvex(src) && contourArea(src) > gray.total() * 0.005) {
        mapping = getPerspectiveTransform(src, dst);
        Mat inverse = mapping.inv();
        for (int i = 0; i <= 8; ++i) {
            float t = (float)i;
            Points projected, lines = {{0,t},{8,t},{t,0},{t,8}};
            perspectiveTransform(lines, projected, inverse);
            [grid addObject:pairs(projected)];
        }
    }
    NSMutableArray *markers = [NSMutableArray array];
    int candidate = -1;
    int candidates = 0;
    for (size_t i = 0; i < ids.size(); ++i) {
        int tag = ids[i];
        Point2f p = locations[tag];
        bool anchor = [anchors containsObject:@(tag)];
        bool unique = counts[tag] == 1;
        NSMutableDictionary *item = [@{@"id": @(tag), @"corners": pairs(corners[i]), @"anchor": @(anchor),
                                      @"duplicate": @(!unique)} mutableCopy];
        if (!anchor) {
            ++candidates;
            candidate = (int)i;
            if (!mapping.empty() && unique) {
                Points xy;
                perspectiveTransform(Points{p}, xy, mapping);
                float x = xy[0].x, y = xy[0].y;
                item[@"xy"] = @[@(x), @(y)];
                if (x >= 0 && x < 8 && y >= 0 && y < 8) {
                    item[@"square"] = [NSString stringWithFormat:@"%c%d", 'a' + int(x), 8 - int(y)];
                }
            }
        }
        [markers addObject:item];
    }
    NSMutableDictionary *output = [@{@"tags": markers, @"grid": grid, @"seen": @(src.size())} mutableCopy];
    if (capture && candidates == 1) {
        int tag = ids[candidate];
        Mat crop;
        Points target = {{0,0},{255,0},{255,255},{0,255}};
        warpPerspective(gray, crop, getPerspectiveTransform(corners[candidate], target), cv::Size(256,256));
        Dictionary dict = familyFor(family);
        const uchar *raw = dict.bytesList.ptr<uchar>(tag);
        NSMutableArray *bytes = [NSMutableArray array];
        for (int i = 0; i < (family * family + 7) / 8; ++i) [bytes addObject:@(raw[i])];
        output[@"snapshot"] = @{@"id": @(tag), @"bytes": bytes, @"image": png(crop)};
    }
    return output;
}
@end
