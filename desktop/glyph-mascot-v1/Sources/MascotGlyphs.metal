#include <metal_stdlib>
using namespace metal;
constant float TAU = 6.2831853071795864769;
struct GlyphInstance { float4 atlasRect; float4 ink; float4 material; float4 source; uint4 identity; };
struct Uniforms {
    float4x4 viewProjection;
    float4x4 rotation;
    float4 body; // time, growth, formation, glyphSize
    float4 params; // distance, alignment, switchTime, bornSize
    uint4 mode; // shape, previousShape, glyphCount, seed
    float4 wordSeeds; // current reduced material/time phases; no per-glyph CPU updates.
    float4 wordTime1; float4 wordTime2; float4 wordTime3; float4 wordTime4;
    float4 previousWordSeeds; float4 previousWordTime1; float4 previousWordTime2; float4 previousWordTime3; float4 previousWordTime4;
    float4 styleParams; // x: inkStyle (0=sumiDark, 1=chalkLight, 2=accentColor), y: showOutline (0/1), z: gridU, w: gridV
    float4 accentColor; // rgb: accent color, w: morphDurationSeconds
    float4 juiceParams; // x: feedBoost, y: sleepFactor, z: touchGlow, w: flowPhase
    uint4 meshFlags;    // x: customActive, y: customSampleCount, z: prevCustomActive, w: prevSampleCount
    float4 atmosphereParams; // x: kind (0=none, 1=rain, 2=snow, 3=meteor, 4=petals, 5=steam), y: intensity
};
struct MeshVertex { float4 position; float4 normal; };
struct SurfaceSample { float4 position; float4 normal; float4 tangentU; float4 tangentV; };
struct Frame { float3 p, u, v; };
uint hashUnit(uint x) { x=(x^(x>>16))*0x21f0aaad; x=(x^(x>>15))*0x735a2d97; return x^(x>>15); }
float randomUnit(uint x) { return float(hashUnit(x))/4294967296.0; }
float seedPhase(uint seed,uint salt) { return randomUnit(seed+salt)*TAU; }
void shear(thread Frame &f,uint axis,float angle,float derivative) {
    uint i=(axis+1)%3,j=(axis+2)%3; float c=cos(angle),s=sin(angle);
    float x=c*f.p[i]-s*f.p[j],y=s*f.p[i]+c*f.p[j];
    float ux=c*f.u[i]-s*f.u[j]-y*derivative*f.u[axis],uy=s*f.u[i]+c*f.u[j]+x*derivative*f.u[axis];
    float vx=c*f.v[i]-s*f.v[j]-y*derivative*f.v[axis],vy=s*f.v[i]+c*f.v[j]+x*derivative*f.v[axis];
    f.p[i]=x;f.p[j]=y;f.u[i]=ux;f.u[j]=uy;f.v[i]=vx;f.v[j]=vy;
}
Frame sphere(float2 ab,float t,uint seed) {
    float a=ab.x*TAU,y=2*ab.y-1,r=sqrt(max(0.0,1-y*y)),c=cos(a),s=sin(a);
    Frame f={float3(r*c,y,r*s),float3(-s,0,c),float3(y*c,-r,y*s)};
    float q=2.4*f.p.y+.075*t+seedPhase(seed,71);
    shear(f,1,.13*t+.65*sin(q),1.56*cos(q));
    q=2.8*f.p.x-.063*t+seedPhase(seed,119);shear(f,0,.5*sin(q),1.4*cos(q));
    q=2.6*f.p.z+.043*t+seedPhase(seed,213);shear(f,2,.4*sin(q),1.04*cos(q));
    return f;
}
Frame cube(float2 ab,float t,uint seed) {
    Frame f=sphere(ab,t,seed); float3 p2=f.p*f.p,p4=p2*p2,p8=p4*p4,p11=p8*p2*f.p;
    float sum=dot(f.p,p11),m=pow(sum,1.0/12.0);
    f.u=(f.u-f.p*(dot(f.u,p11)/sum))/m;f.v=(f.v-f.p*(dot(f.v,p11)/sum))/m;f.p/=m;return f;
}
Frame mobiusMap(float u,float w,float t) {
    float a=2*u-.09*t,b=3*u+.071*t,theta=u+.22*sin(a)+.08*sin(b);
    float r=1.25+.23*cos(2*u+.11*t)+.10*sin(3*u-.073*t);
    float twist=u/2+.65*sin(u-.13*t)+.22*sin(3*u+.071*t)+.3*sin(.091*t),width=1+.18*sin(2*u-.1*t);
    float cw=cos(twist),sw=sin(twist),ct=cos(theta),st=sin(theta),radial=r+w*width*cw,sy=.84+.07*sin(.069*t);
    Frame f;
    f.p=float3(radial*ct,radial*st*sy,w*width*sw+.22*sin(2*u+.083*t)+.12*cos(3*u-.097*t));
    float thetaU=1+.44*cos(a)+.24*cos(b),rU=-.46*sin(2*u+.11*t)+.3*cos(3*u-.073*t);
    float twistU=.5+.65*cos(u-.13*t)+.66*cos(3*u+.071*t),widthU=.36*cos(2*u-.1*t);
    float radialU=rU+w*(widthU*cw-width*sw*twistU);
    f.u=float3(radialU*ct-radial*st*thetaU,(radialU*st+radial*ct*thetaU)*sy,w*(widthU*sw+width*cw*twistU)+.44*cos(2*u+.083*t)-.36*sin(3*u-.097*t));
    f.v=float3(width*cw*ct,width*cw*st*sy,width*sw);return f;
}
float3 wordPoint(uint shape,float u,float v,float t,uint part,float4 wa,float4 wb,float4 wc,float4 wd,float4 we) {
    float a=u*TAU,c=cos(a),s=sin(a),b=M_PI_F*v;
    if(shape==4 || shape==11) {
        float q=(v-.62)/.26,k=(v-.015)/.065;
        float radius=shape==4?.28+.63*exp(-q*q)+.16*exp(-k*k):.18+.75*pow(abs(2*v-1),1.35);
        float wave=1+.035*sin(3*a+4*v+wa.w);
        return float3(radius*c*wave,1.3-2.6*v,radius*s*wave);
    }
    if(shape==6) {
        float r=sqrt(max(0.0,1-v))*(1.02+.35*cos(5*a));
        float cup=.24*r*r+.10*cos(5*a+wd.x)*r;
        return float3(r*c,r*s,cup+.08*sin(wd.y+2*a)*r);
    }
    if(shape==7) {
        if(part<2)return float3(.07*sin(b)*c,.85*cos(b),.06*sin(b)*s);
        float side=part%2==0?-1.0:1.0,r=sqrt(max(0.0,1-v)),wing=.68+.23*sin(a)-.2*cos(2*a);
        float x=side*(.025+r*wing*(1+c)*.74),y=r*s*(1.05+.19*s);
        float flap=.24*sin(wc.x)+.10*sin(wd.z);
        return float3(x*cos(flap),y,abs(x)*sin(flap)+.07*r*sin(3*a+wd.w));
    }
    if(shape==8) {
        if(part<9) {
            float layer=float(part%3),top=1.4-layer*.53,rise=sqrt(max(0.0,v));
            float r=(.57+.2*layer)*(.012+.988*rise),ripple=1+.025*sin(a*5+wb.z+v);
            return float3(r*c*ripple,top-.95*rise,r*s*ripple);
        }
        return float3(.14*c,-.65-.8*v,.14*s);
    }
    if(shape==9) {
        float angle=fract(u)*TAU,sector=floor(angle/(M_PI_F/5)),f=angle-sector*M_PI_F/5;
        bool odd=uint(sector)%2!=0;float r0=odd?.53:1.2,r1=odd?1.2:.53;
        float radial=r0*r1*sin(M_PI_F/5)/(r1*sin(M_PI_F/5-f)+r0*sin(f));
        float height=1-2*v,r=sqrt(max(0.0,1-height*height)),z=.20*height;
        return float3(radial*r*sin(a),radial*r*cos(a),z*(1+.07*sin(wa.w)));
    }
    if(shape==10) {
        float turn=v*TAU*2.2+.10*sin(wd.w),radius=.66+.08*sin(v*TAU+we.y),q=radius+.13*c;
        return float3(q*cos(turn),1.35-2.7*v+.13*s,q*sin(turn));
    }
    if(shape==12) {
        if(part<6) {float r=.72*sin(b);return float3(r*c,.72*cos(b),r*s);}
        float r=1.05+v*.45,tilt=.38+.045*sin(we.x);
        return float3(r*c,r*s*sin(tilt),r*s*cos(tilt));
    }
    if(shape==3) {
        if(part<7) {float r=pow(max(0.0,sin(b)),.35);return float3(.20*c*r,1.6-2.28*v,.065*s*r);}
        if(part<9)return float3(.64-1.28*v,-.65+.10*c,.10*s);
        return float3(.10*c,-.72-.68*v,.10*s);
    }
    // Authored jellyfish: 24 bell patches, then 8 lagged tube arms.
    float phase=wb.x,pulse=pow(.5+.5*sin(phase),2.0);
    float bob=.055*sin(wb.y)+.015*sin(wa.w);
    if(part<24) {
        float y=1-v*.97;
        float r=sqrt(max(0.0,1-y*y))*(1-.10*pulse)*(1+.015*v*v*sin(8*a+wb.z));
        return float3(r*c,.1+.9*y*(1+.065*pulse)+bob-.025*v*v*pulse,r*s);
    }
    float arm=float(part-24),angle=arm*TAU/8;
    float rootY=.127+.001755*pulse+bob-.025*pulse;
    float y=rootY-v*(1.65+.05*sin(phase-v*1.8)),lag=pow(v,1.25);
    float bend=lag*(.16*sin(v*5+wb.w+arm*.77)+.045*sin(wc.x+arm*1.13+v*7));
    float radius=.017+.014*(1-v);
    float r=(sqrt(1-.03*.03)+.10*v)*(1-.10*pow(1-v,2.0)*pulse)*(1+.015*sin(8*angle+wb.z));
    return float3(r*cos(angle)+bend+radius*c,y,r*sin(angle)+lag*.14*sin(v*4+wc.y+arm*.63)+radius*s);
}
Frame wordPointFrame(uint shape,float u,float v,float t,uint part,float4 wa,float4 wb,float4 wc,float4 wd,float4 we) {
    // Float-stable central differences on the same authored patch. Keep V
    // inside the valid chart near a pole; Double TS uses a fixed 1e-5 step.
    const float hu=.0001;
    float hv=min(.0001,min(v,1-v));
    Frame f;
    f.p=wordPoint(shape,u,v,t,part,wa,wb,wc,wd,we);
    if(shape==7) {
        // Analytic differential of the unchanged authored butterfly patch.
        // A finite difference loses the tiny perpendicular component where
        // the two wing coordinates meet. The chart is singular at u=.5 when
        // the wing undulation phase also vanishes.
        float a=u*TAU,c=cos(a),s=sin(a),b=M_PI_F*v;
        // Exact authored seam values prevent Float sin(pi) residue from
        // inventing a normal for the wing chart when its undulation phase also vanishes.
        if(u==.5){c=-1;s=0;}
        if(part<2) {
            f.u=float3(-.07*sin(b)*s,0,.06*sin(b)*c)*TAU;
            f.v=float3(.07*cos(b)*c,-.85*sin(b),.06*cos(b)*s)*M_PI_F;
        } else {
            float side=part%2==0?-1.0:1.0,r=sqrt(1-v),rv=-.5/r;
            float wing=.68+.23*s-.2*cos(2*a),wingA=.23*c+.4*(u==.5?0.0:sin(2*a));
            float bx=.74*wing*(1+c),bxA=.74*(wingA*(1+c)-wing*s);
            float by=s*(1.05+.19*s),byA=c*(1.05+.38*s);
            float flap=.24*sin(wc.x)+.10*sin(wd.z),cf=cos(flap),sf=sin(flap);
            float xu=side*r*bxA*TAU,xv=side*rv*bx,yu=r*byA*TAU,yv=rv*by;
            float q=3*a+wd.w,qs=u==.5?-sin(wd.w):sin(q),qc=u==.5?-cos(wd.w):cos(q);
            f.u=float3(xu*cf,yu,side*xu*sf+.21*r*qc*TAU);
            f.v=float3(xv*cf,yv,side*xv*sf+.07*rv*qs);
        }
        return f;
    }
    f.u=(wordPoint(shape,u+hu,v,t,part,wa,wb,wc,wd,we)-wordPoint(shape,u-hu,v,t,part,wa,wb,wc,wd,we))/(2*hu);
    f.v=(wordPoint(shape,u,v+hv,t,part,wa,wb,wc,wd,we)-wordPoint(shape,u,v-hv,t,part,wa,wb,wc,wd,we))/(2*hv);
    if(shape==3 && part>=7 && part<9)f.v=-f.v;
    return f;
}
Frame wordFrame(uint shape,float2 ab,float t,uint glyphID,float4 wa,float4 wb,float4 wc,float4 wd,float4 we) {
    uint part=glyphID%(shape==5?32:shape==7?20:10);
    // Authored surfaces are periodic in u. Keep the chart small enough for
    // Float finite differences after a long time; mathematical positions match.
    float u=fract(ab.x+wa.x+.055*sin(ab.y*TAU+wa.y));
    float v=clamp(ab.y+.065*sin(M_PI_F*ab.y)*sin(ab.x*TAU+wa.z),.00001,.99999);
    return wordPointFrame(shape,u,v,t,part,wa,wb,wc,wd,we);
}
Frame surface(uint shape,float2 ab,float t,uint seed,uint glyphID,float4 wa,float4 wb,float4 wc,float4 wd,float4 we) {
    if(shape==0)return sphere(ab,t,seed);if(shape==1)return cube(ab,t,seed);
    if(shape>=3)return wordFrame(shape,ab,t,glyphID,wa,wb,wc,wd,we);
    float q=2*ab.y-1,p=seedPhase(seed,43),base=ab.x*TAU*2+t*.13;
    float u=base+.48*q*sin(base/2+t*.061+p)+.19*sin(2*base-t*.071+p);
    float drift=.35*sin(u/2+t*.09+p)+.12*sin(1.5*u-t*.057+p);
    return mobiusMap(u,.47*(q+drift)/(1+q*drift),t);
}
Frame normalizeFrame(Frame f) {
    f.u=normalize(f.u); f.v-=f.u*dot(f.u,f.v);
    if(length_squared(f.v)<1e-20) {float3 a=abs(f.u.x)<.8?float3(1,0,0):float3(0,1,0);f.v=a-f.u*dot(f.u,a);}
    f.v=normalize(f.v);return f;
}
// Direct authored rest surfaces + original LBS weights. Included in Glyphs.metal
// by the reproducible source assembly script; no runtime include resolution.
struct CreatureUniforms { float4x4 matrices[18]; float4 currentPhase; float4 previousPhase; uint4 counts; };
float3 creatureEllipsoid(float u,float v,float3 center,float3 radius) {
    float a=u*TAU,b=acos(clamp(1-2*v,-1.0,1.0)),r=sin(b);
    return center+radius*float3(r*cos(a),cos(b),r*sin(a));
}
float3 creatureTriangle(float u,float v,float2 a,float2 b,float2 c,float z) {
    float q=fract(u)*3;uint i=uint(floor(q));float f=q-float(i),r=sqrt(max(0.0,v));
    float2 p=i==0?a:i==1?b:c,next=i==0?b:i==1?c:a,center=(a+b+c)/3;
    return float3(center+(p+(next-p)*f-center)*r,z);
}
float3 creatureRest(uint shape,float u,float v,uint part) {
    float a=u*TAU,c=cos(a),s=sin(a),b=M_PI_F*v;part%=64;
    if(shape==13) {
        if(part<45)return creatureEllipsoid(u,v,float3(.1,0,0),float3(.94,.45,.29));
        if(part<58)return creatureTriangle(u,v,float2(-.68,0),float2(-1.36,.64),float2(-1.36,-.64),part%2?.055:-.055);
        return float3(.15-.65*v,.33+.43*sin(b)*abs(c),.065*s*sin(b));
    }
    if(shape==14) {
        if(part<16)return creatureEllipsoid(u,v,float3(0,-.03,0),float3(.27,.58,.25));
        if(part<24)return creatureEllipsoid(u,v,float3(0,.61,0),float3(.23,.25,.23));
        if(part<28)return float3(.075*c*(1-v),.66+.075*s*(1-v),.22+.31*v);
        if(part>=58)return creatureTriangle(u,v,float2(-.19,-.49),float2(.19,-.49),float2(0,-1.01),part%2?.047:-.047);
        float3 p=creatureTriangle(u,v,float2(.18,.23),float2(1.42,.52),float2(.55,-.25),.05*sin(a));p.x*=part%2?1.0:-1.0;return p;
    }
    if(part>=58)return creatureEllipsoid(u,v,float3(.49,1.14,.08),float3(.28,.20,.23));
    float q=v*TAU*1.3,r=.115+.035*(1-v);
    return float3(.51*cos(q)+r*c,1.1-2.30*v,.18*sin(q)+r*s);
}
float creatureSmooth(float x) {float q=clamp(x,0.0,1.0);return q*q*(3-2*q);}
void creatureWeights(uint shape,uint part,float v,float3 p,thread uint3 &indices,thread float3 &weights) {
    indices=uint3(0);weights=float3(1,0,0);
    if(shape==14) {
        if(part>=16 && part<28){indices.x=1;return;}
        if(part>=58){indices.y=6;weights.y=creatureSmooth((-p.y-.42)/.25);weights.x=1-weights.y;return;}
        if(part>=28){uint shoulder=part%2?4:2;float a=creatureSmooth((abs(p.x)-.13)/.30),tip=creatureSmooth((abs(p.x)-.64)/.45);indices=uint3(0,shoulder,shoulder+1);weights=float3(1-a,a*(1-tip),a*tip);}
    } else if(shape==13) {
        const float anchors[4]={.35,-.20,-.68,-1.18};uint i=p.x>=-.20?0:p.x>=-.68?1:2;indices=uint3(i,i+1,0);weights.y=creatureSmooth((anchors[i]-p.x)/(anchors[i]-anchors[i+1]));weights.x=1-weights.y;
    } else if(part<58) {
        float at=clamp(v,0.0,1.0)*8;uint i=min(7u,uint(floor(at)));indices=uint3(i,i+1,0);weights.y=creatureSmooth(at-float(i));weights.x=1-weights.y;
    }
}
float3 creaturePoint(uint shape,float u,float v,uint part,constant float4x4 *palette) {
    float3 p=creatureRest(shape,u,v,part);uint3 indices;float3 weights;creatureWeights(shape,part,v,p,indices,weights);
    float3 out=float3(0);for(uint j=0;j<3;j++){if(weights[j]!=0)out+=weights[j]*(palette[indices[j]]*float4(p,1)).xyz;}return out;
}
Frame creatureEllipsoidFrame(float u,float v,float3 center,float3 radius) {
    float a=u*TAU,h=1-2*v,r=sqrt(max(0.0,1-h*h)),c=cos(a),s=sin(a);
    Frame f={creatureEllipsoid(u,v,center,radius),radius*float3(-r*s,0,r*c)*TAU,radius*float3(2*h/r*c,-2,2*h/r*s)};return f;
}
Frame creatureTriangleFrame(float u,float v,float2 a,float2 b,float2 c,float z) {
    const float2 points[3]={a,b,c};float q=fract(u)*3;uint i=uint(floor(q));float f=q-float(i),r=sqrt(v);
    float2 center=(a+b+c)/3,edge=points[i]+(points[(i+1)%3]-points[i])*f,slope=(points[(i+1)%3]-points[i])*3;
    // Match the original central-u chart across triangle seams, h=1e-5.
    const float h=.00001,scaled=3*h;
    if(f<scaled){float2 before=(points[i]-points[(i+2)%3])*3;float blend=(f+scaled)/(2*scaled);slope=mix(before,slope,blend);}
    else if(f>1-scaled){float2 after=(points[(i+2)%3]-points[(i+1)%3])*3;float blend=(f-(1-scaled))/(2*scaled);slope=mix(slope,after,blend);}
    Frame out={creatureTriangle(u,v,a,b,c,z),float3(slope*r,0),float3((edge-center)/(2*r),0)};return out;
}
Frame creatureRestFrame(uint shape,float u,float v,uint part) {
    float a=u*TAU,c=cos(a),s=sin(a),b=M_PI_F*v;part%=64;Frame f;
    if(shape==13) {
        if(part<45)return creatureEllipsoidFrame(u,v,float3(.1,0,0),float3(.94,.45,.29));
        if(part<58)return creatureTriangleFrame(u,v,float2(-.68,0),float2(-1.36,.64),float2(-1.36,-.64),part%2?.055:-.055);
        float absDerivative=-s*(c>=0?1.0:-1.0)*TAU;
        if(abs(c)<TAU*.00001)absDerivative=(abs(cos(a+TAU*.00001))-abs(cos(a-TAU*.00001)))/.00002;
        f={creatureRest(shape,u,v,part),float3(0,.43*sin(b)*absDerivative,.065*c*sin(b)*TAU),float3(-.65,.43*cos(b)*abs(c)*M_PI_F,.065*s*cos(b)*M_PI_F)};return f;
    }
    if(shape==14) {
        if(part<16)return creatureEllipsoidFrame(u,v,float3(0,-.03,0),float3(.27,.58,.25));
        if(part<24)return creatureEllipsoidFrame(u,v,float3(0,.61,0),float3(.23,.25,.23));
        if(part<28){f={creatureRest(shape,u,v,part),float3(-.075*s*(1-v),.075*c*(1-v),0)*TAU,float3(-.075*c,-.075*s,.31)};return f;}
        if(part>=58)return creatureTriangleFrame(u,v,float2(-.19,-.49),float2(.19,-.49),float2(0,-1.01),part%2?.047:-.047);
        f=creatureTriangleFrame(u,v,float2(.18,.23),float2(1.42,.52),float2(.55,-.25),.05*sin(a));
        float side=part%2?1.0:-1.0;f.p.x*=side;f.u.x*=side;f.v.x*=side;f.u.z=.05*cos(a)*TAU;return f;
    }
    if(part>=58)return creatureEllipsoidFrame(u,v,float3(.49,1.14,.08),float3(.28,.20,.23));
    float q=v*TAU*1.3,r=.115+.035*(1-v);
    f={creatureRest(shape,u,v,part),float3(-r*s,0,r*c)*TAU,float3(-.51*sin(q)*TAU*1.3-.035*c,-2.3,.18*cos(q)*TAU*1.3-.035*s)};return f;
}
float creatureSmoothDerivative(float x) {if(x<=0 || x>=1)return 0;return 6*x*(1-x);}
Frame creaturePointFrame(uint shape,float u,float v,uint part,constant float4x4 *palette) {
    Frame rest=creatureRestFrame(shape,u,v,part);uint3 indices;float3 weights;creatureWeights(shape,part,v,rest.p,indices,weights);
    float3 wu=float3(0),wv=float3(0);
    if(shape==13) {
        const float anchors[4]={.35,-.20,-.68,-1.18};uint i=rest.p.x>=-.20?0:rest.p.x>=-.68?1:2;
        float d=anchors[i]-anchors[i+1],derivative=-creatureSmoothDerivative((anchors[i]-rest.p.x)/d)/d;
        wu=float3(-1,1,0)*(derivative*rest.u.x);wv=float3(-1,1,0)*(derivative*rest.v.x);
    } else if(shape==14) {
        if(part>=58){float derivative=-creatureSmoothDerivative((-rest.p.y-.42)/.25)/.25;wu=float3(-1,1,0)*(derivative*rest.u.y);wv=float3(-1,1,0)*(derivative*rest.v.y);}
        else if(part>=28){float d=abs(rest.p.x),sign=rest.p.x>=0?1.0:-1.0,a=creatureSmooth((d-.13)/.30),tip=creatureSmooth((d-.64)/.45),ap=creatureSmoothDerivative((d-.13)/.30)/.30*sign,tp=creatureSmoothDerivative((d-.64)/.45)/.45*sign;float3 derivative=float3(-ap,ap*(1-tip)-a*tp,ap*tip+a*tp);wu=derivative*rest.u.x;wv=derivative*rest.v.x;}
    } else if(part<58 && v>0 && v<1) {float at=v*8;uint i=min(7u,uint(floor(at)));wv=float3(-1,1,0)*(8*creatureSmoothDerivative(at-float(i)));}
    Frame f={creaturePoint(shape,u,v,part,palette),float3(0),float3(0)};
    for(uint j=0;j<3;j++){float3 posed=(palette[indices[j]]*float4(rest.p,1)).xyz;f.u+=weights[j]*(palette[indices[j]]*float4(rest.u,0)).xyz+wu[j]*posed;f.v+=weights[j]*(palette[indices[j]]*float4(rest.v,0)).xyz+wv[j]*posed;}
    if(length_squared(f.u)<1e-18)f.u=float3(1,0,0);if(length_squared(f.v)<1e-18)f.v=float3(0,1,0);return f;
}
Frame creatureFrame(uint shape,float2 ab,uint id,float4 phase,constant float4x4 *palette) {
    float u=fract(ab.x+phase.x+.045*sin(ab.y*TAU+phase.y));
    float v=clamp(ab.y+.055*sin(M_PI_F*ab.y)*sin(ab.x*TAU+phase.z),.00001,.99999);
    return creaturePointFrame(shape,u,v,id%64,palette);
}


