#pragma once
#include <atomic>
#include <array>

struct BoundaryModel {
    static constexpr int side = 288;
    static constexpr int origin = 16;
    static constexpr int pitch = 32;
    MLModel *model = nil;
    std::atomic<bool> ready{false};

    static BoundaryModel &shared() {
        static BoundaryModel engine;
        static dispatch_once_t once;
        dispatch_once(&once, ^{
            dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
                @autoreleasepool {
                    NSURL *url = [NSBundle.mainBundle URLForResource:@"BoardEdges" withExtension:@"mlmodelc"];
                    if (url) {
                        MLModelConfiguration *config = [MLModelConfiguration new];
                        config.computeUnits = MLComputeUnitsAll;
                        engine.model = [MLModel modelWithContentsOfURL:url configuration:config error:nil];
                    }
                    engine.ready.store(true);
                }
            });
        });
        return engine;
    }

    bool predict(const Mat &gray, Mat &vertical, Mat &horizontal) {
        if (!ready.load() || !model) return false;
        MLMultiArray *array = [[MLMultiArray alloc] initWithShape:@[@1,@1,@288,@288]
                                                        dataType:MLMultiArrayDataTypeFloat32 error:nil];
        if (!array || !array.dataPointer) return false;
        Mat input(side, side, CV_32F, array.dataPointer);
        gray.convertTo(input, CV_32F, 1.0/255);
        MLFeatureValue *value = [MLFeatureValue featureValueWithMultiArray:array];
        MLDictionaryFeatureProvider *features = [[MLDictionaryFeatureProvider alloc]
            initWithDictionary:@{@"luma": value} error:nil];
        if (!features) return false;
        id<MLFeatureProvider> result = [model predictionFromFeatures:features error:nil];
        MLMultiArray *edges = [result featureValueForName:@"boundaries"].multiArrayValue;
        if (!edges || edges.dataType != MLMultiArrayDataTypeFloat32 || edges.count != 2*side*side) return false;
        NSArray<NSNumber *> *s = edges.strides;
        if (s.count < 3 || s.lastObject.integerValue != 1 || edges.shape[s.count-1].integerValue != side || edges.shape[s.count-2].integerValue != side || edges.shape[s.count-3].integerValue != 2) return false;
        size_t stride = s[s.count-2].unsignedIntegerValue * sizeof(float);
        float *data = (float *)edges.dataPointer;
        Mat(side, side, CV_32F, data, stride).copyTo(vertical);
        transpose(Mat(side, side, CV_32F, data+s[s.count-3].unsignedIntegerValue, stride), horizontal);
        return true;
    }
};

struct SquareMesh {
    using Axis = std::array<float,9>;
    struct Edge { float offset = 0, strength = 0; };
    using Segments = std::array<std::array<Edge,8>,9>;
    Points filtered;
    Points pixels;
    double last = -10;
    bool measured = false;
    int stable = 0;
    static constexpr float step = BoundaryModel::pitch;
    static constexpr float base = BoundaryModel::origin;

    static Mat likelihood(const Mat &gray, const Mat &mask, const Mat &network) {
        Mat gradient, strength, output;
        Sobel(gray, gradient, CV_32F, 1, 0, 3, 1.0/240);
        cv::min(cv::abs(gradient), 1.0, strength);
        GaussianBlur(strength, strength, cv::Size(5,3), 0.9);
        if (!network.empty()) {
            output = 0.65f*network + 0.35f*strength;
            output = output.mul(0.35f + 0.65f*strength);
        } else {
            output = strength;
        }
        output.setTo(0, mask);
        return output;
    }

    static Axis spacing(const Mat &image, bool known) {
        Mat mean;
        reduce(image, mean, 0, REDUCE_AVG, CV_32F);
        Axis result{};
        float best = -1;
        const int range = known ? 4 : 32;
        for (int start=-std::min(range,12); start<=range; ++start) {
            for (int end=-std::min(range,12); end<=range; ++end) {
                float pitch = step - (start+end)/8.f;
                float score = -0.003f * (std::abs(start)+std::abs(end));
                int votes = 0;
                Axis axis{};
                for (int i=0;i<9;++i) {
                    axis[i] = base + start + pitch*i;
                    int x = cvRound(axis[i]);
                    float v = mean.at<float>(0,x)*0.6f +
                              (mean.at<float>(0,x-1)+mean.at<float>(0,x+1))*0.2f;
                    if (i>0 && i<8 && v>0.065f) ++votes;
                    score += (i==0 || i==8 ? 0.25f : 1.f)*v;
                }
                if (votes>=5 && score>best) { best=score; result=axis; }
            }
        }
        if (best<0) for(int i=0;i<9;++i) result[i]=base+step*i;
        return result;
    }

