#pragma once

struct Occupancy {
    struct Worker {
        std::mutex guard;
        bool busy=false;
        NSDictionary *result=nil;
        MLModel *model=nil;

        NSDictionary *predict(const Mat &image, double now, NSString *revision) {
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
                    }
                    id<MLFeatureProvider> prediction=[model predictionFromFeatures:input error:nil];
                    MLMultiArray *logits=[prediction featureValueForName:@"logits"].multiArrayValue;
                    if (logits.count!=16 || logits.shape.count!=2) return nil;
                    for (int i=0;i<8;++i) {
                        double difference=[logits[@[@(i),@0]] doubleValue]-[logits[@[@(i),@1]] doubleValue];
                        if (!std::isfinite(difference)) return nil;
                        [occupied addObject:@(1/(1+exp(difference)))];
                    }
                }
            }
            return @{@"time":@(now),@"revision":revision,@"occupied":occupied,@"tone":tones};
        }
    };

    std::shared_ptr<Worker> worker=std::make_shared<Worker>();
    double next=0, after=-1;

    void update(const Mat &gray, const Mat &uv, const Points &grid, NSDictionary *settings,
                NSMutableDictionary *output, bool anchored) {
        double now=[settings[@"time"] doubleValue];
        NSString *revision=settings[@"revision"];
        bool full=anchored && grid.size()==81 && std::all_of(grid.begin(),grid.end(),[&](Point2f p) {
            return p.x>=0 && p.y>=0 && p.x<gray.cols && p.y<gray.rows;
        });
        if (!full || [settings[@"moving"] boolValue]) {
            output[@"paused"]=full ? @"Hold steady" : @"Show the full board";
            after=now;
            return;
        }
        auto state=worker;
        std::lock_guard<std::mutex> lock(state->guard);
        if (state->result) {
            double time=[state->result[@"time"] doubleValue];
            if (time>after && now-time<0.8 && [revision isEqual:state->result[@"revision"]]) {
                if (state->result[@"occupied"]) output[@"sample"]=state->result;
                else output[@"paused"]=@"Occupancy model unavailable";
            }
            state->result=nil;
        }
        if (state->busy || now<next) return;
        next=now+[settings[@"interval"] doubleValue];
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
        state->busy=true;
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED,0), ^{
            @autoreleasepool {
                NSDictionary *sample=nil;
                try { sample=state->predict(rgb,now,revision); } catch (const cv::Exception &) {}
                std::lock_guard<std::mutex> done(state->guard);
                state->result=sample ?: @{@"time":@(now),@"revision":revision};
                state->busy=false;
            }
        });
    }
};
