static const float PI=3.14159265358979323846;
cbuffer Room:register(b0) {
    float ArcWidthMm;
    float RoomHeightMm;
    float CurveRadiusMm;
    float BackWallMm;
    float ViewWidthPx;
    float ViewHeightPx;
    float HalfChordMm;
    float FrontEdgeZmm;
    float3 EyePointMm;
    float EyePad;
    float3 SpherePointMm;
    float SphereRadiusMm;
    float3 SphereCandela;
    float SphereEnabled;
    float SurfaceRoughness;
    float BaseReflectance;
    float NormalStrength;
    float PatchSide;
    float PaneDepthMm;
    float PaneIor;
    float PaneAbsorbPerMm;
    float PanePad;
    uint TubeCount;
    uint WallSide;
    uint TreeCount;
    uint DebugView;
    float WallTimeSec;
    float3 WallBands;
    float WallLevel;
    float WallBalance;
    float WallEntropy;
    uint WallPasses;
    float3 WallAlbedo;
    float WallPad;
    float StrokeScale;
    float StrokeWidth;
    float StrokeHeight;
    float StrokeOpacity;
    float StrokeTilePx;
    uint StrokeTileCols;
    uint StrokeTileRows;
    uint StrokeShapeCount;
    uint StrokeOn;
    float3 StrokePad;
};
struct Patch { float4 positionArea; float4 normal; float4 u; float4 v; };
StructuredBuffer<Patch> Patches:register(t0);
RWStructuredBuffer<float4> WallReflect:register(u5);
RWStructuredBuffer<float4> Direct:register(u0);
RWStructuredBuffer<float4> Bounce:register(u1);
struct Tube { float4 startPoint; float4 endPoint; float4 startNitMm; float4 endNitMm; float4 startSource; float4 endSource; };
StructuredBuffer<Tube> Lines:register(t2);
RWStructuredBuffer<float4> LineIrradiance:register(u2);
RWStructuredBuffer<float> LineBudget:register(u3);
struct WallSample { float4 position; float4 normal; };
StructuredBuffer<WallSample> WallSamples:register(t3);
StructuredBuffer<float> WallGather:register(t4);
RWStructuredBuffer<float4> WallAtlas:register(u4);
struct BvhNode { float4 lower;float4 upper;uint4 links; };
StructuredBuffer<BvhNode> TubeTree:register(t5);
StructuredBuffer<float> Factors:register(t6);
RWStructuredBuffer<float4> BounceWork:register(u6);
groupshared float3 BounceTile[64];
struct WallStroke {
    float4 start;float4 end;float4 startColor;float4 endColor;
};
StructuredBuffer<WallStroke> StrokeShapes:register(t7);
StructuredBuffer<uint2> StrokeRanges:register(t8);
StructuredBuffer<uint> StrokeIndices:register(t9);
float StableLineMoment(float angle,float sineCosine) {
    if(angle>=1) return angle-sineCosine;
    float term=(2.0/3)*angle*angle*angle,sum=term;
    [loop] for(uint order=1;;++order) {
        term*=(-4*angle*angle)/
            ((2*order+2)*(2*order+3));
        float next=sum+term;if(next==sum) return sum;sum=next;
    }
    return sum;
}
float3 IntegrateLine(Tube tube,float3 receiver,float3 normal) {
    float3 startOffset=tube.startPoint.xyz-receiver;
    float3 endOffset=tube.endPoint.xyz-receiver;
    float startHeight=dot(startOffset,normal);
    float endHeight=dot(endOffset,normal);
    if(startHeight<=0 && endHeight<=0) return 0;
    if(startHeight<0 || endHeight<0) {
        float planeRatio=startHeight/(startHeight-endHeight);
        float3 intersection=lerp(
            startOffset,endOffset,planeRatio);
        float3 emission=lerp(
            tube.startNitMm.rgb,tube.endNitMm.rgb,planeRatio);
        if(startHeight<0) {
            startOffset=intersection;
            tube.startNitMm.rgb=emission;
        } else {
            endOffset=intersection;
            tube.endNitMm.rgb=emission;
        }
    }
    float length=distance(startOffset,endOffset);
    if(length==0) return 0;
    float3 tangent=(endOffset-startOffset)/length;
    float startAlong=dot(startOffset,tangent);
    float endAlong=startAlong+length;
    float middleAlong=(startAlong+endAlong)/2;
    float3 perpendicular=startOffset-tangent*startAlong;
    float normalDistSq=dot(perpendicular,perpendicular);
    float normalDistance=sqrt(normalDistSq);
    if(normalDistance==0) return 0;
    float angleNumerator=normalDistance*length;
    float angleBase=normalDistSq+startAlong*endAlong;
    float denominator=angleNumerator*angleNumerator+
        angleBase*angleBase;
    float angle=atan2(angleNumerator,angleBase);
    float scale=angleNumerator/denominator;
    float normalAcross=dot(normal,perpendicular);
    float normalAlong=dot(normal,tangent);
    float totalWeight=max(0,
        normalAcross*(angle+scale*
            (normalDistSq-startAlong*endAlong))/normalDistSq+
        normalAlong*scale*(startAlong+endAlong));
    float moment=(normalAlong-
        normalAcross*middleAlong/normalDistSq)*
        StableLineMoment(angle,scale*angleBase)-
        normalAlong*scale*(length*length/2);
    float endWeight=clamp(
        totalWeight/2+moment/length,0,totalWeight);
    return tube.startNitMm.rgb*(totalWeight-endWeight)+
        tube.endNitMm.rgb*endWeight;
}
float TriangleOmega(
    float3 firstRay,float3 nextRay,float3 lastRay) {
    return 2*atan2(
        abs(dot(firstRay,cross(nextRay,lastRay))),
        1+dot(firstRay,nextRay)+dot(nextRay,lastRay)+
            dot(lastRay,firstRay));
}
float PatchOmega(Patch patch,float3 source) {
    float3 lowerLeft=normalize(
        patch.positionArea.xyz-patch.u.xyz-patch.v.xyz-source);
    float3 lowerRight=normalize(
        patch.positionArea.xyz+patch.u.xyz-patch.v.xyz-source);
    float3 upperRight=normalize(
        patch.positionArea.xyz+patch.u.xyz+patch.v.xyz-source);
    float3 upperLeft=normalize(
        patch.positionArea.xyz-patch.u.xyz+patch.v.xyz-source);
    return TriangleOmega(lowerLeft,lowerRight,upperRight)+
        TriangleOmega(lowerLeft,upperRight,upperLeft);
}
float NoiseHash(int3 cell) {
    uint hash=(uint)cell.x*0x8da6b343u ^
        (uint)cell.y*0xd8163841u ^
        (uint)cell.z*0xcb1ab31fu;
    hash^=hash>>16;hash*=0x7feb352du;
    hash^=hash>>15;hash*=0x846ca68bu;hash^=hash>>16;
    return (hash>>8)/16777215.0;
}
float Noise(float3 position) {
    int3 cell=(int3)floor(position);
    float3 blend=frac(position);
    blend=blend*blend*(3-2*blend);
    return lerp(
        lerp(
            lerp(NoiseHash(cell),
                NoiseHash(cell+int3(1,0,0)),blend.x),
            lerp(NoiseHash(cell+int3(0,1,0)),
                NoiseHash(cell+int3(1,1,0)),blend.x),blend.y),
        lerp(
            lerp(NoiseHash(cell+int3(0,0,1)),
                NoiseHash(cell+int3(1,0,1)),blend.x),
            lerp(NoiseHash(cell+int3(0,1,1)),
                NoiseHash(cell+int3(1,1,1)),blend.x),blend.y),
        blend.z);
}

