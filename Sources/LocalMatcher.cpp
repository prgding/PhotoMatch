#include "LocalMatcher.h"
#include <algorithm>
#include <array>
#include <cmath>
#include <limits>
#include <vector>

namespace {
constexpr int MAX_GRID = 32;
constexpr float INF = 1e9f;
struct Sum { uint32_t r = 0, g = 0, b = 0; };
struct Color { float y = 0, u = 0, v = 0; };
struct Rect { float x, y, w, h; };
struct Scored { Rect rect; float loss; };
struct Metric { float total, color, structure; };

struct Integral {
    int w, h, stride;
    std::vector<Sum> sums;
    Integral(const uint8_t* pixels, int width, int height, int row)
        : w(width), h(height), stride(width + 1), sums(size_t(width+1)*(height+1)) {
        for (int y=1; y<=h; ++y) {
            const uint8_t* p = pixels + size_t(y-1)*row;
            Sum accum{};
            const auto* prev = sums.data() + size_t(y-1)*stride;
            auto* dest = sums.data() + size_t(y)*stride;
            for (int x=1; x<=w; ++x, p+=4) {
                accum.r += p[0]; accum.g += p[1]; accum.b += p[2];
                dest[x] = {prev[x].r + accum.r, prev[x].g + accum.g, prev[x].b + accum.b};
            }
        }
    }
    inline Color mean(int x0,int y0,int x1,int y1) const {
        const Sum& a=sums[size_t(y0)*stride+x0];
        const Sum& b=sums[size_t(y0)*stride+x1];
        const Sum& c=sums[size_t(y1)*stride+x0];
        const Sum& d=sums[size_t(y1)*stride+x1];
        const float inv=1.0f/float((x1-x0)*(y1-y0));
        // Subtract in signed arithmetic: unsigned intermediate sums may underflow.
        const float r=(int64_t(d.r)-b.r-c.r+a.r)*inv;
        const float g=(int64_t(d.g)-b.g-c.g+a.g)*inv;
        const float bl=(int64_t(d.b)-b.b-c.b+a.b)*inv;
        const float l=.299f*r+.587f*g+.114f*bl;
        return {l,r-l,bl-l};
    }
    void grid(Rect r,int n,Color* out) const {
        int xs[MAX_GRID+1], ys[MAX_GRID+1];
        for (int i=0; i<=n; ++i) {
            xs[i]=std::clamp(int(std::lround(r.x+r.w*i/n)),0,w);
            ys[i]=std::clamp(int(std::lround(r.y+r.h*i/n)),0,h);
        }
        for (int j=0;j<n;++j) {
            const int y0=std::min(ys[j],h-1), y1=std::min(h,std::max(y0+1,ys[j+1]));
            for (int i=0;i<n;++i) {
                const int x0=std::min(xs[i],w-1), x1=std::min(w,std::max(x0+1,xs[i+1]));
                out[j*n+i]=mean(x0,y0,x1,y1);
            }
        }
    }
};

struct Pattern {
    int n;
    std::array<Color,MAX_GRID*MAX_GRID> c{};
    std::array<float,MAX_GRID*MAX_GRID> weight{};
    float mass=0;
    Pattern(const Integral& image,int size):n(size) {
        image.grid({0,0,float(image.w),float(image.h)},n,c.data());
        for(int y=0;y<n;++y) for(int x=0;x<n;++x) {
            int i=y*n+x;
            float ex=std::min((x+.5f)/n,1-(x+.5f)/n);
            float ey=std::min((y+.5f)/n,1-(y+.5f)/n);
            // Rounded avatar corners and very thin screenshot borders are unreliable.
            float mask=(ex<.14f && ey<.14f) ? .14f : ((ex<.045f || ey<.045f) ? .72f:1.f);
            float edge=0;
            if(x>0) edge=std::max(edge,std::fabs(c[i].y-c[i-1].y));
            if(y>0) edge=std::max(edge,std::fabs(c[i].y-c[i-n].y));
            if(x+1<n) edge=std::max(edge,std::fabs(c[i].y-c[i+1].y));
            if(y+1<n) edge=std::max(edge,std::fabs(c[i].y-c[i+n].y));
            // Preserve the contribution of small contours in mostly uniform images.
            weight[i]=mask*(size>=8 ? 1.f+std::min(1.25f,edge/32.f) : 1.f);
            mass+=weight[i];
        }
    }
};

struct Query {
    float aspect;
    Pattern coarse, medium, fine, detail, micro;
    Query(const Integral& image):aspect(float(image.w)/image.h),
        coarse(image,4), medium(image,7), fine(image,12), detail(image,22), micro(image,32) {}
};

inline float colorError(const Color& a,const Color& b) {
    return std::fabs(a.y-b.y)*.88f+std::fabs(a.u-b.u)*.58f+std::fabs(a.v-b.v)*.58f;
}
inline float gradientError(const Color& a,const Color& b,const Color& q,const Color& r) {
    return std::fabs((a.y-b.y)-(q.y-r.y)) + .32f*(std::fabs((a.u-b.u)-(q.u-r.u))+std::fabs((a.v-b.v)-(q.v-r.v)));
}
Metric metric(const Integral& image, const Pattern& p, Rect rect, bool structure) {
    if(rect.w<1 || rect.h<1) return {INF,INF,INF};
    std::array<Color,MAX_GRID*MAX_GRID> samples;
    image.grid(rect,p.n,samples.data());
    const int n=p.n;
    float loss=0, qa=0, ca=0, qq=0, cc=0, qc=0;
    for(int i=0;i<n*n;++i) {
        const float w=p.weight[i];
        const auto& a=samples[i]; const auto& b=p.c[i];
        loss+=w*colorError(a,b);
        if(structure) {
            qa+=w*b.y; ca+=w*a.y; qq+=w*b.y*b.y; cc+=w*a.y*a.y; qc+=w*b.y*a.y;
        }
    }
    const float color=loss/p.mass;
    if(!structure) return {color,color,0};
    float gd=0, gm=0;
    for(int y=0;y<n;++y) for(int x=0;x<n;++x) {
        const int i=y*n+x;
        if(x+1<n){
            const float w=std::min(p.weight[i],p.weight[i+1]);
            gd+=w*gradientError(samples[i],samples[i+1],p.c[i],p.c[i+1]); gm+=w;
        }
        if(y+1<n){
            const float w=std::min(p.weight[i],p.weight[i+n]);
            gd+=w*gradientError(samples[i],samples[i+n],p.c[i],p.c[i+n]); gm+=w;
        }
    }
    const float qvar=std::max(0.f,qq/p.mass-(qa/p.mass)*(qa/p.mass));
    const float cvar=std::max(0.f,cc/p.mass-(ca/p.mass)*(ca/p.mass));
    float corr=0;
    if(qvar>2 && cvar>2) corr=std::clamp((qc/p.mass-(qa/p.mass)*(ca/p.mass))/std::sqrt(qvar*cvar),-1.f,1.f);
    else if(qvar<=2 && cvar<=2) corr=1;
    const float spatial=gd/std::max(1.f,gm);
    const float contrast=(1.f-corr)*std::min(22.f,std::sqrt(qvar)*.63f);
    const float structLoss=.66f*spatial+contrast;
    return {color+structLoss,color,structLoss};
}
inline Rect fit(float cx,float cy,float width,float aspect,int w,int h) {
    float maxW=std::min(float(w),float(h)*aspect);
    width=std::clamp(width,std::min(maxW,9.f),maxW);
    float height=width/aspect;
    return {std::clamp(cx-width*.5f,0.f,std::max(0.f,w-width)),
            std::clamp(cy-height*.5f,0.f,std::max(0.f,h-height)),width,height};
}
inline float centerX(Rect r){return r.x+r.w*.5f;}
inline float centerY(Rect r){return r.y+r.h*.5f;}
bool sameSeed(Rect a,Rect b) {
    return std::fabs(centerX(a)-centerX(b))<.15f*std::min(a.w,b.w) &&
           std::fabs(centerY(a)-centerY(b))<.15f*std::min(a.h,b.h) &&
           std::fabs(std::log(a.w/b.w))<.12f;
}
void keep(std::vector<Scored>& items,Scored candidate,size_t count) {
    if(items.size()>=count && candidate.loss>=items.back().loss) return;
    for(auto it=items.begin();it!=items.end();++it) {
        if(sameSeed(it->rect,candidate.rect)){
            if(it->loss<=candidate.loss) return;
            items.erase(it); break;
        }
    }
    auto at=std::lower_bound(items.begin(),items.end(),candidate,[](const Scored&a,const Scored&b){return a.loss<b.loss;});
    items.insert(at,candidate);
    if(items.size()>count) items.pop_back();
}
Scored local(const Integral& image,const Pattern& p,Rect origin,float stepXY,float stepScale,bool flexAspect=false) {
    Scored best{origin,metric(image,p,origin,true).total};
    float ar=origin.w/origin.h;
    for(int s=-1;s<=1;++s) {
        float newW=origin.w*std::exp(stepScale*s);
        for(int dy=-1;dy<=1;++dy) for(int dx=-1;dx<=1;++dx) {
            if(s==0 && dx==0 && dy==0) continue;
            Rect r=fit(centerX(origin)+dx*stepXY*origin.w,centerY(origin)+dy*stepXY*origin.h,newW,ar,image.w,image.h);
            float d=metric(image,p,r,true).total;
            if(d<best.loss) best={r,d};
        }
    }
    if(flexAspect) {
        for(int a : {-1,1}) {
            Rect r=fit(centerX(best.rect),centerY(best.rect),best.rect.w,best.rect.w/best.rect.h*std::exp(a*stepScale*.55f),image.w,image.h);
            float d=metric(image,p,r,true).total;
            if(d<best.loss) best={r,d};
        }
    }
    return best;
}
LMMatch result(const Integral& im,Rect r,Metric m) {
    return {m.total,100.f*std::exp(-m.total/28.f),r.x/im.w,r.y/im.h,r.w/im.w,r.h/im.h,m.color,m.structure};
}
LMMatch invalid(){return {INF,0,0,0,1,1,INF,INF};}

LMMatch scan(const Query&q,const Integral& im) {
    const float maxW=std::min(float(im.w),float(im.h)*q.aspect);
    const float maxH=maxW/q.aspect;
    std::vector<Scored> global, seeds;
    const float scales[]={1.f,.84f,.70f,.59f,.49f,.41f,.34f,.28f,.23f,.19f,.155f};
    for(float scale:scales) {
        float w=maxW*scale,h=maxH*scale;
        if(std::min(w,h)<9 && scale!=1) continue;
        float dx=std::max(0.f,im.w-w),dy=std::max(0.f,im.h-h);
        float stepX=std::max(2.f,w*.23f),stepY=std::max(2.f,h*.23f);
        int nx=std::max(0,int(std::ceil(dx/stepX))), ny=std::max(0,int(std::ceil(dy/stepY)));
        // Bound work on extreme panoramas and tiny crops.
        if((nx+1)*(ny+1)>850){
            const float f=std::sqrt(float((nx+1)*(ny+1))/850.f);
            nx=std::max(1,int(nx/f)); ny=std::max(1,int(ny/f));
        }
        std::vector<Scored> perScale;
        for(int j=0;j<=ny;++j) for(int i=0;i<=nx;++i) {
            Rect r{nx?dx*i/nx:0,ny?dy*j/ny:0,w,h};
            float d=metric(im,q.coarse,r,false).total;
            keep(perScale,{r,d},2);
            keep(global,{r,d},10);
        }
        for(auto s:perScale) seeds.push_back(s);
    }
    for(auto s:global) {
        bool exists=false; for(auto r:seeds) if(sameSeed(s.rect,r.rect)){exists=true;break;}
        if(!exists) seeds.push_back(s);
    }
    if(seeds.empty()) return invalid();
    // Evaluate the whole-image case as well, covering a slightly stretched reference.
    seeds.push_back({{0,0,float(im.w),float(im.h)},0});
    std::vector<Scored> middle;
    for(const auto& seed:seeds) {
        auto best=local(im,q.medium,seed.rect,.115f,.105f);
        keep(middle,best,4);
    }
    Scored best{{0,0,float(im.w),float(im.h)},INF};
    for(auto m:middle) {
        auto v=local(im,q.fine,m.rect,.061f,.065f);
        v=local(im,q.fine,v.rect,.026f,.030f);
        v=local(im,q.fine,v.rect,.012f,.014f);
        if(v.loss<best.loss) best=v;
    }
    return result(im,best.rect,metric(im,q.fine,best.rect,true));
}
LMMatch refine(const Query&q,const Integral& im,LMMatch previous) {
    Rect r{previous.x*im.w,previous.y*im.h,previous.width*im.w,previous.height*im.h};
    if(!std::isfinite(previous.loss) || previous.loss>=INF || r.w<4 || r.h<4) {
        previous=scan(q,im); r={previous.x*im.w,previous.y*im.h,previous.width*im.w,previous.height*im.h};
    }
    auto b=local(im,q.fine,r,.05f,.05f,true);
    b=local(im,q.detail,b.rect,.025f,.028f,true);
    b=local(im,q.detail,b.rect,.012f,.013f,true);
    b=local(im,q.detail,b.rect,.006f,.007f,true);
    b=local(im,q.detail,b.rect,.003f,.0035f,true);
    auto d=metric(im,q.detail,b.rect,true);
    auto m=metric(im,q.micro,b.rect,true);
    // Balance layout and fine structural evidence; less sensitive to thumbnail/JPEG noise.
    Metric combined{.62f*d.total+.38f*m.total,.62f*d.color+.38f*m.color,.62f*d.structure+.38f*m.structure};
    return result(im,b.rect,combined);
}
}
extern "C" void* lm_create_query(const uint8_t* rgba,int width,int height,int row) {
    if(!rgba || width<=0 || height<=0 || row<width*4 || width>4096 || height>4096) return nullptr;
    try{return new Query(Integral(rgba,width,height,row));}catch(...){return nullptr;}
}
extern "C" void lm_destroy_query(void* q){delete static_cast<Query*>(q);}
extern "C" LMMatch lm_scan(const void* q,const uint8_t* rgba,int width,int height,int row) {
    if(!q || !rgba || width<=0 || height<=0 || row<width*4 || width>4096 || height>4096) return invalid();
    try{return scan(*static_cast<const Query*>(q),Integral(rgba,width,height,row));}catch(...){return invalid();}
}
extern "C" LMMatch lm_refine(const void* q,const uint8_t* rgba,int width,int height,int row,LMMatch previous) {
    if(!q || !rgba || width<=0 || height<=0 || row<width*4 || width>4096 || height>4096) return invalid();
    try{return refine(*static_cast<const Query*>(q),Integral(rgba,width,height,row),previous);}catch(...){return invalid();}
}