Frame evaluatePartFrame(uint shape, float u, float v, float t, uint seed, uint part, float4 wa, float4 wb, float4 wc, float4 wd, float4 we, constant float4x4 *palette) {
    if (shape == 0) return sphere(float2(u, v), t, seed);
    if (shape == 1) return cube(float2(u, v), t, seed);
    if (shape == 2) return mobiusMap(u * TAU * 2.0 + t * 0.13, (v * 2.0 - 1.0) * 0.47, t);
    if (shape >= 13) return creaturePointFrame(shape, u, clamp(v, 0.002, 0.998), part, palette);
    return wordPointFrame(shape, u, clamp(v, 0.002, 0.998), t, part, wa, wb, wc, wd, we);
}

struct SilhouetteRaster {
    float4 position [[position]];
    float3 viewPos;
    float3 viewNormal;
    float ao;
};

struct ShadowRaster {
    float4 position [[position]];
    float2 uv;
};

vertex ShadowRaster groundShadowVertex(uint vertexID [[vertex_id]], constant Uniforms &u [[buffer(0)]]) {
    const float2 corners[6] = {
        float2(-1.0, -1.0), float2(1.0, -1.0), float2(-1.0, 1.0),
        float2(1.0, -1.0), float2(1.0, 1.0), float2(-1.0, 1.0)
    };
    float2 q = corners[vertexID % 6u];
    float3 pLocal = float3(q.x * 1.28, -1.22, q.y * 1.28) * u.body.y * max(0.35, u.body.z);
    float3 worldP = (u.rotation * float4(pLocal, 1.0)).xyz;
    ShadowRaster out;
    out.position = u.viewProjection * float4(worldP, 1.0);
    out.uv = q;
    return out;
}