float2 StrokePoint(float3 surface,uint face) {
    float depth=BackWallMm-FrontEdgeZmm;
    float width=2*HalfChordMm;
    float paneRadius=CurveRadiusMm+PaneDepthMm;
    float paneArc=2*paneRadius*asin(HalfChordMm/paneRadius);
    if(face==0) return StrokeScale*float2(
        depth+surface.x+HalfChordMm,
        depth+RoomHeightMm*0.5-surface.y);
    if(face==1) return StrokeScale*float2(
        surface.z-FrontEdgeZmm,
        depth+RoomHeightMm*0.5-surface.y);
    if(face==2) return StrokeScale*float2(
        depth+width+BackWallMm-surface.z,
        depth+RoomHeightMm*0.5-surface.y);
    if(face==3) return StrokeScale*float2(
        depth+surface.x+HalfChordMm,
        surface.z-FrontEdgeZmm);
    if(face==5) {
        float angle=atan2(surface.x,
            surface.z+CurveRadiusMm);
        float u=0.5+angle*paneRadius/paneArc;
        return StrokeScale*float2(
            2*depth+width+(1-u)*paneArc,
            depth+RoomHeightMm*0.5-surface.y);
    }
    return StrokeScale*float2(
        depth+surface.x+HalfChordMm,
        depth+RoomHeightMm+BackWallMm-surface.z);
}
float4 StrokeAt(float3 surfacePos,uint face) {
    if(StrokeOn==0) return 0;
    float2 location=StrokePoint(surfacePos,face);
    if(any(location<0) || location.x>=StrokeWidth ||
        location.y>=StrokeHeight) return 0;
    int2 tile=clamp((int2)floor(location/StrokeTilePx),0,
        int2(StrokeTileCols-1,StrokeTileRows-1));
    uint2 range=StrokeRanges[tile.y*StrokeTileCols+tile.x];
    float3 source=0;
    float cover=0;
    float strongest=0;
    [loop] for(uint entry=range.y;entry>0;--entry) {
        uint shapeIndex=StrokeIndices[range.x+entry-1];
        if(shapeIndex>=StrokeShapeCount) continue;
        WallStroke shape=StrokeShapes[shapeIndex];
        if(shape.end.w<strongest) break;
        uint faceMask=(uint)shape.startColor.w;
        if(faceMask!=0 && (faceMask&(1u<<face))==0) continue;
        float2 delta=shape.end.xy-shape.start.xy;
        float extent=max(dot(delta,delta),1e-8);
        float t=saturate(dot(location-shape.start.xy,delta)/extent);
        float2 nearest=lerp(shape.start.xy,shape.end.xy,t);
        float radius=lerp(shape.start.z,shape.end.z,t);
        if(radius<=0) continue;
        float distanceToLine=length(location-nearest);
        float coverage=1-smoothstep(radius-0.7,radius+0.7,
            distanceToLine);
        float fade=lerp(shape.start.w,shape.end.w,t);
        float strength=fade*coverage;
        if(strength>strongest) {
            source=lerp(shape.startColor.rgb,shape.endColor.rgb,t)*10000*fade;
            cover=StrokeOpacity*strength;
            strongest=strength;
        }
    }
    return float4(min(source,10000),saturate(cover));
}
bool ClipStroke(float start,float delta,float low,float high,
    inout float from,inout float to) {
    if(abs(delta)<1e-6)
        return start>=low && start<=high;
    float first=(low-start)/delta;
    float last=(high-start)/delta;
    if(first>last) {float swap=first;first=last;last=swap;}
    from=max(from,first);
    to=min(to,last);
    return from<=to;
}
float3 StrokePatch(Patch patch,uint face) {
    if(StrokeOn==0) return 0;
    float2 first=StrokePoint(
        patch.positionArea.xyz-patch.u.xyz-patch.v.xyz,face);
    float2 second=StrokePoint(
        patch.positionArea.xyz+patch.u.xyz-patch.v.xyz,face);
    float2 third=StrokePoint(
        patch.positionArea.xyz-patch.u.xyz+patch.v.xyz,face);
    float2 fourth=StrokePoint(
        patch.positionArea.xyz+patch.u.xyz+patch.v.xyz,face);
    float2 lower=min(min(first,second),min(third,fourth));
    float2 upper=max(max(first,second),max(third,fourth));
    int2 firstTile=clamp((int2)floor(lower/StrokeTilePx),0,
        int2(StrokeTileCols-1,StrokeTileRows-1));
    int2 lastTile=clamp((int2)floor(upper/StrokeTilePx),0,
        int2(StrokeTileCols-1,StrokeTileRows-1));
    float patchArea=max((upper.x-lower.x)*(upper.y-lower.y),1e-6);
    float3 emission=0;
    [loop] for(int tileY=firstTile.y;tileY<=lastTile.y;++tileY) {
        [loop] for(int tileX=firstTile.x;tileX<=lastTile.x;++tileX) {
            int2 tile=int2(tileX,tileY);
            uint2 range=StrokeRanges[tileY*StrokeTileCols+tileX];
            [loop] for(uint entry=0;entry<range.y;++entry) {
                uint shapeIndex=StrokeIndices[range.x+entry];
                if(shapeIndex>=StrokeShapeCount) continue;
                WallStroke shape=StrokeShapes[shapeIndex];
                uint faceMask=(uint)shape.startColor.w;
                if(faceMask!=0 && (faceMask&(1u<<face))==0) continue;
                float radius=max(shape.start.z,shape.end.z);
                if(radius<=0) continue;
                float2 shapeLower=min(shape.start.xy,shape.end.xy)-radius;
                int2 shapeTile=clamp((int2)floor(
                    shapeLower/StrokeTilePx),0,
                    int2(StrokeTileCols-1,StrokeTileRows-1));
                if(any(tile!=max(firstTile,shapeTile))) continue;
                float2 delta=shape.end.xy-shape.start.xy;
                float from=0,to=1;
                if(!ClipStroke(shape.start.x,delta.x,lower.x,upper.x,
                    from,to) ||
                   !ClipStroke(shape.start.y,delta.y,lower.y,upper.y,
                    from,to)) continue;
                float middle=(from+to)*0.5;
                float width=2*lerp(shape.start.z,shape.end.z,middle);
                float area=length(delta)*(to-from)*width;
                float fade=lerp(shape.start.w,shape.end.w,middle);
                float opacity=StrokeOpacity*fade;
                emission+=lerp(shape.startColor.rgb,
                    shape.endColor.rgb,middle)*10000*fade*opacity*
                    min(area/patchArea,1);
            }
        }
    }
    return min(emission,10000);
}
struct WallState {
    float3 albedo;
    float roughness;
    float2 normal;
    float normalGain;
    float3 emission;
    float opacity;
};
WallState EvalWall(float3 surfacePos,uint face) {
    WallState wall;
    wall.albedo=saturate(WallAlbedo+
        0.03*(2*Noise(surfacePos/100)-1));
    wall.roughness=SurfaceRoughness;
    wall.normal=2*float2(
        Noise(surfacePos/10),
        Noise(surfacePos/10+float3(17,31,47)))-1;
    wall.normalGain=NormalStrength;
    float4 paint=StrokeAt(surfacePos,face);
    wall.emission=paint.rgb;
    wall.opacity=paint.a;
    return wall;
}
float3 PatchReflect(Patch patch,uint face) {
    return (1-BaseReflectance)*
        EvalWall(patch.positionArea.xyz,face).albedo;
}
[numthreads(64,1,1)] void LineBudgetCS(
    uint tubeIndex:SV_DispatchThreadID) {
    if(tubeIndex>=TubeCount) return;
    Tube emitter=Lines[tubeIndex];float3 captured=0;
    uint patchCount=5*(uint)PatchSide*(uint)PatchSide;
    for(uint patchIndex=0;patchIndex<patchCount;++patchIndex) {
        Patch patch=Patches[patchIndex];
        captured+=IntegrateLine(
            emitter,patch.positionArea.xyz,patch.normal.xyz)*
            patch.positionArea.w/1e6;
    }
    float3 emitted=PI*PI*distance(
        emitter.startPoint.xyz,emitter.endPoint.xyz)*
        (emitter.startNitMm.rgb+emitter.endNitMm.rgb)/1e6;
    float factor=1;
    [unroll] for(uint channel=0;channel<3;++channel)
        if(captured[channel]>0)
            factor=min(factor,emitted[channel]/captured[channel]);
    LineBudget[tubeIndex]=factor;
}
[numthreads(64,1,1)] void DirectCS(
    uint patchIndex:SV_DispatchThreadID) {
    uint patchCount=5*(uint)PatchSide*(uint)PatchSide;
    if(patchIndex>=patchCount) return;
    Patch patch=Patches[patchIndex];
    float3 tubeLight=0;
    for(uint tubeIndex=0;tubeIndex<TubeCount;++tubeIndex)
        tubeLight+=LineBudget[tubeIndex]*IntegrateLine(
            Lines[tubeIndex],patch.positionArea.xyz,patch.normal.xyz);
    LineIrradiance[patchIndex]=float4(tubeLight,0);
    uint face=patchIndex/((uint)PatchSide*(uint)PatchSide);
    float3 reflectance=PatchReflect(patch,face);
    WallReflect[patchIndex]=float4(reflectance,0);
    float3 direct=reflectance*(
        SphereCandela*(1e6*PatchOmega(patch,SpherePointMm)/
            patch.positionArea.w)*SphereEnabled+tubeLight);
    if(StrokeOn!=0) direct+=PI*StrokePatch(patch,face);
    Direct[patchIndex]=float4(direct,0);
    Bounce[patchIndex]=float4(direct,0);
}
[numthreads(64,1,1)] void BounceStepCS(
    uint patchIndex:SV_DispatchThreadID,
    uint lane:SV_GroupIndex) {
    uint patchCount=5*(uint)PatchSide*(uint)PatchSide;
    float3 incident=0;
    for(uint tile=0;tile<patchCount;tile+=64) {
        BounceTile[lane]=Bounce[tile+lane].rgb;
        GroupMemoryBarrierWithGroupSync();
        [unroll] for(uint offset=0;offset<64;++offset)
            incident+=Factors[
                (tile+offset)*patchCount+patchIndex]*
                BounceTile[offset];
        GroupMemoryBarrierWithGroupSync();
    }
    BounceWork[patchIndex]=float4(
        Direct[patchIndex].rgb+
        WallReflect[patchIndex].rgb*incident,0);
}
[numthreads(64,1,1)] void GatherCS(
    uint sampleIndex:SV_DispatchThreadID) {
    uint side=WallSide;
    uint patchCount=5*(uint)PatchSide*(uint)PatchSide;
    if(sampleIndex>=5*side*side) return;
    WallSample receiver=WallSamples[sampleIndex];
    float3 irradiance=0;
    for(uint patchIndex=0;patchIndex<patchCount;++patchIndex)
        irradiance+=WallGather[
            sampleIndex*patchCount+patchIndex]*
            Bounce[patchIndex].rgb;
    for(uint tubeIndex=0;tubeIndex<TubeCount;++tubeIndex)
        irradiance+=LineBudget[tubeIndex]*IntegrateLine(
            Lines[tubeIndex],receiver.position.xyz,
            receiver.normal.xyz);
    WallAtlas[sampleIndex]=float4(irradiance,0);
}