    static Segments measure(const Mat &image, const Axis &a, const Axis &b) {
        Segments result{};
        for (int line=0;line<9;++line) {
            int middle = cvRound(a[line]);
            for (int span=0;span<8;++span) {
                int start = cvRound(b[span])+4, end = cvRound(b[span+1])-4;
                float profile[17]={};
                for(int y=start;y<=end;++y) {
                    const float *row=image.ptr<float>(y);
                    for(int i=0;i<17;++i) {
                        int column=middle+i-8;
                        if(column>=0 && column<image.cols) profile[i]+=row[column];
                    }
                }
                int peak=8;
                float best=0;
                for(int i=1;i<16;++i) {
                    float score=(profile[i]*2+profile[i-1]+profile[i+1])/(4*(end-start+1));
                    score *= 1.f - std::abs(i-8)*0.035f;
                    if(score>best) { peak=i; best=score; }
                }
                if(best<0.085f) continue;
                float sub = (profile[peak+1]-profile[peak-1]) /
                            std::max(0.001f,2*profile[peak]-profile[peak-1]-profile[peak+1])*0.5f;
                float location = middle+peak-8+std::clamp(sub,-0.5f,0.5f);
                result[line][span] = {location-a[line], std::min(1.f,best*3)};
            }
        }
        return result;
    }

    struct Line { float centre=0, tilt=0; };
    using Bundle = std::array<Line,9>;
    Bundle files{}, ranks{};

    static Bundle straighten(const Segments &lines, const Axis &a, const Axis &b, const Bundle &history, bool continuous, bool moving) {
        Bundle result{};
        for(int i=0;i<9;++i) {
            double intercept=0, tilt=0;
            int samples=0;
            for(auto edge:lines[i]) if(edge.strength>0) ++samples;
            for(int iteration=0;iteration<5;++iteration) {
                double sw=0.25, sx=0, sy=0, sxx=8000, sxy=0;
                for(int j=0;j<8;++j) {
                    const auto &edge=lines[i][j];
                    if(edge.strength<=0) continue;
                    double x=(b[j]+b[j+1])*0.5-144;
                    double residual=edge.offset-intercept-tilt*x;
                    double w=edge.strength/(1+residual*residual/4);
                    sw+=w;
                    sx+=w*x;
                    sy+=w*edge.offset;
                    sxx+=w*x*x;
                    sxy+=w*x*edge.offset;
                }
                tilt=std::clamp((sw*sxy-sx*sy)/(sw*sxx-sx*sx),-0.024,0.024);
                intercept=std::clamp((sy-tilt*sx)/sw,-3.0,3.0);
            }
            float support=std::min(samples/5.f,1.f);
            result[i]={a[i]+float(intercept)*support,float(tilt)*support};
        }
        double centre=0, pitch=0, angle=0, convergence=0;
        for(int i=0;i<9;++i) {
            centre+=result[i].centre/9.;
            pitch+=result[i].centre*(i-4)/60.;
            angle+=result[i].tilt/9.;
            convergence+=result[i].tilt*(i-4)/60.;
        }
        for(int i=0;i<9;++i) {
            auto &line=result[i];
            float expected=centre+pitch*(i-4);
            float slope=angle+convergence*(i-4);
            line.centre=expected+0.55f*std::clamp(line.centre-expected,-1.7f,1.7f);
            line.tilt=slope+0.35f*std::clamp(line.tilt-slope,-0.009f,0.009f);
            if(continuous) {
                float alpha=std::abs(line.centre-history[i].centre)>4 ? 0.8f : (moving ? 0.52f : 0.22f);
                line.centre=history[i].centre+alpha*(line.centre-history[i].centre);
                line.tilt=history[i].tilt+alpha*(line.tilt-history[i].tilt);
            }
        }
        return result;
    }

    static Point2f intersect(Line file, Line rank) {
        float x=(file.centre-144+file.tilt*(rank.centre-144))/(1-file.tilt*rank.tilt);
        return {x+144,rank.centre+rank.tilt*x};
    }

    static Points quad(const Points &points, int file, int row) {
        int i=row*9+file;
        return {points[i],points[i+1],points[i+10],points[i+9]};
    }