fragment float4 groundShadowFragment(ShadowRaster r [[stage_in]], constant Uniforms &u [[buffer(0)]]) {
    float d = length(r.uv);
    if (d > 1.0) discard_fragment();
    float falloff = exp(-d * d * 3.8) * smoothstep(1.0, 0.20, d);
    float sleepDim = mix(1.0, 0.65, u.juiceParams.y);
    if (u.styleParams.x < 0.5) {
        return float4(0.06, 0.08, 0.14, falloff * 0.22 * sleepDim);
    }
    return float4(0.01, 0.015, 0.03, falloff * 0.42 * sleepDim);
}

float3 applyJuiceDeform(float3 pos, float t, constant Uniforms &u) {
    float breath = 1.0 + 0.012 * sin(t * 1.3);
    float feed = u.juiceParams.x;
    float gulp = 1.0 + feed * 0.045 * sin(t * 9.0);
    pos *= breath * gulp;

    float sleep = u.juiceParams.y;
    float sleepCurl = mix(1.0, 0.88, sleep);
    float sleepBreath = 1.0 + sleep * 0.02 * sin(t * 1.1);
    pos *= float3(sleepCurl * sleepBreath, sleepCurl * 0.94 * sleepBreath, sleepCurl * sleepBreath);
    pos.y -= sleep * 0.12;
    return pos;
}