float4 FullscreenVS(uint vertex:SV_VertexID):SV_POSITION {
    return vertex==0?float4(-1,-1,0,1):vertex==1?float4(-1,3,0,1):float4(3,-1,0,1);
}
float3 Glass(float2 pixel) {
    float angle=(pixel.x/ViewWidthPx-0.5)*ArcWidthMm/CurveRadiusMm;
    return float3(CurveRadiusMm*sin(angle),(0.5-pixel.y/ViewHeightPx)*RoomHeightMm,CurveRadiusMm*(cos(angle)-1));
}
float3 LinearScene(float3 nits) { return nits/80; }
float HitWalls(float3 origin,float3 direction,out uint face,out float3 normal) {
    float distance=direction.z>0
        ? (BackWallMm-origin.z)/direction.z:3.402823e38;
    face=0; normal=float3(0,0,-1);
    if(direction.x!=0) {
        float xDistance=((direction.x<0
            ? -HalfChordMm:HalfChordMm)-origin.x)/direction.x;
        if(xDistance>=0 && xDistance<distance) {
            distance=xDistance; face=direction.x<0?1:2;
            normal=float3(direction.x<0?1:-1,0,0);
        }
    }
    if(direction.y!=0) {
        float yDistance=((direction.y>0
            ? RoomHeightMm/2:-RoomHeightMm/2)-origin.y)/direction.y;
        if(yDistance>=0 && yDistance<distance) {
            distance=yDistance; face=direction.y>0?3:4;
            normal=float3(0,direction.y>0?-1:1,0);
        }
    }
    return distance;
}
float2 WallUV(float3 wallPoint,uint face) {
    if(face==0) return float2(
        (wallPoint.x/HalfChordMm+1)*0.5,
        wallPoint.y/RoomHeightMm+0.5);
    if(face<3) return float2(
        (wallPoint.z-FrontEdgeZmm)/(BackWallMm-FrontEdgeZmm),
        wallPoint.y/RoomHeightMm+0.5);
    return float2(
        (wallPoint.x/HalfChordMm+1)*0.5,
        (wallPoint.z-FrontEdgeZmm)/(BackWallMm-FrontEdgeZmm));
}
float4 SplineWeights(float fraction) {
    float complement=1-fraction;
    return float4(
        complement*complement*complement,
        3*fraction*fraction*fraction-
            6*fraction*fraction+4,
        -3*fraction*fraction*fraction+
            3*fraction*fraction+3*fraction+1,
        fraction*fraction*fraction)/6;
}
float3 WallLight(float2 wallUv,uint face) {
    int side=(int)WallSide;
    float2 gridPoint=saturate(wallUv)*side-0.5;
    int2 cell=(int2)floor(gridPoint);
    float4 xWeights=SplineWeights(frac(gridPoint.x));
    float4 yWeights=SplineWeights(frac(gridPoint.y));
    float3 light=0;uint base=face*side*side;
    [unroll] for(int yTap=0;yTap<4;++yTap)
    [unroll] for(int xTap=0;xTap<4;++xTap) {
        int2 node=clamp(
            cell+int2(xTap-1,yTap-1),0,side-1);
        light+=xWeights[xTap]*yWeights[yTap]*
            WallAtlas[base+node.y*side+node.x].rgb;
    }
    return light;
}
float3 WallRadiance(float3 origin,float3 ray) {
    float3 normal;
    uint face;
    float wallDistance=HitWalls(origin,ray,face,normal);
    float3 wallPoint=origin+wallDistance*ray;
    float3 lightDelta=SpherePointMm-wallPoint;
    float lightDistSq=dot(lightDelta,lightDelta);
    float invLightDist=rsqrt(lightDistSq);
    float3 lightDir=lightDelta*invLightDist;
    float3 viewDir=-ray;
    float3 halfVector=normalize(lightDir+viewDir);
    float3 tangent=face==0 || face>=3?float3(1,0,0):float3(0,0,1);
    float3 bitangent=cross(normal,tangent);
    WallState wall=EvalWall(wallPoint,face);
    normal=normalize(normal+wall.normalGain*(
        tangent*wall.normal.x+bitangent*wall.normal.y));
    float lightCos=saturate(dot(normal,lightDir));
    float viewCos=saturate(dot(normal,viewDir));
    float halfCos=saturate(dot(normal,halfVector));
    float viewHalfCos=saturate(dot(viewDir,halfVector));
    float alpha=wall.roughness*wall.roughness;
    float alphaSq=alpha*alpha;
    float denominator=halfCos*halfCos*(alphaSq-1)+1;
    float distribution=alphaSq/(PI*denominator*denominator);
    float viewMask=2*viewCos/(viewCos+sqrt(
        alphaSq+(1-alphaSq)*viewCos*viewCos));
    float lightMask=2*lightCos/(lightCos+sqrt(
        alphaSq+(1-alphaSq)*lightCos*lightCos));
    float fresnel=BaseReflectance+
        (1-BaseReflectance)*pow(1-viewHalfCos,5);
    float specular=viewCos>0 && lightCos>0
        ? distribution*viewMask*lightMask*fresnel/
            (4*viewCos*lightCos):0;
    float3 direct=((1-fresnel)*wall.albedo/PI+specular)*
        SphereCandela*(1e6*lightCos/lightDistSq)*SphereEnabled;
    float2 wallUv=WallUV(wallPoint,face);
    float3 indirect=(1-BaseReflectance)*wall.albedo*
        WallLight(wallUv,face)/PI;
    return LinearScene(wall.opacity*wall.emission+
        (1-wall.opacity)*(direct+indirect));
}
float SphereHit(float3 origin,float3 ray) {
    float3 toLight=SpherePointMm-origin;
    float along=dot(toLight,ray);
    float3 perpendicular=cross(toLight,ray);
    float discriminant=SphereRadiusMm*SphereRadiusMm-dot(perpendicular,perpendicular);
    return discriminant>=0?along-sqrt(discriminant):-1;
}

