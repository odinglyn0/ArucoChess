#include <opencv2/objdetect/aruco_detector.hpp>
#include <opencv2/imgproc.hpp>
#include <opencv2/calib3d.hpp>
#include <opencv2/video/tracking.hpp>
#include <mutex>
#include <opencv2/imgcodecs.hpp>
#include <algorithm>
#include <map>
#include <memory>
#import "Detector.h"
#import <CoreML/CoreML.h>
#import <QuartzCore/QuartzCore.h>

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

#include "SquareMesh.hpp"

static Point2f centre(const Points &points) {
    Point2f a = points[2] - points[0], b = points[3] - points[1];
    double den = a.cross(b);
    return points[0] + a * (float)(den == 0 ? 0.5 : (points[1] - points[0]).cross(b) / den);
}

static NSArray *focusHints(const Mat &gray, const std::vector<Points> &rejected, int minimum) {
    std::vector<std::pair<double, size_t>> ranked;
    for (size_t i = 0; i < rejected.size(); ++i) {
        const auto &quad = rejected[i];
        if (quad.size() != 4 || !isContourConvex(quad)) continue;
        double area = contourArea(quad);
        if (area < minimum * minimum || area > gray.total() * 0.4) continue;
        double perimeter = arcLength(quad, true);
        if (area * 16 < perimeter * perimeter * 0.65) continue;
        ranked.emplace_back(area, i);
    }
    const size_t limit = std::min<size_t>(ranked.size(), 12);
    std::partial_sort(ranked.begin(), ranked.begin() + limit, ranked.end(), std::greater<>());
    NSMutableArray *hints = [NSMutableArray array];
    const Points target = {{0,0},{23,0},{23,23},{0,23}};
    for (size_t i = 0; i < limit; ++i) {
        const auto &quad = rejected[ranked[i].second];
        Mat crop;
        warpPerspective(gray, crop, getPerspectiveTransform(quad, target), cv::Size(24,24));
        const double border = (mean(crop.row(1))[0] + mean(crop.row(22))[0] +
                               mean(crop.col(1))[0] + mean(crop.col(22))[0]) * 0.25;
        cv::Scalar average, deviation;
        meanStdDev(crop(cv::Rect(4,4,16,16)), average, deviation);
        if (deviation[0] < 14 || average[0] - border < 12) continue;
        Point2f p = centre(quad);
        [hints addObject:@[@(p.x / gray.cols), @(p.y / gray.rows)]];
        if (hints.count == 4) break;
    }
    return hints;
}

static bool reliable(const Points &pixels, const Points &board, const Mat &matrix, double &rms) {
    if (matrix.empty() || !checkRange(matrix) || pixels.size() != board.size()) return false;
    Points predicted;
    perspectiveTransform(pixels, predicted, matrix);
    double sum = 0;
    for (size_t i = 0; i < board.size(); ++i) {
        double error = norm(predicted[i] - board[i]);
        if (!std::isfinite(error) || error > 0.14) return false;
        sum += error * error;
    }
    rms = std::sqrt(sum / board.size());
    return rms < 0.065;
}

static Mat locateGrid(const Mat &gray, const Points &anchors, double &rms) {
    const Points plane = {{32,32},{480,32},{480,480},{32,480}};
    Mat rectify = getPerspectiveTransform(anchors, plane);
    Mat roi;
    warpPerspective(gray, roi, rectify, cv::Size(512,512), INTER_LINEAR, BORDER_REPLICATE);
    Points lattice;
    if (!findChessboardCornersSB(roi, cv::Size(7,7), lattice, CALIB_CB_NORMALIZE_IMAGE)) return {};
    if (lattice.size() != 49) return {};
    Points corners = {lattice[0],lattice[6],lattice[48],lattice[42]};
    size_t topLeft = 0;
    for (size_t i = 1; i < 4; ++i) {
        if (corners[i].x + corners[i].y < corners[topLeft].x + corners[topLeft].y) topLeft = i;
    }
    const int indices[] = {0,6,48,42};
    size_t right = (topLeft + 1) % 4, down = (topLeft + 3) % 4;
    if (corners[right].x < corners[down].x) std::swap(right, down);
    const int start = indices[topLeft], dx = (indices[right]-start)/6, dy = (indices[down]-start)/6;
    Points src, dst;
    for (int y = 0; y < 7; ++y) {
        for (int x = 0; x < 7; ++x) {
            src.push_back(lattice[start + x*dx + y*dy]);
            dst.emplace_back(x+1, y+1);
        }
    }
    Points sensor;
    perspectiveTransform(src, sensor, rectify.inv());
    Mat mapping = findHomography(sensor, dst, 0);
    if (!reliable(sensor, dst, mapping, rms)) return {};
    Points observed;
    perspectiveTransform(anchors, observed, mapping);
    const Points expected = {{0,0},{8,0},{8,8},{0,8}};
    for (int i = 0; i < 4; ++i) {
        if (norm(observed[i]-expected[i]) > 4) return {};
    }
    return mapping;
}

