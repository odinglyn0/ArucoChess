#pragma once

struct Occupancy {
    struct Frame {
        Mat image;
        double time=0;
        NSString *stream=nil;
        uint64_t visible=0;
        NSArray *obscured=nil;
        bool transitional=false;
        bool canLearn=false;
    };

    struct Worker {
        std::mutex guard;
        bool busy=false;
        Frame waiting;
        NSMutableArray *results=[NSMutableArray array];
        MLModel *model=nil;

        NSDictionary *predict(const Frame &frame) {
            const Mat &image=frame.image;
            if (!model) {
                NSURL *url=[NSBundle.mainBundle URLForResource:@"Occupancy" withExtension:@"mlmodelc"];
                if (!url) return nil;
                MLModelConfiguration *config=[MLModelConfiguration new];
                config.computeUnits=MLComputeUnitsAll;
                model=[MLModel modelWithContentsOfURL:url configuration:config error:nil];
                if (!model) return nil;
            }
            MLMultiArray *array=[[MLMultiArray alloc] initWithShape:@[@8,@3,@100,@100]
                dataType:MLMultiArrayDataTypeFloat32 error:nil];
            if (!array) return nil;
            MLDictionaryFeatureProvider *input=[[MLDictionaryFeatureProvider alloc]
                initWithDictionary:@{@"tiles":[MLFeatureValue featureValueWithMultiArray:array]} error:nil];
            if (!input) return nil;
            std::vector<Mat> planes;
            split(image,planes);
            const double mu[]={0.485,0.456,0.406}, sigma[]={0.229,0.224,0.225};
            for (int c=0;c<3;++c) planes[c].convertTo(planes[c],CV_32F,1/(255*sigma[c]),-mu[c]/sigma[c]);
            Mat luma;
            cvtColor(image,luma,COLOR_RGB2GRAY);
            NSMutableArray *patterns=[NSMutableArray arrayWithCapacity:64];
            NSMutableArray *occupied=[NSMutableArray array], *tones=[NSMutableArray array];
            for (int row=0;row<8;++row) {
                @autoreleasepool {
                    for (int col=0;col<8;++col) {
                        auto rect=cv::Rect(25+50*col,25+50*row,100,100);
                        for (int c=0;c<3;++c) {
                            Mat tile(100,100,CV_32F,(float *)array.dataPointer+(col*3+c)*10000);
                            planes[c](rect).copyTo(tile);
                        }
                        auto core=cv::Rect(rect.x+36,rect.y+36,28,28);
                        [tones addObject:@(mean(luma(core))[0]/255)];
                        Mat tile;
                        resize(luma(cv::Rect(rect.x+32,rect.y+32,36,36)),tile,cv::Size(6,6),0,0,INTER_AREA);
                        [patterns addObject:[NSData dataWithBytes:tile.data length:tile.total()]];
                    }
                    id<MLFeatureProvider> prediction=[model predictionFromFeatures:input error:nil];
                    MLMultiArray *logits=[prediction featureValueForName:@"logits"].multiArrayValue;
                    if (logits.count!=16 || logits.shape.count!=2) return nil;
                    for (int i=0;i<8;++i) {
                        double difference=[logits[@[@(i),@0]] doubleValue]-[logits[@[@(i),@1]] doubleValue];
                        if (!std::isfinite(difference)) return nil;
                        bool visible=frame.visible & (uint64_t(1) << (row*8+i));
                        [occupied addObject:@(visible ? 1/(1+exp(difference)) : 0.5)];
                    }
                }
            }
            return @{@"time":@(frame.time),@"stream":frame.stream,@"occupied":occupied,@"tone":tones,@"patterns":patterns,@"obscured":frame.obscured,@"transitional":@(frame.transitional),@"canLearn":@(frame.canLearn)};
        }

        void run() {
            while (true) {
                @autoreleasepool {
                    Frame frame;
                    {
                        std::lock_guard<std::mutex> lock(guard);
                        if (waiting.image.empty()) {
                            busy=false;
                            return;
                        }
                        frame=std::move(waiting);
                    }
                    NSDictionary *sample=nil;
                    try { sample=predict(frame); } catch (const cv::Exception &) {}
                    std::lock_guard<std::mutex> lock(guard);
                    [results addObject:sample ?: @{@"time":@(frame.time),@"stream":frame.stream}];
                }
            }
        }
    };

    std::shared_ptr<Worker> worker=std::make_shared<Worker>();

    Mat normal, luminance;
    double savedAt=0, normalLevel=0;
    NSString *savedStream=nil;