vertex SilhouetteRaster silhouetteVertex(
    uint vertexID [[vertex_id]],
    uint instanceID [[instance_id]],
    constant Uniforms &u [[buffer(0)]],
    constant CreatureUniforms &rig [[buffer(2)]],
    const device uint *partIds [[buffer(3)]]
) {
    uint cols = max(4u, uint(u.styleParams.z));
    uint rows = max(4u, uint(u.styleParams.w));
    uint cell = vertexID / 6;
    uint corner = vertexID % 6;
    uint col = cell % cols;
    uint row = cell / cols;
    const uint2 triCorners[6] = { uint2(0,0), uint2(1,0), uint2(0,1), uint2(1,0), uint2(1,1), uint2(0,1) };
    uint2 ij = uint2(col, row) + triCorners[corner];
    float uu = float(ij.x) / float(cols);
    float vv = mix(0.004, 0.996, float(ij.y) / float(rows));
    uint part = partIds[instanceID];

    float t = u.body.x;
    Frame f = evaluatePartFrame(u.mode.x, uu, vv, t, u.mode.w, part, u.wordSeeds, u.wordTime1, u.wordTime2, u.wordTime3, u.wordTime4, rig.matrices);
    f = normalizeFrame(f);
    float3 pos = f.p * u.body.z * (u.mode.x == 0 ? 1.2 : 1.0);

    float morphDur = max(0.5, u.accentColor.w);
    float blend = smoothstep(0.0, morphDur, t - u.params.z);
    if (blend < 1.0 && u.mode.x != u.mode.y) {
        Frame pf = evaluatePartFrame(u.mode.y, uu, vv, u.params.z, u.mode.w, part, u.previousWordSeeds, u.previousWordTime1, u.previousWordTime2, u.previousWordTime3, u.previousWordTime4, rig.matrices + 9);
        float3 ppos = pf.p * u.body.z * (u.mode.y == 0 ? 1.2 : 1.0);
        pos = mix(ppos, pos, blend);
    }

    pos = applyJuiceDeform(pos, t, u);

    float3 worldCenter = (u.rotation * float4(pos * u.body.y, 1.0)).xyz;
    float3 worldNormal = normalize((u.rotation * float4(cross(f.u, f.v), 0.0)).xyz);
    float3 viewPos = worldCenter + float3(0.0, 0.0, -u.params.x);

    SilhouetteRaster out;
    out.position = u.viewProjection * float4(worldCenter, 1.0);
    out.viewPos = viewPos;
    out.viewNormal = worldNormal;
    out.ao = 1.0;
    return out;
}