float2 BallSpan(float3 origin,float3 ray,float4 ball) {
    float3 centerDelta=ball.xyz-origin;
    float along=dot(centerDelta,ray);
    float3 crossDistance=cross(centerDelta,ray);
    float discriminant=ball.w*ball.w-dot(crossDistance,crossDistance);
    if(discriminant<0) return float2(3.402823e38,-3.402823e38);
    float root=sqrt(discriminant);
    return float2(along-root,along+root);
}
void AcceptTubeRoot(
    float root,float shift,float axialOffset,float axialRate,
    float radius,float radiusRate,float length,float slopeGap,
    inout float2 span,inout float parameter) {
    float tubeRatio=(axialOffset+root*axialRate+
        radius*radiusRate)/(length*slopeGap);
    float distance=root+shift;
    if(tubeRatio>=0 && tubeRatio<=1) {
        if(distance<span.x) parameter=tubeRatio;
        span=float2(min(span.x,distance),max(span.y,distance));
    }
}
float2 TubeSpan(float3 origin,float3 ray,Tube tube,out float parameter) {
    float2 span=BallSpan(origin,ray,tube.startPoint);parameter=0;
    float2 last=BallSpan(origin,ray,tube.endPoint);
    if(last.x<span.x) parameter=1;
    span=float2(min(span.x,last.x),max(span.y,last.y));
    float3 delta=tube.endPoint.xyz-tube.startPoint.xyz;
    float length=sqrt(dot(delta,delta));
    float radiusDelta=tube.endPoint.w-tube.startPoint.w;
    if(length<=abs(radiusDelta)) {
        span.x=max(span.x,0);
        return span;
    }
    float3 tangent=delta/length;
    float shift=dot(tube.startPoint.xyz-origin,ray);
    float3 rayOffset=cross(
        ray,cross(origin-tube.startPoint.xyz,ray));
    float axialOffset=dot(rayOffset,tangent);
    float axialRate=dot(ray,tangent);
    float radiusRate=radiusDelta/length;
    float slopeGap=1-radiusRate*radiusRate;
    float3 perpendicular=rayOffset-tangent*axialOffset;
    float3 perpRay=ray-tangent*axialRate;
    float radius=tube.startPoint.w+radiusRate*axialOffset;
    float radiusDrift=radiusRate*axialRate;
    float quadratic=dot(perpRay,perpRay)-
        radiusDrift*radiusDrift/slopeGap;
    float linearTerm=dot(perpendicular,perpRay)-
        radius*radiusDrift/slopeGap;
    float constant=dot(perpendicular,perpendicular)-
        radius*radius/slopeGap;
    if(quadratic==0) {
        if(linearTerm!=0) AcceptTubeRoot(
            -constant/(2*linearTerm),shift,axialOffset,axialRate,
            tube.startPoint.w,radiusRate,length,slopeGap,
            span,parameter);
    } else {
        float discriminant=
            linearTerm*linearTerm-quadratic*constant;
        if(discriminant>=0) {
            float root=sqrt(discriminant);
            AcceptTubeRoot(
                (-linearTerm-root)/quadratic,shift,
                axialOffset,axialRate,tube.startPoint.w,
                radiusRate,length,slopeGap,span,parameter);
            AcceptTubeRoot(
                (-linearTerm+root)/quadratic,shift,
                axialOffset,axialRate,tube.startPoint.w,
                radiusRate,length,slopeGap,span,parameter);
        }
    }
    span.x=max(span.x,0);
    return span;
}


