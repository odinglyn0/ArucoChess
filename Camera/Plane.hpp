#pragma once

struct Plane {
    struct Mark { Points quad; int hits = 1; };
    std::map<int, Mark> marks;

    void learn(const std::map<int,Points> &extras, const Mat &mapping) {
        for (const auto &[id,quad] : extras) {
            Points current;
            perspectiveTransform(quad,current,mapping);
            if (!checkRange(Mat(current),true,nullptr,-16,24) || !isContourConvex(current)) continue;
            auto it=marks.find(id);
            if (it==marks.end()) {
                if (marks.size()<8) marks.emplace(id,Mark{current});
                continue;
            }
            auto &mark=it->second;
            if (norm(mark.quad,current,NORM_INF)>0.09) {
                if (mark.hits<4) mark=Mark{current};
                continue;
            }
            mark.hits=std::min(16,mark.hits+1);
            for (int j=0;j<4;++j) mark.quad[j]+=(current[j]-mark.quad[j])*(1.f/mark.hits);
        }
    }

    Mat recover(const Mat &gray, const Points &points, const Points &shape,
                const std::vector<int> &visible, const std::map<int,Points> &extras) const {
        if (shape.size()!=16) return {};
        Points src=points, dst;
        for (int i:visible) dst.insert(dst.end(),shape.begin()+4*i,shape.begin()+4*i+4);
        for (const auto &[id,mark]:marks) {
            auto found=extras.find(id);
            if (mark.hits<4 || found==extras.end()) continue;
            src.insert(src.end(),found->second.begin(),found->second.end());
            dst.insert(dst.end(),mark.quad.begin(),mark.quad.end());
        }
        if (src.size()<12 || src.size()==points.size()) return {};
        Mat mask;
        Mat map=findHomography(src,dst,RANSAC,0.065,mask);
        if (!validProjection(map,gray)) return {};
        Points kept, a, b;
        for (size_t i=0;i<src.size();i+=4) {
            if (countNonZero(mask.rowRange((int)i,(int)i+4))<3) continue;
            kept.push_back(centre(Points(dst.begin()+i,dst.begin()+i+4)));
            for (size_t j=i;j<i+4;++j) if (mask.at<uchar>((int)j)) {
                a.push_back(src[j]);
                b.push_back(dst[j]);
            }
        }
        if (kept.size()<3) return {};
        Points hull;
        convexHull(kept,hull);
        if (contourArea(hull)<4) return {};
        map=findHomography(a,b);
        return validProjection(map,gray) ? map : Mat();
    }

    NSArray *report(const std::map<int,Points> &extras, const Mat &mapping) const {
        NSMutableArray *out=[NSMutableArray array];
        for (const auto &[id,mark]:marks) {
            if (mark.hits<4) continue;
            Point2f p=centre(mark.quad);
            Points seen;
            if (!mapping.empty() && extras.count(id)) perspectiveTransform(extras.at(id),seen,mapping);
            bool active=!seen.empty() && norm(mark.quad,seen,NORM_INF)<0.12;
            [out addObject:@{@"id":@(id),@"x":@(p.x),@"y":@(p.y),@"visible":@(active)}];
        }
        return out;
    }
};

static void cameraPose(const Points &pixels, NSArray *k, const Mat &gray, NSMutableDictionary *fit) {
    if (k.count!=4 || pixels.size()!=81) return;
    double fx=[k[0] doubleValue], fy=[k[1] doubleValue];
    if (!(fx>0 && fy>0)) return;
    Matx33d K(fx,0,[k[2] doubleValue],0,fy,[k[3] doubleValue],0,0,1);
    std::vector<Point3f> board;
    for (int r=0;r<=8;++r) for (int c=0;c<=8;++c) board.emplace_back(c-4,r-4,0);
    Vec3d rotation,t;
    if (!solvePnP(board,pixels,K,noArray(),rotation,t)) return;
    Matx33d R;
    Rodrigues(rotation,R);
    Vec3d eye=-(R.t()*t);
    if (!(eye[2]<-0.25 && norm(eye)<200 && t[2]>0)) return;
    Points reprojection;
    projectPoints(board,rotation,t,K,noArray(),reprojection);
    double error=norm(reprojection,pixels)/9;
    if (!(error<0.015*gray.cols)) return;
    fit[@"angle"]=@(atan2(-eye[2],hypot(eye[0],eye[1]))*180/CV_PI);
    fit[@"scene"]=@{@"eye":@[@(eye[0]),@(-eye[2]),@(eye[1])],
        @"forward":@[@(R(2,0)),@(-R(2,2)),@(R(2,1))],
        @"up":@[@(-R(1,0)),@(R(1,2)),@(-R(1,1))],
        @"width":@(gray.cols/fx),@"height":@(gray.rows/fy),@"error":@(error)};
}