vertex SilhouetteRaster meshSilhouetteVertex(
    uint vertexID [[vertex_id]],
    constant Uniforms &u [[buffer(0)]],
    const device MeshVertex *verts [[buffer(1)]]
) {
    MeshVertex mv = verts[vertexID];
    float t = u.body.x;
    float morphDur = max(0.5, u.accentColor.w);
    float popDur = min(morphDur, 6.0);
    float blend = smoothstep(0.0, popDur, max(0.0, t - u.params.z));
    float morphPop = mix(0.90, 1.0, blend);
    float3 pos = mv.position.xyz * u.body.z * morphPop;
    pos = applyJuiceDeform(pos, t, u);
    float3 nrm = length(mv.normal.xyz) > 1e-5 ? normalize(mv.normal.xyz) : float3(0.0, 1.0, 0.0);

    float3 worldCenter = (u.rotation * float4(pos * u.body.y, 1.0)).xyz;
    float3 worldNormal = normalize((u.rotation * float4(nrm, 0.0)).xyz);
    float3 viewPos = worldCenter + float3(0.0, 0.0, -u.params.x);

    SilhouetteRaster out;
    out.position = u.viewProjection * float4(worldCenter, 1.0);
    out.viewPos = viewPos;
    out.viewNormal = worldNormal;
    out.ao = clamp(mv.normal.w > 0.01 ? mv.normal.w : 1.0, 0.22, 1.0);
    return out;
}

fragment float4 silhouetteFragment(SilhouetteRaster r [[stage_in]], constant Uniforms &u [[buffer(0)]]) {
    if (u.styleParams.y < 0.5) discard_fragment();
    float3 n = normalize(r.viewNormal);
    float3 v = normalize(-r.viewPos);
    if (dot(n, v) < 0.0) n = -n;
    float ndotv = clamp(dot(n, v), 0.0, 1.0);
    float rim = pow(1.0 - ndotv, 2.2);
    float sleepDim = mix(1.0, 0.65, u.juiceParams.y);
    float edge = smoothstep(0.32, 0.78, rim);

    // Gooch cool-to-warm directional shading + SDF AO + fwidth interior crease cues
    float3 keyDir = normalize(float3(-0.55, 0.72, 0.42));
    float3 fillDir = normalize(float3(0.65, -0.30, 0.50));
    float goochT = clamp(0.5 + 0.5 * dot(n, keyDir), 0.0, 1.0);
    float fillT = clamp(0.5 + 0.5 * dot(n, fillDir), 0.0, 1.0);
    float ao = clamp(r.ao, 0.22, 1.0);
    float crease = smoothstep(0.14, 0.52, length(dfdx(n)) + length(dfdy(n)));

    // u.styleParams.y: 0=off, 1=softVeil, 2=autoAdaptive (veil + morph/touch rim), 3=alwaysOn
    float morphDur = max(0.5, u.accentColor.w);
    float sinceSwitch = max(0.0, u.body.x - u.params.z);
    float veilFade = (morphDur > 4.0) ? smoothstep(0.0, morphDur * 0.35, sinceSwitch) : 1.0;

    float rimWeight = 0.0;
    if (u.styleParams.y >= 2.5) {
        rimWeight = 1.0;
    } else if (u.styleParams.y >= 1.5) {
        float morphReveal;
        if (morphDur <= 4.0) {
            morphReveal = 1.0 - smoothstep(0.6, 3.2, sinceSwitch);
        } else {
            float p = sinceSwitch / morphDur;
            morphReveal = smoothstep(0.18, 0.65, p) * (1.0 - smoothstep(0.75, 1.18, p)) * 0.52;
        }
        rimWeight = clamp(max(morphReveal, u.juiceParams.z), 0.0, 1.0);
    }
    float rimFactor = edge * rimWeight;

    if (u.styleParams.x < 0.5) {
        // Light desktop: translucent slate-to-warm mist + crease lines so dark sumi typography stays crisp hero
        float3 coolShadow = float3(0.14, 0.19, 0.28);
        float3 warmLit = float3(0.46, 0.44, 0.40);
        float3 shadedBase = mix(coolShadow, warmLit, pow(goochT, 0.9)) * mix(0.45, 1.0, ao);
        shadedBase = mix(shadedBase, float3(0.06, 0.08, 0.13), crease * 0.50);
        float baseAlpha = clamp(mix(0.05, 0.16, (1.0 - goochT) * 0.65 + (1.0 - ao) * 0.55) + crease * 0.12, 0.05, 0.28);
        float3 rimCol = mix(float3(0.08, 0.10, 0.14), u.accentColor.rgb * 0.65, u.juiceParams.z * 0.55);
        float3 col = mix(shadedBase, rimCol, rimFactor);
        float alpha = mix(baseAlpha, 0.46, rimFactor) * sleepDim * veilFade;
        return float4(col, alpha);
    }

    // Dark/busy desktop: deep smoked translucent obsidian so luminous white/ice-blue glyphs pop strongly
    float3 coolShadow = float3(0.015, 0.022, 0.045);
    float3 warmLit = mix(float3(0.10, 0.12, 0.17), u.accentColor.rgb * 0.22 + float3(0.06), u.styleParams.x >= 1.5 ? 0.55 : 0.20);
    float3 shadedBase = mix(coolShadow, warmLit, pow(goochT, 0.90)) * mix(0.35, 1.0, ao) + float3(0.015, 0.02, 0.04) * fillT * ao;
    float3 creaseCol = mix(float3(0.36, 0.42, 0.54), u.accentColor.rgb, 0.35);
    shadedBase = mix(shadedBase, creaseCol, crease * 0.30 * ao);
    float baseAlpha = clamp(mix(0.14, 0.28, (1.0 - goochT) * 0.55 + (1.0 - ao) * 0.45) + crease * 0.10, 0.12, 0.36);
    float3 rimCol = clamp(mix(float3(0.92, 0.95, 1.0), u.accentColor.rgb, u.styleParams.x >= 1.5 ? 0.65 : 0.30 * u.juiceParams.z) * sleepDim, 0.0, 1.0);
    float3 col = mix(shadedBase * sleepDim, rimCol, rimFactor);
    float alpha = mix(baseAlpha, 0.64, rimFactor) * sleepDim * veilFade;
    return float4(col, alpha);
}