bool Dielectric(
    float3 incoming,float3 incidentNormal,
    float sourceIor,float targetIor,
    out float3 transmitted,out float reflection) {
    float incidentCos=saturate(-dot(incoming,incidentNormal));
    float iorRatio=sourceIor/targetIor;
    float transmitSinSq=iorRatio*iorRatio*
        max(0,1-incidentCos*incidentCos);
    transmitted=0;reflection=1;
    if(transmitSinSq>=1) return false;
    float transmitCos=sqrt(1-transmitSinSq);
    float sReflect=(sourceIor*incidentCos-
        targetIor*transmitCos)/
        (sourceIor*incidentCos+targetIor*transmitCos);
    float pReflect=(targetIor*incidentCos-
        sourceIor*transmitCos)/
        (targetIor*incidentCos+sourceIor*transmitCos);
    reflection=(sReflect*sReflect+pReflect*pReflect)/2;
    transmitted=normalize(iorRatio*incoming+
        (iorRatio*incidentCos-transmitCos)*incidentNormal);
    return true;
}
float CylinderExit(float3 origin,float3 ray,float radius) {
    float2 centerOffset=origin.xz+float2(0,CurveRadiusMm);
    float2 planarRay=ray.xz;
    float rayLengthSq=dot(planarRay,planarRay);
    float offsetRayDot=dot(centerOffset,planarRay);
    float radiusDelta=dot(centerOffset,centerOffset)-radius*radius;
    return -radiusDelta/(offsetRayDot+sqrt(max(0,
        offsetRayDot*offsetRayDot-rayLengthSq*radiusDelta)));
}
bool ThroughPane(float2 pixel,out float3 origin,out float3 ray,out float transmission) {
    float3 front=Glass(pixel),incoming=normalize(front-EyePointMm);
    origin=front;ray=incoming;transmission=0;
    if(DebugView==3) { transmission=1;return true; }
    float3 radial=normalize(
        float3(front.x,0,front.z+CurveRadiusMm));
    float3 inside;
    float entryReflect;
    if(!Dielectric(
        incoming,-radial,1,PaneIor,inside,entryReflect))
        return false;
    float farDist=CylinderExit(front,inside,
        CurveRadiusMm+PaneDepthMm);

    float edgeDist=farDist;
    uint edgeAxis=2;
    if(inside.x!=0) {
        float next=((inside.x>0?HalfChordMm:-HalfChordMm)-front.x)/inside.x;
        if(next>=0 && next<edgeDist) {edgeDist=next;edgeAxis=0;}
    }
    if(inside.y!=0) {
        float next=((inside.y>0?RoomHeightMm/2:-RoomHeightMm/2)-front.y)/inside.y;
        if(next>=0 && next<edgeDist) {edgeDist=next;edgeAxis=1;}
    }
    if(edgeAxis<2) {
        origin=front+inside*edgeDist;
        if(edgeAxis==0)
            origin.x=inside.x>0?HalfChordMm:-HalfChordMm;
        else origin.y=inside.y>0?RoomHeightMm/2:-RoomHeightMm/2;
        ray=inside;
        transmission=(1-entryReflect)*
            exp(-PaneAbsorbPerMm*edgeDist);
        return true;
    }
    origin=front+inside*farDist;
    float radius=length(origin.xz+float2(0,CurveRadiusMm));
    radial=float3(origin.x,0,origin.z+CurveRadiusMm)/radius;
    float exitReflect;
    if(!Dielectric(
        inside,-radial,PaneIor,1,ray,exitReflect)) return false;
    transmission=(1-entryReflect)*(1-exitReflect)*
        exp(-PaneAbsorbPerMm*farDist);
    return true;
}
bool BoxHit(
    float3 origin,float3 ray,float3 lower,float3 upper,
    float minimum,float maximum) {
    float first=minimum,last=maximum;
    [unroll] for(uint axis=0;axis<3;++axis) {
        if(ray[axis]==0) {
            if(origin[axis]<lower[axis] ||
                origin[axis]>upper[axis]) return false;
        }
        else {
            float entryDist=(lower[axis]-origin[axis])/ray[axis];
            float exitDist=(upper[axis]-origin[axis])/ray[axis];
            first=max(first,min(entryDist,exitDist));
            last=min(last,max(entryDist,exitDist));
        }
    }
    return last>=first;
}
float3 SceneRay(float3 origin,float3 ray) {
    if(DebugView>=2) {
        float backScale=(BackWallMm-origin.z)/ray.z;
        float2 backPoint=origin.xy+backScale*ray.xy;
        float checker=fmod(abs(
            floor(backPoint.x/12)+floor(backPoint.y/12)),2);
        return lerp(float3(0.05,0.10,0.16),float3(0.9,0.75,0.4),checker);
    }
    if(abs(origin.x)>HalfChordMm || abs(origin.y)>RoomHeightMm/2) return 0;
    float3 normal;uint face;float closest=HitWalls(origin,ray,face,normal);
    if(closest<0) return 0;
    float3 background=0;bool sphere=false;
    if(SphereEnabled>0) {
        float hit=SphereHit(origin,ray);
        if(hit>0 && hit<=closest) {
            closest=hit;sphere=true;
            background=LinearScene(SphereCandela*1e6/(PI*SphereRadiusMm*SphereRadiusMm));
        }
    }
    float cursor=0,remaining=1;
    float3 result=0;
    [loop] while(cursor<closest && remaining>0) {
        float first=closest,last=cursor;
        float4 source=0;
        uint node=0;
        [loop] while(node<TreeCount) {
            BvhNode boundsNode=TubeTree[node];
            if(!BoxHit(origin,ray,boundsNode.lower.xyz,
                boundsNode.upper.xyz,cursor,first)) {
                node=boundsNode.links.x;continue;
            }
            if(boundsNode.links.y) {
                Tube tube=Lines[boundsNode.links.y-1];
                float parameter;
                float2 span=TubeSpan(origin,ray,tube,parameter);
                if(span.x>=cursor && span.y>cursor && span.x<first) {
                    first=span.x;last=span.y;
                    source=lerp(tube.startSource,tube.endSource,parameter);
                }
            }
            ++node;
        }
        if(first>=closest) break;
        float alpha=saturate(source.a);
        result+=remaining*LinearScene(source.rgb)*alpha;
        remaining*=1-alpha;
        if(remaining==0) break;
        last=min(last,closest);
        bool expanded=true;
        [loop] while(expanded && last<closest) {
            expanded=false;node=0;
            [loop] while(node<TreeCount) {
                BvhNode boundsNode=TubeTree[node];
                if(!BoxHit(origin,ray,boundsNode.lower.xyz,
                    boundsNode.upper.xyz,first,last)) {
                    node=boundsNode.links.x;continue;
                }
                if(boundsNode.links.y) {
                    float parameter;
                    float2 span=TubeSpan(origin,ray,
                        Lines[boundsNode.links.y-1],parameter);
                    if(span.x<=last && span.y>last) {
                        last=min(span.y,closest);expanded=true;
                    }
                }
                ++node;
            }
        }
        cursor=last;
    }
    if(remaining>0)
        result+=remaining*(sphere?background:WallRadiance(origin,ray));
    return result;
}
float4 ScenePS(float4 pixel:SV_POSITION):SV_TARGET {
    if(DebugView==4) {
        float3 origin,ray;float transmission;
        if(!ThroughPane(pixel.xy,origin,ray,transmission)) return float4(0,0,0,1);
        return float4(0.5+ray*0.5,1);
    }
    const float2 coverageOffsets[4]={
        float2(-0.25,-0.25),float2(0.25,-0.25),
        float2(-0.25,0.25),float2(0.25,0.25)};
    float3 result=0;
    [unroll] for(uint sampleIndex=0;sampleIndex<4;++sampleIndex) {
        float2 samplePixel=pixel.xy+coverageOffsets[sampleIndex];
        float3 origin,ray;float transmission;
        if(ThroughPane(
            samplePixel,
            origin,ray,transmission))
        {
            float4 glassPaint=DebugView==0?StrokeAt(origin,5):0;
            float3 behind=DebugView==1?float3(1,1,1):SceneRay(origin,ray);
            result+=transmission*(glassPaint.a*
                LinearScene(glassPaint.rgb)+
                (1-glassPaint.a)*behind)/4;
        }
    }
    return float4(result,1);
}