struct ScanState {
    std::mutex guard;
    bool running = false;
    Points result;
};

static const Points boardEdges = {{0,0},{8,0},{8,8},{0,8}};

static Mat carryGrid(const Mat &before, const Mat &after, const Mat &prior, const Mat &rotation) {
    Points lattice;
    for (int j = 1; j <= 7; ++j) {
        for (int i = 1; i <= 7; ++i) lattice.emplace_back(i,j);
    }
    Points source, predicted;
    perspectiveTransform(lattice, source, prior.inv());
    perspectiveTransform(source, predicted, rotation);
    for (auto &p : source) p *= 0.5f;
    for (auto &p : predicted) p *= 0.5f;
    std::vector<uchar> valid;
    std::vector<float> err;
    calcOpticalFlowPyrLK(before, after, source, predicted, valid, err, cv::Size(19,19), 3,
                         TermCriteria(TermCriteria::COUNT | TermCriteria::EPS, 15, 0.03), OPTFLOW_USE_INITIAL_FLOW);
    Points tracked, squares;
    for (size_t i = 0; i < valid.size(); ++i) {
        if (valid[i] && err[i] < 18 && Rect2f(0,0,after.cols,after.rows).contains(predicted[i])) {
            tracked.push_back(predicted[i] * 2.0f);
            squares.push_back(lattice[i]);
        }
    }
    if (tracked.size() < 12) return {};
    Mat inliers;
    Mat estimate = findHomography(tracked, squares, RANSAC, 0.06, inliers);
    if (estimate.empty() || countNonZero(inliers) < std::max(10, (int)tracked.size()*2/3)) return {};
    Points corners;
    perspectiveTransform(boardEdges, corners, estimate.inv());
    if (!isContourConvex(corners) || contourArea(corners) < after.total()*0.02) return {};
    return estimate;
}

static bool validProjection(const Mat &mapping, const Mat &gray) {
    if (mapping.empty() || !checkRange(mapping)) return false;
    Points edges;
    perspectiveTransform(boardEdges,edges,mapping.inv());
    if (!isContourConvex(edges) || contourArea(edges)<gray.total()*0.005) return false;
    for (auto p:edges) {
        if (!std::isfinite(p.x) || !std::isfinite(p.y) || p.x < -gray.cols*0.25 || p.y < -gray.rows*0.25 ||
            p.x > gray.cols*1.25 || p.y > gray.rows*1.25) return false;
    }
    return true;
}

static Mat fromThree(const Mat &gray, const Points &centres, const Points &points,
                     const std::vector<int> &visible, NSArray *k) {
    if (visible.size()!=3 || points.size()!=12 || k.count!=4) return {};
    Mat intrinsics=(Mat_<double>(3,3)<<[k[0] doubleValue],0,[k[2] doubleValue],
                    0,[k[1] doubleValue],[k[3] doubleValue],0,0,1);
    std::vector<Point3f> anchors;
    for(int id:visible) anchors.emplace_back(boardEdges[id].x,boardEdges[id].y,0);
    std::vector<Mat> rotations, translations;
    solveP3P(anchors,centres,intrinsics,noArray(),rotations,translations,SOLVEPNP_AP3P);
    double best=0.25;
    Mat result;
    for(size_t n=0;n<rotations.size();++n) {
        Mat pose;
        Rodrigues(rotations[n],pose);
        translations[n].copyTo(pose.col(2));
        bool front=true;
        for(auto edge:boardEdges)
            if (pose.at<double>(2,0)*edge.x+pose.at<double>(2,1)*edge.y+pose.at<double>(2,2)<=0) front=false;
        if(!front) continue;
        Mat mapping=(intrinsics*pose).inv();
        if (!validProjection(mapping,gray)) continue;
        Points rectified;
        perspectiveTransform(points,rectified,mapping);
        double total=0,squares=0,skew=0;
        for(int i=0;i<12;++i) {
            int base=i-i%4;
            Point2f a=rectified[base+(i+1)%4]-rectified[i];
            Point2f b=rectified[base+(i+3)%4]-rectified[i];
            total+=norm(a);
            squares+=a.dot(a);
            skew+=std::abs(a.dot(b))/std::max(1e-6,norm(a)*norm(b));
        }
        if(total<0.6 || total>24) continue;
        double score=std::sqrt(std::max(0.,12*squares/(total*total)-1))+skew/12;
        if(score<best) {
            result=mapping;
            best=score;
        }
    }
    return result;
}