    bool compose(Mat &rgb, const Mat &raw, double now, NSString *stream, NSMutableDictionary *output) {
        if (normal.empty() || ![savedStream isEqual:stream] || now-savedAt>1.3 || now<=savedAt) return false;
        Mat a,b;
        auto inner=cv::Rect(50,50,400,400);
        resize(luminance(inner),a,cv::Size(48,48),0,0,INTER_AREA);
        resize(raw(inner),b,cv::Size(48,48),0,0,INTER_AREA);
        double level=mean(b)[0];
        if (level>normalLevel*0.55) return false;
        Mat mismatch;
        bitwise_xor(a>normalLevel,b>level,mismatch);
        for (int i=0;i<64;i++) {
            auto patch=cv::Rect(i%8*6+1,i/8*6+1,4,4);
            if (countNonZero(mismatch(patch))>=9 && countNonZero(a(patch)>230)<5) {
                output[@"fusionRejected"]=@(i);
                normal.release();
                return false;
            }
        }
        NSMutableArray *recovered=[NSMutableArray array];
        Mat weight=Mat::zeros(raw.size(),CV_8U);
        for (int i=0;i<64;i++) {
            auto square=cv::Rect(50+i%8*50,50+i/8*50,50,50);
            auto centre=cv::Rect(square.x+10,square.y+10,30,30);
            if (countNonZero(luminance(centre)>=247)<108 || countNonZero(raw(centre)>=247)>180) continue;
            [recovered addObject:@(i)];
            auto region=cv::Rect(square.x-10,square.y-10,70,70);
            weight(region).setTo(255,luminance(region)>215);
        }
        if (!recovered.count) return false;
        for (int i=0;i<64;i++) {
            auto centre=cv::Rect(60+i%8*50,60+i/8*50,30,30);
            if (countNonZero(luminance(centre)>=247)>=315 && ![recovered containsObject:@(i)]) return false;
        }
        GaussianBlur(weight,weight,cv::Size(11,11),2.5);
        Mat composite=normal.clone();
        for (int row=50;row<450;row++) {
            auto dst=composite.ptr<Vec3b>(row);
            auto src=rgb.ptr<Vec3b>(row);
            auto w=weight.ptr<uchar>(row);
            auto y=raw.ptr<uchar>(row);
            for (int x=50;x<450;x++) {
                if (!w[x]) continue;
                float alpha=w[x]/255.f;
                for (int c=0;c<3;c++) {
                    float detail=src[x][c]+0.72f*(y[x]-src[x][c]);
                    dst[x][c]=saturate_cast<uchar>(dst[x][c]+alpha*(detail-dst[x][c]));
                }
            }
        }
        rgb=composite;
        output[@"fused"]=recovered;
        output[@"baseSeq"]=@(static_cast<long long>(savedAt*1000));
        return true;
    }