Frame contourChainFrame(uint shape, float2 ab, float t, uint seed, uint glyphID, float4 wa, float4 wb, float4 wc, float4 wd, float4 we, constant float4x4 *palette) {
    float march = fract(ab.x + t * 0.065);
    if (shape == 0 || shape == 1) {
        float2 ring = (glyphID % 2 == 0) ? float2(march, 0.5) : float2(0.25, clamp(march, 0.02, 0.98));
        return shape == 0 ? sphere(ring, t, seed) : cube(ring, t, seed);
    }
    if (shape == 2) {
        float side = (glyphID % 2 == 0) ? 0.43 : -0.43;
        return mobiusMap(march * TAU * 2.0 + t * 0.13, side, t);
    }
    if (shape >= 13) {
        uint part = glyphID % 64;
        float vEdge = (shape == 14 && part >= 28 && part < 58) ? 0.94 : (shape == 13 && part >= 45 && part < 58) ? 0.94 : 0.5;
        return creaturePointFrame(shape, march, vEdge, part, palette);
    }
    uint part = glyphID % (shape == 5 ? 32 : shape == 7 ? 20 : 10);
    float vEdge = (shape == 5 && part < 24) ? 0.94 : (shape == 5 && part >= 24) ? clamp(march, 0.04, 0.96)
        : (shape == 7 && part >= 2) ? 0.08
        : (shape == 6 || shape == 8) ? 0.93
        : (shape == 12 && part >= 6) ? 0.94
        : 0.5;
    float uEdge = (shape == 5 && part >= 24) ? 0.0 : march;
    return wordPointFrame(shape, uEdge, vEdge, t, part, wa, wb, wc, wd, we);
}