static Mat fromPair(const Mat &gray, const Points &points, const Points &matched,
                    NSArray *k, const Mat &predicted, double &error) {
    if(points.size()!=8 || matched.size()!=8 || k.count!=4) return {};
    Mat intrinsics=(Mat_<double>(3,3)<<[k[0] doubleValue],0,[k[2] doubleValue],
                    0,[k[1] doubleValue],[k[3] doubleValue],0,0,1);
    std::vector<Point3f> anchors;
    for(auto p:matched) anchors.emplace_back(p.x,p.y,0);
    std::vector<Mat> rotations, translations;
    solvePnPGeneric(anchors,points,intrinsics,noArray(),rotations,translations,false,SOLVEPNP_IPPE);
    double best=0.07;
    Mat result;
    for(size_t n=0;n<rotations.size();++n) {
        Mat pose;
        Rodrigues(rotations[n],pose);
        translations[n].copyTo(pose.col(2));
        bool front=true;
        for(auto edge:boardEdges)
            if (pose.at<double>(2,0)*edge.x+pose.at<double>(2,1)*edge.y+pose.at<double>(2,2)<=0) front=false;
        if(!front) continue;
        Mat candidate=(intrinsics*pose).inv();
        double rms=0;
        if(!validProjection(candidate,gray) || !reliable(points,matched,candidate,rms) || rms>0.042) continue;
        double score=rms;
        if(!predicted.empty()) {
            Points pixels,prior;
            perspectiveTransform(boardEdges,pixels,candidate.inv());
            perspectiveTransform(pixels,prior,predicted);
            double distance=0;
            for(int i=0;i<4;++i) distance+=norm(prior[i]-boardEdges[i])*0.25;
            if(distance>1.3) continue;
            score+=distance*0.02;
        }
        if(score<best) {
            best=score;
            result=candidate;
            error=rms;
        }
    }
    return result;
}

struct BoardModel {
    SquareMesh mesh;
    Points reference, anchorShape;
    std::vector<int> layout;
    double nextScan = 0;
    double previousTime = -1;
    double lastAnchored = -100;
    Mat previous, prior;
    std::shared_ptr<ScanState> scan = std::make_shared<ScanState>();

