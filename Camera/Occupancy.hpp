#pragma once

struct Occupancy {
    struct Frame {
        Mat image;
        double time=0;
        NSString *stream=nil;
        uint64_t visible=0;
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
            return @{@"time":@(frame.time),@"stream":frame.stream,@"occupied":occupied,@"tone":tones,@"patterns":patterns};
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
        if (uv.empty()) cvtColor(y,rgb,COLOR_GRAY2RGB);
        else {
            Mat colour;
            for (auto &p:corners) p*=0.5;
            for (auto &p:dst) p*=0.5;
            warpPerspective(uv,colour,getPerspectiveTransform(corners,dst),cv::Size(250,250),
                            INTER_LINEAR,BORDER_CONSTANT,cv::Scalar(128,128));
            cvtColorTwoPlane(y,colour,rgb,COLOR_YUV2RGB_NV12);
        }
        if (visible==UINT64_MAX && [settings[@"reviewCrop"] boolValue]) {
            Mat board;
            cvtColor(rgb(cv::Rect(50,50,400,400)),board,COLOR_RGB2BGR);
            std::vector<uchar> jpeg;
            if (imencode(".jpg",board,jpeg,{IMWRITE_JPEG_QUALITY,90}) && jpeg.size()<72000)
                output[@"reviewCrop"]=[[NSData dataWithBytes:jpeg.data() length:jpeg.size()] base64EncodedStringWithOptions:0];
        }
        std::lock_guard<std::mutex> lock(state->guard);
        state->waiting=Frame{std::move(rgb),now,stream,visible};
        if (state->busy) return;
        state->busy=true;
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED,0), ^{
            state->run();
        });
    }
};