struct Raster { float4 position [[position]]; float2 uv; float3 ink; float light; float isContour; };
vertex Raster glyphVertex(
    uint vertexID [[vertex_id]],
    uint instanceID [[instance_id]],
    constant Uniforms &u [[buffer(0)]],
    const device GlyphInstance *instances [[buffer(1)]],
    constant CreatureUniforms &rig [[buffer(2)]],
    const device SurfaceSample *customSamples [[buffer(3)]],
    const device SurfaceSample *prevCustomSamples [[buffer(4)]]
) {
    const float2 quad[6] = { float2(-.5,-.5), float2(.5,-.5), float2(-.5,.5), float2(.5,-.5), float2(.5,.5), float2(-.5,.5) };
    GlyphInstance g = instances[instanceID];
    float t = u.body.x, age = t - g.material.z;
    bool isContour = (g.identity.w & 1u) != 0u;

    uint atmoKind = uint(u.atmosphereParams.x + 0.5);
    bool isAtmoGlyph = (atmoKind != 0u) && (g.identity.x > 0u) && ((g.identity.x % 7u) == 0u) && (u.mode.z > 24u) && (u.body.z > 0.35);
    if (isAtmoGlyph) {
        float r1 = randomUnit(g.identity.x * 2654435761u + 11u);
        float r2 = randomUnit(g.identity.x * 1597334677u + 37u);
        float r3 = randomUnit(g.identity.x * 3266489917u + 73u);
        float speed = (atmoKind == 1u) ? 0.58 : (atmoKind == 3u) ? 0.72 : (atmoKind == 2u) ? 0.16 : 0.24;
        float cyc = fract(t * speed + r1);
        float atmoFade = smoothstep(0.0, 0.18, cyc) * (1.0 - smoothstep(0.76, 1.0, cyc));
        float3 localP;
        float3 atmoTint = float3(1.0);
        float2 aspectScale = float2(0.86, 0.86);

        if (atmoKind == 1u) {
            // Slanted falling rain glyphs
            localP = float3((r2 - 0.5) * 2.4 - 0.45 * (cyc - 0.5), 1.55 - 3.0 * cyc, (r3 - 0.5) * 2.1);
            aspectScale = float2(0.72, 1.15);
            atmoTint = (u.styleParams.x < 0.5) ? float3(0.14, 0.24, 0.38) : float3(0.74, 0.88, 1.0);
        } else if (atmoKind == 2u) {
            // Drifting gentle snow glyphs
            float sway = sin(t * 1.1 + r1 * TAU) * 0.18;
            localP = float3((r2 - 0.5) * 2.4 + sway, 1.50 - 2.85 * cyc, (r3 - 0.5) * 2.2 + cos(t * 0.9 + r2 * TAU) * 0.14);
            aspectScale = float2(0.80, 0.80);
            atmoTint = (u.styleParams.x < 0.5) ? float3(0.24, 0.30, 0.40) : float3(0.95, 0.98, 1.0);
        } else if (atmoKind == 3u) {
            // Diagonal meteor / comet wake trailing upward-right behind diving meteor
            float spread = (r2 - 0.5) * (0.28 + 0.65 * cyc);
            localP = float3(-0.15 + 1.65 * cyc + spread, -0.10 + 1.55 * cyc + (r3 - 0.5) * 0.42, (r3 - 0.5) * 0.85);
            aspectScale = float2(0.84, 0.84);
            atmoTint = mix(float3(1.0, 0.84, 0.36), float3(0.95, 0.36, 0.18), cyc);
        } else if (atmoKind == 4u) {
            // Fluttering blossom petals / leaves across diagonal breeze
            localP = float3(-1.35 + 2.70 * cyc, 1.25 - 2.45 * cyc + sin(t * 1.6 + r1 * TAU) * 0.16, (r3 - 0.5) * 2.0);
            aspectScale = float2(0.84, 0.84);
            atmoTint = mix(u.accentColor.rgb, float3(1.0, 0.78, 0.88), 0.45);
        } else {
            // Curling steam / aroma rising gently above the silhouette
            float curl = sin(t * 1.4 + r1 * TAU + cyc * 3.0) * 0.16;
            localP = float3((r2 - 0.5) * 0.95 + curl, 0.42 + 1.18 * cyc, (r3 - 0.5) * 0.95 + cos(t * 1.1 + r2 * TAU) * 0.12);
            aspectScale = float2(0.82, 0.82);
            atmoTint = (u.styleParams.x < 0.5) ? float3(0.22, 0.28, 0.36) : mix(float3(0.86, 0.93, 1.0), u.accentColor.rgb, 0.28);
        }

        float3 worldP = (u.rotation * float4(localP * u.body.y * 0.85, 1.0)).xyz;
        float2 qAtmo = quad[vertexID] * u.body.w * aspectScale * u.body.y;
        float3 offset = float3(qAtmo.x, qAtmo.y, 0.0);
        Raster out;
        out.position = u.viewProjection * float4(worldP + offset, 1.0);
        out.uv = g.atlasRect.xy + float2(quad[vertexID].x + .5, .5 - quad[vertexID].y) * g.atlasRect.zw;
        out.ink = atmoTint;
        out.light = clamp(atmoFade * 0.82 * u.atmosphereParams.y * mix(1.0, 0.55, u.juiceParams.y), 0.0, 1.0);
        out.isContour = 0.0;
        return out;
    }

    Frame f;
    float gapFade = 1.0;
    float glyphAO = 1.0;
    if (u.meshFlags.x != 0u && u.meshFlags.y > 0u) {
        uint sampleCount = u.meshFlags.y;
        uint baseIdx = g.identity.x % sampleCount;
        SurfaceSample s0 = customSamples[baseIdx];
        uint bandStart = uint(max(0.0, s0.position.w + 0.5));
        uint bandLen = max(1u, uint(s0.normal.w + 0.5));
        if (bandStart < sampleCount && bandStart + bandLen <= sampleCount && baseIdx >= bandStart && baseIdx < bandStart + bandLen) {
            float adv = max(0.0, u.juiceParams.w * 0.9);
            uint hop = uint(floor(adv));
            float frac = fract(adv);
            uint localIdx = baseIdx - bandStart;
            uint idxA = bandStart + ((localIdx + hop) % bandLen);
            uint idxB = bandStart + ((localIdx + hop + 1u) % bandLen);
            SurfaceSample sa = customSamples[idxA];
            SurfaceSample sb = customSamples[idxB];
            float segDist = length(sb.position.xyz - sa.position.xyz);
            if (segDist < 0.34) {
                float3 p = mix(sa.position.xyz, sb.position.xyz, frac);
                float3 uDir = normalize(mix(sa.tangentU.xyz, sb.tangentU.xyz, frac));
                float3 vDir = normalize(mix(sa.tangentV.xyz, sb.tangentV.xyz, frac));
                f = { p, uDir, vDir };
                float rawAO = mix(sa.tangentU.w, sb.tangentU.w, frac);
                glyphAO = (rawAO > 0.01) ? clamp(rawAO, 0.25, 1.0) : 1.0;
            } else {
                SurfaceSample pick = (frac < 0.5) ? sa : sb;
                f = { pick.position.xyz, pick.tangentU.xyz, pick.tangentV.xyz };
                gapFade = smoothstep(0.0, 0.35, abs(frac * 2.0 - 1.0));
                glyphAO = (pick.tangentU.w > 0.01) ? clamp(pick.tangentU.w, 0.25, 1.0) : 1.0;
            }
        } else {
            f = { s0.position.xyz, s0.tangentU.xyz, s0.tangentV.xyz };
            glyphAO = (s0.tangentU.w > 0.01) ? clamp(s0.tangentU.w, 0.25, 1.0) : 1.0;
        }
    } else {
        float2 flowAB = float2(fract(g.material.x + u.juiceParams.w * 0.032), g.material.y);
        f = isContour
            ? contourChainFrame(u.mode.x, flowAB, t, u.mode.w, g.identity.x, u.wordSeeds, u.wordTime1, u.wordTime2, u.wordTime3, u.wordTime4, rig.matrices)
            : (u.mode.x >= 13
                ? creatureFrame(u.mode.x, flowAB, g.identity.x, rig.currentPhase, rig.matrices)
                : surface(u.mode.x, flowAB, t, u.mode.w, g.identity.x, u.wordSeeds, u.wordTime1, u.wordTime2, u.wordTime3, u.wordTime4));
    }
    f = normalizeFrame(f);

    float morphDur = max(0.5, u.accentColor.w);
    float sinceSwitch = max(0.0, t - u.params.z);
    float stagger = (morphDur > 4.0) ? (randomUnit(g.identity.x * 747796405u + 2891336453u) * morphDur * 0.42) : 0.0;
    float localSpan = max(0.5, morphDur - stagger);
    float blend = smoothstep(0.0, localSpan, max(0.0, sinceSwitch - stagger * 0.65));

    float3 center = f.p * u.body.z * ((u.meshFlags.x == 0u && u.mode.x == 0u) ? 1.2 : 1.0);
    if (blend < 1.0 && (u.meshFlags.x != u.meshFlags.z || u.meshFlags.x == 1u || u.mode.x != u.mode.y)) {
        float3 prevCenter;
        if (u.meshFlags.z != 0u && u.meshFlags.w > 0u) {
            uint pidx = g.identity.x % u.meshFlags.w;
            prevCenter = prevCustomSamples[pidx].position.xyz * u.body.z;
        } else {
            Frame pf = u.mode.y >= 13
                ? creatureFrame(u.mode.y, g.material.xy, g.identity.x, rig.previousPhase, rig.matrices + 9)
                : surface(u.mode.y, g.material.xy, u.params.z, u.mode.w, g.identity.x, u.previousWordSeeds, u.previousWordTime1, u.previousWordTime2, u.previousWordTime3, u.previousWordTime4);
            prevCenter = pf.p * u.body.z * (u.mode.y == 0 ? 1.2 : 1.0);
        }
        float arcAmp = (morphDur > 4.0) ? (0.14 * sin(M_PI_F * blend)) : 0.0;
        float arcAng = randomUnit(g.identity.x * 2246822519u + 7u) * TAU + t * 0.25;
        float3 driftArc = float3(cos(arcAng), 0.35 * sin(arcAng * 0.7), sin(arcAng)) * arcAmp;
        center = mix(prevCenter, center, blend) + driftArc;
    }
    if (u.mode.z == 1) center = float3(.018 * sin(t * 1.3), .024 * sin(t * .9), .012 * sin(t));

    center = applyJuiceDeform(center, t, u);

    float arrival = clamp((age - randomUnit(g.identity.y + 5) * .12) / (1.1 + randomUnit(g.identity.y + 4) * 0.6), 0.0, 1.0);
    if (arrival < 1.0) {
        float sm = arrival * arrival * (3.0 - 2.0 * arrival), envelope = pow(max(0.0, sin(M_PI_F * arrival)), 1.5);
        float angle = randomUnit(g.identity.y) * TAU + arrival * TAU * (1.1 + randomUnit(g.identity.y + 1) * 1.8);
        float radius = (.18 + randomUnit(g.identity.y + 2) * .5) * envelope;
        center = mix(g.source.xyz, center, sm) + float3(radius * cos(angle), radius * sin(angle), (.2 + randomUnit(g.identity.y + 3) * .5) * envelope * sin(angle * .71));
    }

    float3 roughWorldCenter = (u.rotation * float4(center * u.body.y, 1.0)).xyz;
    float3 roughCamDir = normalize(float3(0.0, 0.0, u.params.x) - roughWorldCenter);
    float3 surfWorldN = normalize((u.rotation * float4(cross(f.u, f.v), 0.0)).xyz);
    if (dot(surfWorldN, roughCamDir) < 0.0) surfWorldN = -surfWorldN;
    float3 keyDir = normalize(float3(-0.55, 0.72, 0.42));
    float litT = clamp(0.5 + 0.5 * dot(surfWorldN, keyDir), 0.0, 1.0);
    float roughDepthT = clamp((1.2 * u.body.y + roughWorldCenter.z) / (2.4 * u.body.y), 0.0, 1.0);
    float shadeSize = mix(0.92, 1.24, litT * 0.65 + roughDepthT * 0.35) * mix(0.92, 1.06, glyphAO);

    float phase = g.material.w, pulse = 1.0 + .06 * sin(t * .19 + phase), roll = .12 * sin(t * .13 + phase * 1.3);
    float sizeMul = (isContour ? 1.18 : 1.0) * shadeSize;
    float2 q2 = quad[vertexID] * u.body.w * pulse * sizeMul;
    float c = cos(roll), s = sin(roll);
    float2 on = float2(c * q2.x - s * q2.y, s * q2.x + c * q2.y);

    float pitch = .15 * sin(t * .17 + phase), yaw = phase + t * (.09 + .025 * sin(phase));
    float3 free = float3(q2.x, cos(pitch) * q2.y, sin(pitch) * q2.y);
    free = float3(cos(yaw) * free.x + sin(yaw) * free.z, free.y, -sin(yaw) * free.x + cos(yaw) * free.z);
    free = float3(c * free.x - s * free.y, s * free.x + c * free.y, free.z);

    float3 plane = mix(free, f.u * on.x + f.v * on.y, u.params.y * blend);
    float settled = smoothstep(0.0, 2.2, age);
    float birthFlash = 1.0 - smoothstep(0.0, 1.2, age);
    float3 worldCenter = roughWorldCenter;
    float3 camDir = roughCamDir;
    float3 surfN = surfWorldN;

    // Build an upright, camera-readable frame curved along surfN so quads never invert or collapse to 1px lines
    float3 blendedN = normalize(mix(surfN, camDir, isContour ? 0.80 : 0.58));
    float3 upRef = abs(blendedN.y) < 0.96 ? float3(0.0, 1.0, 0.0) : float3(0.0, 0.0, 1.0);
    float3 bRight = normalize(cross(upRef, blendedN));
    float3 bUp = normalize(cross(blendedN, bRight));
    float3 curvedPlane = (bRight * on.x + bUp * on.y) * u.body.y;
    float3 worldFree = (u.rotation * float4(free * u.body.y, 0.0)).xyz;
    float3 worldPlane = mix(worldFree, curvedPlane, u.params.y * blend);
    float3 birthPlane = float3(quad[vertexID] * g.source.w, 0.0);

    if (arrival >= 0.90) {
        // Push settled glyphs cleanly forward of the depth occluder
        worldCenter += camDir * (0.095 * u.body.y * settled);
    }

    float3 finalPlane = mix(birthPlane, worldPlane, settled);

    Raster out;
    out.position = u.viewProjection * float4(worldCenter + finalPlane, 1.0);
    out.uv = g.atlasRect.xy + float2(quad[vertexID].x + .5, .5 - quad[vertexID].y) * g.atlasRect.zw;

    float freshness = 1.0 - smoothstep(.6, 7.6, age);
    float touchGlow = u.juiceParams.z;
    float wave = 0.5 + 0.5 * sin(worldCenter.y * 2.4 - t * 2.2 + g.material.w * 0.5);
    float3 shiftCol = mix(u.accentColor.rgb, float3(0.95, 0.45, 0.72), wave);
    float depthT = clamp((1.2 * u.body.y + worldCenter.z) / (2.4 * u.body.y), 0.0, 1.0);
    float facing = dot(surfWorldN, camDir);
    float rimWeight = pow(1.0 - clamp(abs(facing), 0.0, 1.0), 1.6);

    if (u.styleParams.x < 0.5) {
        // Light desktop: deep velvety indigo-sumi shadows, warm charcoal lit faces, crisp legibility
        float3 coolSumi = float3(0.02, 0.04, 0.10);
        float3 warmSumi = float3(0.22, 0.21, 0.20);
        float3 shadedSumi = mix(coolSumi, warmSumi, litT) * mix(0.75, 1.0, glyphAO);
        float3 touched = mix(shadedSumi, shiftCol * 0.78, touchGlow * 0.85);
        float3 baseInk = mix(touched, g.ink.xyz * 0.75, freshness * 0.45);
        baseInk = mix(baseInk, float3(0.02, 0.03, 0.05), rimWeight * 0.30 * (1.0 - touchGlow * 0.6));
        out.ink = mix(baseInk, float3(0.35, 0.40, 0.50), u.juiceParams.y * 0.45);
        float depthAlpha = mix(0.56, 1.0, depthT);
        out.light = clamp(depthAlpha * gapFade * mix(0.84, 1.08, litT) * mix(0.82, 1.0, glyphAO) * (1.0 + 0.14 * rimWeight) * mix(1.0, 0.65, u.juiceParams.y), 0.0, 1.0);
    } else if (u.styleParams.x < 1.5) {
        // Dark desktop: luminous warm chalk on lit faces, clear cool ice-blue on shadow/AO faces
        float3 warmChalk = float3(1.0, 0.99, 0.96);
        float3 coolShadowInk = float3(0.58, 0.72, 0.95);
        float3 shadedChalk = mix(coolShadowInk, warmChalk, litT) * mix(0.76, 1.0, glyphAO);
        float3 touched = mix(shadedChalk, shiftCol, touchGlow * 0.85);
        float3 baseInk = mix(touched, g.ink.xyz, freshness * 0.55);
        baseInk = mix(baseInk, float3(0.72, 0.82, 0.96), u.juiceParams.y * 0.45);
        out.ink = clamp(mix(baseInk, float3(1.0), birthFlash * 0.42 + rimWeight * 0.18 * (1.0 - touchGlow * 0.6)), 0.0, 1.0);
        float depthAlpha = mix(0.58, 1.0, depthT);
        out.light = clamp(depthAlpha * gapFade * mix(0.76, 1.04, litT) * mix(0.82, 1.0, glyphAO) * mix(1.0, 0.68, u.juiceParams.y) * (1.0 + birthFlash * 0.3), 0.0, 1.0);
    } else {
        // Accent Ink with Gooch cool-to-warm modulation and high glyph readability
        float3 accentBase = mix(u.accentColor.rgb, g.ink.xyz, 0.35);
        float3 coolAccent = accentBase * 0.68;
        float3 warmAccent = mix(accentBase, float3(1.0, 0.98, 0.92), 0.45);
        float3 shadedAccent = mix(coolAccent, warmAccent, litT) * mix(0.78, 1.0, glyphAO);
        float3 touched = mix(shadedAccent, shiftCol, touchGlow * 0.85);
        float3 flashed = mix(touched, float3(1.0), birthFlash * 0.45);
        out.ink = mix(flashed, float3(0.70, 0.78, 0.94), u.juiceParams.y * 0.45);
        float depthLight = mix(0.56, 1.0, depthT);
        out.light = clamp(depthLight * gapFade * mix(0.78, 1.06, litT) * mix(0.82, 1.0, glyphAO) * mix(1.0, 0.68, u.juiceParams.y) * (1.0 + birthFlash * 0.35), 0.0, 1.0);
    }
    out.isContour = isContour ? 1.0 : 0.0;
    return out;
}

fragment float4 glyphFragment(Raster r [[stage_in]], texture2d<float> atlas [[texture(0)]]) {
    constexpr sampler sample(filter::linear, address::clamp_to_edge);
    float alpha = atlas.sample(sample, r.uv).a;
    if (alpha < .08) discard_fragment();
    return float4(r.ink, clamp(alpha * r.light, 0.0, 1.0));
}