    Mat update(const Mat &gray, NSDictionary *settings, const Points &centres, const Points &points,
               const std::vector<int> &visible, NSMutableDictionary *details) {
        double now = [settings[@"time"] doubleValue];
        std::vector<int> ids;
        for (NSNumber *key in settings[@"anchors"]) ids.push_back(key.intValue);
        if (layout != ids || previousTime > now) {
            *this = BoardModel();
            layout = ids;
        }
        bool complete = centres.size() == 4 && points.size() == 16 && isContourConvex(centres)
                        && contourArea(centres) > gray.total() * 0.005;
        bool continuous = now - previousTime < 0.6 && !prior.empty() && !previous.empty();
        bool moved = [settings[@"moving"] boolValue];
        Mat rotation = Mat::eye(3,3,CV_64F);
        NSArray *values = settings[@"rotation"];
        if (values.count == 9) {
            for (int i=0; i<9; ++i) rotation.at<double>(i/3,i%3) = [values[i] doubleValue];
            if (!checkRange(rotation)) rotation = Mat::eye(3,3,CV_64F);
        }
        if (continuous && complete) {
            Points expected;
            perspectiveTransform(centres, expected, prior);
            for (int i=0; i<4; ++i) {
                Point2f origin = reference.empty() ? boardEdges[i] : centre(Points(reference.begin()+i*4,reference.begin()+i*4+4));
                if (norm(expected[i] - origin) > 0.15) moved = true;
            }
        }
        {
            std::lock_guard<std::mutex> lock(scan->guard);
            if (scan->result.size() == 16) reference = std::move(scan->result);
            if (complete && !scan->running && (now >= nextScan || (moved && now >= nextScan - 1.1))) {
                auto state = scan;
                Mat input = gray.clone();
                Points anchors = centres, pixels = points;
                state->running = true;
                nextScan = now + (reference.empty() ? 0.5 : 1.6);
                dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
                    Points measured;
                    try {
                        double error = 0;
                        Mat fitted = locateGrid(input, anchors, error);
                        if (!fitted.empty()) perspectiveTransform(pixels, measured, fitted);
                    } catch (const cv::Exception &) {
                        measured.clear();
                    }
                    std::lock_guard<std::mutex> finished(state->guard);
                    state->result = measured;
                    state->running = false;
                });
            }
            details[@"refining"] = @(scan->running);
        }
        Mat mapping, half;
        double rms = 0;
        if (reference.size() == 16 && visible.size() >= 3) {
            Points matched;
            for (int index : visible) {
                matched.insert(matched.end(),reference.begin()+4*index,reference.begin()+4*index+4);
            }
            mapping = findHomography(points, matched, 0);
            if (!reliable(points, matched, mapping, rms) || !validProjection(mapping,gray)) {
                mapping.release();
                nextScan = std::min(now+0.25, nextScan);
            } else {
                details[@"source"] = @"grid";
                details[@"rmsSquares"] = @(rms);
                details[@"points"] = @(matched.size());
            }
        }
        if (complete) {
            Mat anchorMap = getPerspectiveTransform(centres,boardEdges);
            Points shape;
            perspectiveTransform(points,shape,anchorMap);
            if(anchorShape.empty()) anchorShape=shape;
            else for(size_t i=0;i<shape.size();++i) anchorShape[i]+=0.12f*(shape[i]-anchorShape[i]);
            if (mapping.empty()) {
                mapping=anchorMap;
                details[@"source"] = @"anchors";
            }
        }
        if(mapping.empty() && visible.size()==3) {
            if(anchorShape.size()==16) {
                Points matched;
                for(int index:visible) matched.insert(matched.end(),anchorShape.begin()+4*index,anchorShape.begin()+4*index+4);
                Mat candidate=findHomography(points,matched,0);
                if(reliable(points,matched,candidate,rms) && validProjection(candidate,gray)) {
                    mapping=candidate;
                    details[@"source"]=@"anchor geometry";
                    details[@"rmsSquares"]=@(rms);
                }
            }
            if(mapping.empty()) {
                mapping=fromThree(gray,centres,points,visible,settings[@"intrinsics"]);
                if(!mapping.empty()) details[@"source"]=@"three anchors";
            }
        }
        if(mapping.empty() && visible.size()==2 && anchorShape.size()==16) {
            const Points &shape=reference.size()==16 ? reference : anchorShape;
            Points matched;
            for(int index:visible) matched.insert(matched.end(),shape.begin()+4*index,shape.begin()+4*index+4);
            Mat predicted;
            if(continuous) predicted=prior*rotation.inv();
            mapping=fromPair(gray,points,matched,settings[@"intrinsics"],predicted,rms);
            if(!mapping.empty()) {
                details[@"source"]=@"two anchors";
                details[@"rmsSquares"]=@(rms);
            }
        }
        if (!mapping.empty()) {
            lastAnchored = now;
            resize(gray,half,cv::Size(),0.5,0.5,INTER_AREA);
        } else if (continuous && now-lastAnchored <= 2.0) {
            resize(gray,half,cv::Size(),0.5,0.5,INTER_AREA);
            if (previous.size() == half.size()) mapping = carryGrid(previous,half,prior,rotation);
            if (!mapping.empty() && !validProjection(mapping,gray)) mapping.release();
            if (!mapping.empty()) {
                details[@"source"] = @"optical flow";
            } else if (now-lastAnchored <= 0.35 && values.count == 9) {
                mapping = prior * rotation.inv();
                details[@"source"] = @"inertial";
            }
        }
        details[@"moving"] = @(moved);
        previousTime = now;
        prior = mapping;
        previous = half;
        return mapping;
    }
};