    void update(const Mat &gray, const Mat &uv, const Points &grid, NSDictionary *settings,
                NSMutableDictionary *output, bool anchored) {
        double now=[settings[@"time"] doubleValue];
        NSString *stream=settings[@"stream"];
        auto state=worker;
        {
            std::lock_guard<std::mutex> lock(state->guard);
            NSMutableArray *samples=[NSMutableArray array];
            for (NSDictionary *sample in state->results) {
                double age=now-[sample[@"time"] doubleValue];
                if (age<0 || age>=0.8 || ![stream isEqual:sample[@"stream"]]) continue;
                if (sample[@"occupied"]) [samples addObject:sample];
                else output[@"paused"]=@"Occupancy model unavailable";
            }
            [state->results removeAllObjects];
            if (samples.count) output[@"samples"]=samples;
        }
        if (!anchored || grid.size()!=81 || [settings[@"moving"] boolValue]) {
            output[@"paused"]=anchored ? @"Hold steady" : @"Looking for board";
            return;
        }
        uint64_t visible=0;
        Rect2f bounds(0,0,gray.cols,gray.rows);
        for (int i=0;i<64;++i) {
            int k=i+i/8;
            if (bounds.contains(grid[k]) && bounds.contains(grid[k+1]) &&
                bounds.contains(grid[k+9]) && bounds.contains(grid[k+10]))
                visible |= uint64_t(1) << i;
        }
        if (!visible) {
            output[@"paused"]=@"Show the board";
            return;
        }
        Points corners={grid[0],grid[8],grid[80],grid[72]};
        Points dst={{50,50},{450,50},{450,450},{50,450}};
        Mat warp=getPerspectiveTransform(corners,dst);
        Mat y,rgb;
        warpPerspective(gray,y,warp,cv::Size(500,500));
        bool allVisible=visible==UINT64_MAX;
        bool full=[settings[@"fullRange"] boolValue];
        if (!uv.empty() && !full) y.convertTo(y,CV_8U,255.0/219,-16*255.0/219);
        bool bracket=[settings[@"bracket"] boolValue];
        Mat raw=y.clone();
        double worst=0, peak=0;
        NSMutableArray *obscured=[NSMutableArray array];
        for (int i=0;i<64;i++) {
            if (!(visible & (uint64_t(1)<<i))) continue;
            Mat centre=y(cv::Rect(60+50*(i%8),60+50*(i/8),30,30));
            double clipped=countNonZero(centre>=247)/900.0;
            worst=std::max(worst,clipped);
            peak=std::max(peak,mean(centre)[0]);
            if (clipped>=0.35) {
                visible &= ~(uint64_t(1)<<i);
                [obscured addObject:@(i)];
            }
        }
        output[@"boardGlare"]=@(worst);
        output[@"peakLuma"]=@(peak);
        output[@"obscured"]=obscured;
        double level=mean(y(cv::Rect(50,50,400,400)))[0];
        output[@"boardLuma"]=@(level);
        if (allVisible && level<107) {
            Mat light;
            blur(y,light,cv::Size(101,101),cv::Point(-1,-1),BORDER_REFLECT);
            double gain=std::min(3.8,110/std::max(1.0,level));
            Mat lut(256,256,CV_8U);
            for (int local=0;local<256;local++) {
                double veil=std::max(0.0,local-level-18);
                double scale=std::min(gain,110/std::max(1.0,local-18.0-0.65*veil));
                for (int v=0;v<256;v++) {
                    double diffuse=std::max(0.0,v-0.65*veil)*scale;
                    double tone=diffuse<=185 ? diffuse : 185+70*(diffuse-185)/(70+diffuse-185);
                    lut.at<uchar>(local,v)=saturate_cast<uchar>(tone);
                }
            }
            for (int row=0;row<y.rows;row++) {
                uchar *pixels=y.ptr<uchar>(row);
                const uchar *base=light.ptr<uchar>(row);
                for (int x=0;x<y.cols;x++) pixels[x]=lut.at<uchar>(base[x],pixels[x]);
            }
        }
        if (uv.empty()) cvtColor(y,rgb,COLOR_GRAY2RGB);
        else {
            Mat colour;
            for (auto &p:corners) p*=0.5;
            for (auto &p:dst) p*=0.5;
            warpPerspective(uv,colour,getPerspectiveTransform(corners,dst),cv::Size(250,250),
                            INTER_LINEAR,BORDER_CONSTANT,cv::Scalar(128,128));
            y.convertTo(y,CV_8U,219.0/255,16);
            if (full) colour.convertTo(colour,CV_8U,224.0/255,128*(1-224.0/255));
            cvtColorTwoPlane(y,colour,rgb,COLOR_YUV2RGB_NV12);
        }
        if (allVisible && !bracket && ![settings[@"settling"] boolValue] && worst>=0.12 && level>=78) {
            normal=rgb.clone();
            luminance=raw;
            savedStream=stream;
            savedAt=now;
            normalLevel=level;
            output[@"bracketReady"]=@YES;
        }
        if (bracket) {
            output[@"bracket"]=@YES;
            if (allVisible && !compose(rgb,raw,now,stream,output) && level < normalLevel*0.75)
                output[@"exposureTransition"]=@YES;
        }
        if ([settings[@"settling"] boolValue] && level<normalLevel*0.75)
            output[@"exposureTransition"]=@YES;
        if (!output[@"exposureTransition"] && allVisible && ([settings[@"reviewCrop"] boolValue] || (output[@"fused"] && [settings[@"reviewEnabled"] boolValue]))) {
            Mat board;
            cvtColor(rgb(cv::Rect(50,50,400,400)),board,COLOR_RGB2BGR);
            std::vector<uchar> jpeg;
            if (imencode(".jpg",board,jpeg,{IMWRITE_JPEG_QUALITY,90}) && jpeg.size()<72000)
                output[@"reviewCrop"]=[[NSData dataWithBytes:jpeg.data() length:jpeg.size()] base64EncodedStringWithOptions:0];
        }
        std::lock_guard<std::mutex> lock(state->guard);
        state->waiting=Frame{std::move(rgb),now,stream,visible,obscured,[output[@"exposureTransition"] boolValue]!=NO,
                             [output[@"seen"] intValue]>=3};
        if (state->busy) return;
        state->busy=true;
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED,0), ^{
            state->run();
        });
    }
};