    NSArray *update(const Mat &gray, const Mat &mapping, const std::vector<Points> &tags,
                    NSDictionary *settings, NSMutableDictionary *fit, bool all) {
        double now=[settings[@"time"] doubleValue];
        bool known = [fit[@"source"] isEqual:@"grid"];
        if(mapping.empty() || !checkRange(mapping)) {
            stable=0;
            pixels.clear();
            return @[];
        }
        Mat plane=(Mat_<double>(3,3)<<step,0,base,0,step,base,0,0,1);
        Mat rectify=plane*mapping;
        Mat image, mask=Mat::zeros(288,288,CV_8U), vertical, horizontal;
        warpPerspective(gray,image,rectify,mask.size(),INTER_LINEAR,BORDER_REPLICATE);
        for (const auto &tag:tags) {
            Points target;
            perspectiveTransform(tag,target,rectify);
            std::vector<cv::Point> outline;
            for(auto p:target) outline.emplace_back(cvRound(std::clamp(p.x,-1024.f,1024.f)),
                                                    cvRound(std::clamp(p.y,-1024.f,1024.f)));
            fillConvexPoly(mask,outline,255);
        }
        dilate(mask,mask,Mat(),cv::Point(-1,-1),2);
        auto &model=BoundaryModel::shared();
        double begin=CACurrentMediaTime();
        bool learned=model.predict(image,vertical,horizontal);
        fit[@"inferenceMs"]=@((CACurrentMediaTime()-begin)*1000);
        fit[@"model"]=learned ? @"Core ML" : model.ready.load() ? @"gradient" : @"loading";
        Mat vx=likelihood(image,mask,vertical);
        Mat hy=likelihood(image.t(),mask.t(),horizontal);
        Axis x=spacing(vx,known), y=spacing(hy,known);
        auto v=measure(vx,x,y), h=measure(hy,y,x);
        bool continuous=now-last<0.45 && now>=last && measured==known && filtered.size()==81;
        bool moving=[fit[@"moving"] boolValue];
        files=straighten(v,x,y,files,continuous,moving);
        ranks=straighten(h,y,x,ranks,continuous,moving);
        Points nodes;
        double change=0;
        for(int r=0;r<=8;++r) for(int f=0;f<=8;++f) {
            Point2f point=intersect(files[f],ranks[r]);
            if(continuous) change+=norm(filtered[r*9+f]-point);
            nodes.push_back(point);
        }
        int strong=0, internal=0, represented=0, cells=0;
        NSMutableArray *confidence=[NSMutableArray arrayWithCapacity:144];
        for(bool vertical:{false,true}) {
            auto &lines=vertical ? v : h;
            const auto &axis=vertical ? x : y;
            for(int l=0;l<=8;++l) {
                int count=0;
                for(int j=0;j<8;++j) {
                    auto &edge=lines[l][j];
                    int idx=vertical ? j*9+l : l*9+j;
                    auto mid=(nodes[idx]+nodes[idx+(vertical ? 9 : 1)])*0.5f;
                    if(std::abs(axis[l]+edge.offset-(vertical ? mid.x : mid.y))>2.75f) edge.strength=0;
                    [confidence addObject:@(cvRound(edge.strength*100))];
                    if(edge.strength>0) ++count;
                }
                strong+=count;
                if(l>0 && l<8) {
                    internal+=count;
                    if(count>=3) ++represented;
                }
            }
        }
        Points projected;
        perspectiveTransform(nodes,projected,rectify.inv());
        for(int r=0;r<8;++r) for(int f=0;f<8;++f) {
            Points q=quad(projected,f,r);
            if(!isContourConvex(q) || contourArea(q)<4 || !checkRange(Mat(q))) {
                pixels.clear();
                stable=0;
                return @[];
            }
            if(h[r][f].strength && h[r+1][f].strength && v[f][r].strength && v[f+1][r].strength) ++cells;
        }
        pixels=std::move(projected);
        filtered=std::move(nodes);
        last=now;
        measured=known;
        bool corrected=all && internal>=70 && represented==14 && cells>=12;
        stable=corrected ? (continuous && change/81<2.0 ? std::min(stable+1,4) : 1) : 0;
        fit[@"corrected"]=@(stable>=3);
        fit[@"segments"]=@(strong);
        fit[@"cells"]=@(cells);
        fit[@"confidence"]=confidence;
        NSMutableArray *rows=[NSMutableArray arrayWithCapacity:9];
        for(int r=0;r<=8;++r) {
            auto start=pixels.begin()+r*9;
            [rows addObject:pairs(Points(start,start+9))];
        }
        return rows;
    }

    bool position(Point2f point, Point2f &xy, int &file, int &row) const {
        if(pixels.size()!=81) return false;
        for(int r=0;r<8;++r) for(int f=0;f<8;++f) {
            Points cell=quad(pixels,f,r);
            if(pointPolygonTest(cell,point,false)<0) continue;
            const Points unit={{0,0},{1,0},{1,1},{0,1}};
            Points uv;
            perspectiveTransform(Points{point},uv,getPerspectiveTransform(cell,unit));
            xy=Point2f(f,r)+uv[0];
            file=f; row=r;
            return true;
        }
        return false;
    }
};