@implementation Detector {
    BoardModel _board;
    std::unique_ptr<ArucoDetector> _engine;
    int _family;
    int _minimum;
    bool _refine;
}

- (instancetype)init {
    if ((self = [super init])) BoundaryModel::shared();
    return self;
}

+ (NSArray<NSNumber *> *)squareEvidence:(CVPixelBufferRef)buffer grid:(NSArray *)grid {
    if(grid.count!=9 || CVPixelBufferGetPlaneCount(buffer)<1 ||
       CVPixelBufferLockBaseAddress(buffer,kCVPixelBufferLock_ReadOnly)!=kCVReturnSuccess) return @[];
    NSMutableArray *output=[NSMutableArray arrayWithCapacity:192];
    try {
        Mat y((int)CVPixelBufferGetHeightOfPlane(buffer,0),(int)CVPixelBufferGetWidthOfPlane(buffer,0),
              CV_8UC1,CVPixelBufferGetBaseAddressOfPlane(buffer,0),CVPixelBufferGetBytesPerRowOfPlane(buffer,0));
        auto location=[&](int r, int f) {
            NSArray *p=grid[r][f];
            return Point2f([p[0] floatValue],[p[1] floatValue]);
        };
        Points unit={{0,0},{40,0},{40,40},{0,40}};
        for(int r=0;r<8;++r) for(int f=0;f<8;++f) {
            Points sensor={location(r,f),location(r,f+1),location(r+1,f+1),location(r+1,f)};
            Mat patch;
            warpPerspective(y,patch,getPerspectiveTransform(unit,sensor),cv::Size(40,40),
                            INTER_LINEAR|WARP_INVERSE_MAP,BORDER_REPLICATE);
            GaussianBlur(patch,patch,cv::Size(3,3),0.9);
            cv::Scalar mean,sd;
            meanStdDev(patch(cv::Rect(5,5,30,30)),mean,sd);
            float light=0,dark=0;
            for(int j=13;j<=27;j+=2) for(int i=13;i<=27;i+=2) {
                for(int radius:{7,10,12}) {
                    float inner=0;
                    for(int v=-3;v<=3;v+=3) for(int u=-3;u<=3;u+=3)
                        inner+=patch.at<uchar>(j+v,i+u)/9.f;
                    float delta[12];
                    for(int n=0;n<12;++n) {
                        float a=n*float(CV_PI/6);
                        delta[n]=inner-patch.at<uchar>(j+cvRound(radius*sin(a)),i+cvRound(radius*cos(a)));
                    }
                    std::sort(delta,delta+12);
                    light=std::max(light,0.65f*delta[3]+0.35f*delta[6]);
                    dark=std::max(dark,-0.65f*delta[8]-0.35f*delta[5]);
                }
            }
            [output addObject:@(light)];
            [output addObject:@(dark)];
            [output addObject:@(sd[0])];
        }
    } catch (const cv::Exception &) {
        [output removeAllObjects];
    }
    CVPixelBufferUnlockBaseAddress(buffer,kCVPixelBufferLock_ReadOnly);
    return output;
}

+ (BOOL)prepareImage:(CVPixelBufferRef)buffer transform:(NSArray<NSNumber *> *)coefficients tensor:(MLMultiArray *)tensor {
    if (coefficients.count!=6 || tensor.count!=3*644*644 || tensor.dataType!=MLMultiArrayDataTypeFloat32 ||
        CVPixelBufferGetPlaneCount(buffer)!=2) return NO;
    OSType format=CVPixelBufferGetPixelFormatType(buffer);
    if(format!=kCVPixelFormatType_420YpCbCr8BiPlanarFullRange &&
       format!=kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange) return NO;
    if(CVPixelBufferLockBaseAddress(buffer,kCVPixelBufferLock_ReadOnly)!=kCVReturnSuccess) return NO;
    bool ok=false;
    try {
        Mat y((int)CVPixelBufferGetHeightOfPlane(buffer,0),(int)CVPixelBufferGetWidthOfPlane(buffer,0),
              CV_8UC1,CVPixelBufferGetBaseAddressOfPlane(buffer,0),CVPixelBufferGetBytesPerRowOfPlane(buffer,0));
        Mat uv((int)CVPixelBufferGetHeightOfPlane(buffer,1),(int)CVPixelBufferGetWidthOfPlane(buffer,1),
               CV_8UC2,CVPixelBufferGetBaseAddressOfPlane(buffer,1),CVPixelBufferGetBytesPerRowOfPlane(buffer,1));
        Mat transform(2,3,CV_32F);
        for(int i=0;i<6;++i) transform.at<float>(i/3,i%3)=coefficients[i].floatValue;
        Mat luma,chroma,oversampled;
        Mat up=transform.clone();
        for(int row=0;row<2;++row){
            up.at<float>(row,2)-=(up.at<float>(row,0)+up.at<float>(row,1))*0.25f;
            up.at<float>(row,0)*=0.5f;
            up.at<float>(row,1)*=0.5f;
            transform.at<float>(row,2)-=0.5f;
        }
        warpAffine(y,oversampled,up,cv::Size(1288,1288),INTER_LINEAR|WARP_INVERSE_MAP,BORDER_REPLICATE);
        oversampled.convertTo(oversampled,CV_32F);
        resize(oversampled,luma,cv::Size(644,644),0,0,INTER_AREA);
        transform*=0.5f;
        warpAffine(uv,chroma,transform,cv::Size(644,644),INTER_LINEAR|WARP_INVERSE_MAP,BORDER_REPLICATE);
        bool full=format==kCVPixelFormatType_420YpCbCr8BiPlanarFullRange;
        float *red=(float *)tensor.dataPointer, *green=red+644*644, *blue=green+644*644;
        for(int r=0;r<644;++r) {
            const auto *color=chroma.ptr<Vec2b>(r);
            const auto *light=luma.ptr<float>(r);
            for(int c=0;c<644;++c) {
                int i=r*644+c;
                float yy=(light[c]-(full?0:16))/(full?255.f:219.f);
                float cb=(color[c][0]-128)/(full?255.f:224.f);
                float cr=(color[c][1]-128)/(full?255.f:224.f);
                red[i]=(std::clamp(yy+1.5748f*cr,0.f,1.f)-0.485f)/0.229f;
                green[i]=(std::clamp(yy-0.187324f*cb-0.468124f*cr,0.f,1.f)-0.456f)/0.224f;
                blue[i]=(std::clamp(yy+1.8556f*cb,0.f,1.f)-0.406f)/0.225f;
            }
        }
        ok=true;
    } catch (const cv::Exception &) {
        ok=false;
    }
    CVPixelBufferUnlockBaseAddress(buffer,kCVPixelBufferLock_ReadOnly);
    return ok;
}

- (NSString *)marker:(NSInteger)number family:(NSInteger)family {
    if (number < 0 || number >= 100) return @"";
    Mat image;
    generateImageMarker(familyFor((int)family), (int)number, ((int)family + 2) * 40, image);
    return png(image);
}

- (NSDictionary<NSString *, id> *)observe:(CVPixelBufferRef)buffer settings:(NSDictionary<NSString *, id> *)settings {
    if (CVPixelBufferLockBaseAddress(buffer, kCVPixelBufferLock_ReadOnly) != kCVReturnSuccess) return @{};
    NSDictionary *result = @{};
    try {
        bool planar = CVPixelBufferIsPlanar(buffer);
        Mat gray((int)CVPixelBufferGetHeight(buffer), (int)CVPixelBufferGetWidth(buffer), CV_8UC1,
                 planar ? CVPixelBufferGetBaseAddressOfPlane(buffer, 0) : CVPixelBufferGetBaseAddress(buffer),
                 planar ? CVPixelBufferGetBytesPerRowOfPlane(buffer, 0) : CVPixelBufferGetBytesPerRow(buffer));
        result = [self analyze:gray settings:settings];
    } catch (const cv::Exception &error) {
        result = @{@"problem": [NSString stringWithUTF8String:error.what()]};
    }
    CVPixelBufferUnlockBaseAddress(buffer, kCVPixelBufferLock_ReadOnly);
    return result;
}

- (NSDictionary *)analyze:(const Mat &)gray settings:(NSDictionary *)settings {
    int family = [settings[@"family"] intValue], minimum = [settings[@"minPixels"] intValue];
    bool refine = [settings[@"refine"] boolValue];
    if (!_engine || _family != family || _minimum != minimum || _refine != refine) {
        if (_family != family) _board = BoardModel();
        DetectorParameters params;
        params.minDistanceToBorder = 2;
        params.perspectiveRemovePixelPerCell = 8;
        params.cornerRefinementWinSize = 4;
        params.cornerRefinementMethod = refine ? CORNER_REFINE_SUBPIX : CORNER_REFINE_NONE;
        params.minMarkerPerimeterRate = 4.0 * minimum / std::max(gray.cols, gray.rows);
        std::vector<Dictionary> families = {familyFor(4),familyFor(5),familyFor(6)};
        _engine = std::make_unique<ArucoDetector>(families, params);
        _family = family;
        _minimum = minimum;
        _refine = refine;
    }
    std::vector<Points> corners;
    std::vector<int> ids;
    std::vector<Points> rejected;
    std::vector<int> families;
    _engine->detectMarkersMultiDict(gray, corners, ids, rejected, families);
    if (families.size()!=ids.size() || corners.size()!=ids.size()) return @{};
    int votes[3]={};
    for(int i=(int)ids.size()-1;i>=0;--i) {
        if(families[i]<0 || families[i]>2) return @{};
        ++votes[families[i]];
        if(families[i]+4!=family) {
            ids.erase(ids.begin()+i);
            corners.erase(corners.begin()+i);
        }
    }
    int winner=4+(int)(std::max_element(votes,votes+3)-votes);
    std::map<int, int> counts;
    std::map<int, Point2f> locations;
    for (size_t i = 0; i < ids.size(); ++i) {
        counts[ids[i]]++;
        locations[ids[i]] = centre(corners[i]);
    }
    NSArray *anchors = settings[@"anchors"];
    Points src, points;
    std::vector<int> visible;
    for (NSNumber *key in anchors) {
        if (counts[key.intValue] == 1) {
            visible.push_back((int)[anchors indexOfObject:key]);
            src.push_back(locations[key.intValue]);
            auto index = std::find(ids.begin(), ids.end(), key.intValue) - ids.begin();
            points.insert(points.end(), corners[index].begin(), corners[index].end());
        }
    }
    NSMutableDictionary *fit = [NSMutableDictionary dictionary];
    Mat mapping = _board.update(gray, settings, src, points, visible, fit);
    NSArray *grid = _board.mesh.update(gray, mapping, corners, settings, fit, visible.size()==4);
    if ([fit[@"source"] isEqual:@"two anchors"] && ([fit[@"segments"] intValue]<55 || [fit[@"cells"] intValue]<6)) {
        grid=@[];
        fit[@"source"]=@"searching";
        _board.prior.release();
        _board.mesh.filtered.clear();
    }
    NSMutableArray *markers = [NSMutableArray array];

    for (size_t i = 0; i < ids.size(); ++i) {
        int tag = ids[i];
        Point2f p = locations[tag];
        bool anchor = [anchors containsObject:@(tag)];
        bool unique = counts[tag] == 1;
        NSMutableDictionary *item = [@{@"id": @(tag), @"corners": pairs(corners[i]), @"anchor": @(anchor),
                                      @"focus": @[@(p.x / gray.cols), @(p.y / gray.rows)], @"duplicate": @(!unique)} mutableCopy];
        if (!anchor && ![settings[@"scanning"] boolValue]) continue;
        [markers addObject:item];
    }
    NSMutableDictionary *output = [@{@"tags": markers, @"grid": grid, @"fit": fit, @"seen": @(src.size())} mutableCopy];
    if (ids.empty() && votes[winner-4]) output[@"alternativeFamily"]=@(winner);
    Mat meter;
    resize(gray,meter,cv::Size(64,36),0,0,INTER_AREA);
    cv::Scalar average,deviation;
    meanStdDev(meter,average,deviation);
    output[@"brightness"]=@(average[0]);
    output[@"contrast"]=@(deviation[0]);
    output[@"glare"]=@(countNonZero(meter>238) / (double)meter.total());
    if (!markers.count) output[@"hints"] = focusHints(gray, rejected, minimum);
    return output;
}
@end
