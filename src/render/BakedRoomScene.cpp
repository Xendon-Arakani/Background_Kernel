#include "render/BakedRoomScene.hpp"
#include "scene/BakedRoomLight.hpp"
#include "scene/TubeGeometry.hpp"
#include "scene/TubeBvh.hpp"
#include "stroke/RoomWallStroke.hpp"
#include "BakedRoomShaders.hpp"
#include <bit>
#include <cstring>
#include <string>

using Microsoft::WRL::ComPtr;
namespace bk::render
{
    namespace
    {
        void Check(HRESULT hr,const char* operation) { if(FAILED(hr)) throw std::runtime_error(std::string(operation)+": "+std::to_string(hr)); }
        ComPtr<ID3D12Resource> Buffer(ID3D12Device* device,std::size_t bytes,bool upload,const void* initial=nullptr)
        {
            D3D12_HEAP_PROPERTIES heap{}; heap.Type=upload?D3D12_HEAP_TYPE_UPLOAD:D3D12_HEAP_TYPE_DEFAULT;
            D3D12_RESOURCE_DESC desc{}; desc.Dimension=D3D12_RESOURCE_DIMENSION_BUFFER; desc.Width=bytes;
            desc.Height=1;desc.DepthOrArraySize=desc.MipLevels=1;desc.SampleDesc.Count=1;desc.Layout=D3D12_TEXTURE_LAYOUT_ROW_MAJOR;
            desc.Flags=upload?D3D12_RESOURCE_FLAG_NONE:D3D12_RESOURCE_FLAG_ALLOW_UNORDERED_ACCESS;
            ComPtr<ID3D12Resource> result;
            Check(device->CreateCommittedResource(&heap,D3D12_HEAP_FLAG_NONE,&desc,upload?D3D12_RESOURCE_STATE_GENERIC_READ:D3D12_RESOURCE_STATE_UNORDERED_ACCESS,
                nullptr,IID_PPV_ARGS(&result)),"Create room buffer");
            if(initial) { void* mapped{};D3D12_RANGE read{0,0};Check(result->Map(0,&read,&mapped),"Map room upload");std::memcpy(mapped,initial,bytes);result->Unmap(0,nullptr); }
            return result;
        }
        void Barrier(ID3D12GraphicsCommandList* commands,ID3D12Resource* resource)
        { D3D12_RESOURCE_BARRIER b{};b.Type=D3D12_RESOURCE_BARRIER_TYPE_UAV;b.UAV.pResource=resource;commands->ResourceBarrier(1,&b); }
        struct Constants {
            float arcWidthMm,roomHeightMm,curveRadiusMm,backWallMm;
            float viewWidthPx,viewHeightPx,halfChordMm,frontEdgeZmm;
            float eyeXmm,eyeYmm,eyeZmm,eyePad;
            float sphereXmm,sphereYmm,sphereZmm,sphereRadiusMm;
            float sphereRedCd,sphereGreenCd,sphereBlueCd,sphereEnabled;
            float roughness,baseReflectance,normalStrength,patchSide;
            float paneDepthMm,paneIor,paneAbsorbPerMm,panePad;
            std::uint32_t tubeCount,wallSide,treeCount,debugView;
            float wallTimeSec,wallBands[3];
            float wallLevel,wallBalance,wallEntropy;
            std::uint32_t wallPasses;
            float wallAlbedo[3],wallPad;
            float strokeScale,strokeWidth,strokeHeight,strokeOpacity;
            float strokeTilePx;
            std::uint32_t strokeTileCols,strokeTileRows,strokeShapeCount,strokeOn;
            float strokePad[3];
        };
        struct GpuLine {
            float startPoint[4],endPoint[4];
            float startNitMm[4],endNitMm[4];
            float startSource[4],endSource[4];
        };
        struct GpuWallSample { float position[4],normal[4]; };
        struct GpuPatch { float position[4],normal[4],u[4],v[4]; };
    }
    void BakedRoomScene::Initialize(ID3D12Device* device)
    {
        device_=device;
        const auto& transport=scene::BuildTransport();
        maxRowSum_=transport.maxRowSum;
        std::vector<GpuPatch> patchData;
        for(const auto& p:transport.patches) patchData.push_back({
            {static_cast<float>(p.center.x),static_cast<float>(p.center.y),static_cast<float>(p.center.z),static_cast<float>(p.area)},
            {static_cast<float>(p.normal.x),static_cast<float>(p.normal.y),static_cast<float>(p.normal.z),0},
            {static_cast<float>(p.u.x),static_cast<float>(p.u.y),static_cast<float>(p.u.z),0},{static_cast<float>(p.v.x),static_cast<float>(p.v.y),static_cast<float>(p.v.z),0}});
        const auto immutable=[&](std::size_t bytes,const void* data) {
            auto upload=Buffer(device,bytes,true,data);
            D3D12_HEAP_PROPERTIES heap{};heap.Type=D3D12_HEAP_TYPE_DEFAULT;
            auto desc=upload->GetDesc();desc.Flags=D3D12_RESOURCE_FLAG_NONE;
            ComPtr<ID3D12Resource> gpu;
            Check(device->CreateCommittedResource(&heap,D3D12_HEAP_FLAG_NONE,&desc,D3D12_RESOURCE_STATE_COPY_DEST,nullptr,IID_PPV_ARGS(&gpu)),"Create GPU-local transport");
            staticUploads_.push_back({upload,gpu});return gpu;
        };
        patches_=immutable(patchData.size()*sizeof(GpuPatch),patchData.data());
        std::vector<float> factors(transport.formFactors.size());
        for(std::size_t receiver=0;receiver<scene::PatchCount;++receiver)
            for(std::size_t source=0;source<scene::PatchCount;++source)
                factors[source*scene::PatchCount+receiver]=static_cast<float>(
                    transport.formFactors[receiver*scene::PatchCount+source]);
        factors_=immutable(factors.size()*sizeof(float),factors.data());
        wallGather_=immutable(transport.pointFactors.size()*sizeof(float),transport.pointFactors.data());
        std::vector<GpuWallSample> samples;
        for(const auto& p:transport.wallSamples) samples.push_back({
            {static_cast<float>(p.center.x),static_cast<float>(p.center.y),static_cast<float>(p.center.z),0},
            {static_cast<float>(p.normal.x),static_cast<float>(p.normal.y),static_cast<float>(p.normal.z),0}});
        wallSamples_=immutable(samples.size()*sizeof(GpuWallSample),samples.data());
        wallAtlas_=Buffer(device,scene::LightingCount*16,false);
        direct_=Buffer(device,scene::PatchCount*16,false);bounce_=Buffer(device,scene::PatchCount*16,false);
        wallReflect_=Buffer(device,scene::PatchCount*16,false);
        bounceWork_=Buffer(device,scene::PatchCount*16,false);
        static_assert(scene::PatchCount%64==0);
        lineIrradiance_=Buffer(device,scene::PatchCount*16,false);
        constants_=Buffer(device,2*256,true);
        D3D12_RANGE noRead{0,0};Check(constants_->Map(0,&noRead,reinterpret_cast<void**>(&mapped_)),"Map room constants");
        D3D12_ROOT_PARAMETER parameters[17]{};
        parameters[0].ParameterType=D3D12_ROOT_PARAMETER_TYPE_CBV;
        parameters[1].ParameterType=D3D12_ROOT_PARAMETER_TYPE_SRV;
        parameters[2].ParameterType=D3D12_ROOT_PARAMETER_TYPE_UAV;
        parameters[2].Descriptor.ShaderRegister=5;
        parameters[3].ParameterType=parameters[4].ParameterType=D3D12_ROOT_PARAMETER_TYPE_UAV;
        parameters[4].Descriptor.ShaderRegister=1;
        parameters[5].ParameterType=D3D12_ROOT_PARAMETER_TYPE_SRV;parameters[5].Descriptor.ShaderRegister=2;
        parameters[6].ParameterType=D3D12_ROOT_PARAMETER_TYPE_UAV;parameters[6].Descriptor.ShaderRegister=2;
        parameters[7].ParameterType=D3D12_ROOT_PARAMETER_TYPE_UAV;parameters[7].Descriptor.ShaderRegister=3;
        parameters[8].ParameterType=D3D12_ROOT_PARAMETER_TYPE_SRV;parameters[8].Descriptor.ShaderRegister=3;
        parameters[9].ParameterType=D3D12_ROOT_PARAMETER_TYPE_SRV;parameters[9].Descriptor.ShaderRegister=4;
        parameters[10].ParameterType=D3D12_ROOT_PARAMETER_TYPE_UAV;parameters[10].Descriptor.ShaderRegister=4;
        parameters[11].ParameterType=D3D12_ROOT_PARAMETER_TYPE_SRV;parameters[11].Descriptor.ShaderRegister=5;
        parameters[12].ParameterType=D3D12_ROOT_PARAMETER_TYPE_SRV;parameters[12].Descriptor.ShaderRegister=6;
        parameters[13].ParameterType=D3D12_ROOT_PARAMETER_TYPE_UAV;parameters[13].Descriptor.ShaderRegister=6;
        for(std::uint32_t index=14;index<17;++index)
        {
            parameters[index].ParameterType=D3D12_ROOT_PARAMETER_TYPE_SRV;
            parameters[index].Descriptor.ShaderRegister=index-7;
        }
        D3D12_ROOT_SIGNATURE_DESC root{};root.NumParameters=17;root.pParameters=parameters;
        ComPtr<ID3DBlob> serialized,error;
        Check(D3D12SerializeRootSignature(&root,D3D_ROOT_SIGNATURE_VERSION_1,&serialized,&error),"Serialize room root");
        Check(device->CreateRootSignature(0,serialized->GetBufferPointer(),serialized->GetBufferSize(),IID_PPV_ARGS(&root_)),"Create room root");
        D3D12_COMPUTE_PIPELINE_STATE_DESC compute{};compute.pRootSignature=root_.Get();
        using namespace room_shaders;
        compute.CS={LineBudgetCS,sizeof(LineBudgetCS)};
        Check(device->CreateComputePipelineState(&compute,IID_PPV_ARGS(&lineBudgetPipeline_)),"Create emitter energy conservation pass");
        compute.CS={DirectCS,sizeof(DirectCS)};
        Check(device->CreateComputePipelineState(&compute,IID_PPV_ARGS(&directPipeline_)),"Create direct lighting");
        compute.CS={BounceStepCS,sizeof(BounceStepCS)};
        Check(device->CreateComputePipelineState(&compute,IID_PPV_ARGS(&bounceStepPipe_)),"Create changing diffuse transport");
        compute.CS={GatherCS,sizeof(GatherCS)};
        Check(device->CreateComputePipelineState(&compute,IID_PPV_ARGS(&gatherPipeline_)),"Create dense diffuse gather");
        D3D12_GRAPHICS_PIPELINE_STATE_DESC graphics{};graphics.pRootSignature=root_.Get();
        graphics.VS={FullscreenVS,sizeof(FullscreenVS)};
        graphics.PS={ScenePS,sizeof(ScenePS)};
        graphics.BlendState.RenderTarget[0].RenderTargetWriteMask=D3D12_COLOR_WRITE_ENABLE_ALL;
        graphics.SampleMask=UINT_MAX;graphics.RasterizerState.FillMode=D3D12_FILL_MODE_SOLID;graphics.RasterizerState.CullMode=D3D12_CULL_MODE_NONE;graphics.RasterizerState.DepthClipEnable=TRUE;
        graphics.PrimitiveTopologyType=D3D12_PRIMITIVE_TOPOLOGY_TYPE_TRIANGLE;graphics.NumRenderTargets=1;graphics.RTVFormats[0]=DXGI_FORMAT_R16G16B16A16_FLOAT;graphics.SampleDesc.Count=1;
        Check(device->CreateGraphicsPipelineState(&graphics,IID_PPV_ARGS(&scenePipeline_)),"Create refracted physical scene");

    }
    void BakedRoomScene::UpdateAfterGpu(std::uint32_t slot,const visualizer::TrailFrame* frame,std::uint32_t width,std::uint32_t height,scene::EyePose eye,
                          std::span<const visualizer::TrailPoint> trail,std::span<const visualizer::TrailPoint> sweep,const scene::WallField& wallField,const stroke::View* strokeView)
    {
        if(!width || !height) throw std::runtime_error("Physical room requires a nonempty viewport");
        if(!scene::ValidWallField(wallField))
            throw std::invalid_argument("Invalid wall field");
        slot_=slot;width_=width;height_=height;eye_=eye;
        if(wallAlbedo_!=wallField.albedo || !wallPasses_) {
            wallAlbedo_=wallField.albedo;
            const double albedo=*std::max_element(
                wallAlbedo_.begin(),wallAlbedo_.end());
            const double ratio=(1-scene::BaseReflectance)*
                std::min(1.0,albedo+scene::AlbedoVariation)*maxRowSum_;
            wallPasses_=ratio>0?static_cast<std::uint32_t>(std::max(0.0,
                std::ceil(std::log(std::numeric_limits<float>::epsilon()*
                    (1-ratio))/std::log(ratio))-1)):0;
        }
        scene::Light light;light.position={0,0,scene::BaseLightZmm};light.radius=1;
        if(frame) light=scene::MakeLight(frame->dotXmm,frame->dotYmm,2*frame->dotRadiusMm,{frame->red,frame->green,frame->blue},frame->dotZmm);
        physicalLight_=light;
        const auto worldLines=scene::BuildLineLights(trail,sweep);
        const auto tree=scene::BuildTubeBvh(worldLines);treeCount_=static_cast<std::uint32_t>(tree.size());
        const auto treeCapacity=std::bit_ceil(
            std::max<std::size_t>(1,tree.size()));
        if(treeCapacity>treeCapacity_[slot]) {
            tubeTrees_[slot]=Buffer(device_.Get(),treeCapacity*sizeof(scene::TubeBvhNode),true);treeCapacity_[slot]=treeCapacity;
        }
        if(!tree.empty()) {
            void* nodes{};D3D12_RANGE noRead{0,0};Check(tubeTrees_[slot]->Map(0,&noRead,&nodes),"Map refracted-visibility BVH");
            std::memcpy(nodes,tree.data(),tree.size()*sizeof(scene::TubeBvhNode));tubeTrees_[slot]->Unmap(0,nullptr);
        }
        if(worldLines.size()>std::numeric_limits<UINT>::max()) throw std::runtime_error("Too many world trail segments for DX12");
        lineCount_=static_cast<std::uint32_t>(worldLines.size());
        const auto capacity=std::bit_ceil(
            std::max<std::size_t>(1,worldLines.size()));
        if(capacity>lineCapacity_[slot]) { lines_[slot]=Buffer(device_.Get(),capacity*sizeof(GpuLine),true);lineBudgets_[slot]=Buffer(device_.Get(),capacity*sizeof(float),false);lineCapacity_[slot]=capacity; }
        void* upload{};D3D12_RANGE noRead{0,0};Check(lines_[slot]->Map(0,&noRead,&upload),"Map tube upload");
        auto* destination=static_cast<GpuLine*>(upload);
        for(const auto& line:worldLines) *destination++={
            {static_cast<float>(line.startPoint.x),static_cast<float>(line.startPoint.y),static_cast<float>(line.startPoint.z),static_cast<float>(line.startRadius)},
            {static_cast<float>(line.endPoint.x),static_cast<float>(line.endPoint.y),static_cast<float>(line.endPoint.z),static_cast<float>(line.endRadius)},
            {static_cast<float>(line.startNitMm[0]),static_cast<float>(line.startNitMm[1]),static_cast<float>(line.startNitMm[2]),0},
            {static_cast<float>(line.endNitMm[0]),static_cast<float>(line.endNitMm[1]),static_cast<float>(line.endNitMm[2]),0},
            {static_cast<float>(line.startNits[0]*line.startEmitScale),static_cast<float>(line.startNits[1]*line.startEmitScale),static_cast<float>(line.startNits[2]*line.startEmitScale),static_cast<float>(line.startOpacity)},
            {static_cast<float>(line.endNits[0]*line.endEmitScale),static_cast<float>(line.endNits[1]*line.endEmitScale),static_cast<float>(line.endNits[2]*line.endEmitScale),static_cast<float>(line.endOpacity)}};
        lines_[slot]->Unmap(0,nullptr);
        const auto uploadStroke=[&](ComPtr<ID3D12Resource>& buffer,
            std::size_t& held,std::size_t count,std::size_t stride,const void* source)
        {
            const auto required=std::bit_ceil(std::max<std::size_t>(1,count));
            if(required>held)
            {buffer=Buffer(device_.Get(),required*stride,true);held=required;}
            if(count)
            {
                void* target{};D3D12_RANGE noRead{0,0};
                Check(buffer->Map(0,&noRead,&target),"Map wall stroke upload");
                std::memcpy(target,source,count*stride);buffer->Unmap(0,nullptr);
            }
        };
        const std::size_t shapeCount=strokeView?strokeView->shapes.size():0;
        const std::size_t rangeCount=strokeView?strokeView->ranges.size():0;
        const std::size_t indexCount=strokeView?strokeView->indices.size():0;
        const std::uint64_t strokeVersion=strokeView?strokeView->version:0;
        if(!strokeUploaded_[slot] || strokeVersion_[slot]!=strokeVersion)
        {
            uploadStroke(strokeShapes_[slot],strokeShapeCap_[slot],shapeCount,
                sizeof(stroke::Shape),strokeView?strokeView->shapes.data():nullptr);
            uploadStroke(strokeRanges_[slot],strokeRangeCap_[slot],rangeCount,
                sizeof(stroke::TileRange),strokeView?strokeView->ranges.data():nullptr);
            uploadStroke(strokeIndices_[slot],strokeIndexCap_[slot],indexCount,
                sizeof(std::uint32_t),strokeView?strokeView->indices.data():nullptr);
            strokeVersion_[slot]=strokeVersion;
            strokeUploaded_[slot]=true;
        }
        Constants constants{
            static_cast<float>(scene::ScreenArcWidthMm),
            static_cast<float>(scene::ScreenHeightMm),
            static_cast<float>(scene::ScreenCurveRadiusMm),
            static_cast<float>(scene::BackWallMm),
            static_cast<float>(width),static_cast<float>(height),
            static_cast<float>(scene::ScreenHalfChordMm()),
            static_cast<float>(scene::FrontEdgeZmm()),
            static_cast<float>(eye.position.x),
            static_cast<float>(eye.position.y),
            static_cast<float>(eye.position.z),0,
            static_cast<float>(light.position.x),
            static_cast<float>(light.position.y),
            static_cast<float>(light.position.z),
            static_cast<float>(light.radius),
            static_cast<float>(light.intensityRgb[0]),
            static_cast<float>(light.intensityRgb[1]),
            static_cast<float>(light.intensityRgb[2]),frame?1.0f:0.0f,
            scene::Roughness,scene::BaseReflectance,scene::NormalStrength,
            static_cast<float>(scene::PatchSide),
            static_cast<float>(scene::PaneThicknessMm),
            static_cast<float>(scene::PaneRefractiveIndex),
            static_cast<float>(scene::PaneAbsorptionPerMm),0,
            lineCount_,scene::LightingSide,treeCount_,debugView_,
            wallField.timeSec,
            {wallField.bands[0],wallField.bands[1],wallField.bands[2]},
            wallField.level,wallField.balance,wallField.entropy,
            wallPasses_,{wallAlbedo_[0],wallAlbedo_[1],wallAlbedo_[2]},0,
            strokeView?strokeView->scale:0,
            strokeView?strokeView->width:0,
            strokeView?strokeView->height:0,
            strokeView?strokeView->opacity:0,
            strokeView?strokeView->tilePx:1,
            strokeView?strokeView->tileCols:0,
            strokeView?strokeView->tileRows:0,
            static_cast<std::uint32_t>(shapeCount),
            strokeView && strokeView->paintEnabled &&
                shapeCount && rangeCount?1u:0u,{}};
        static_assert(sizeof(constants)<=256);std::memcpy(mapped_+slot*256,&constants,sizeof(constants));
    }
    void BakedRoomScene::Bind(ID3D12GraphicsCommandList* commands,bool compute)
    {
        const auto cb=constants_->GetGPUVirtualAddress()+slot_*256;
        if(compute) {
            commands->SetComputeRootSignature(root_.Get());commands->SetComputeRootConstantBufferView(0,cb);
            commands->SetComputeRootShaderResourceView(1,patches_->GetGPUVirtualAddress());commands->SetComputeRootUnorderedAccessView(2,wallReflect_->GetGPUVirtualAddress());
            commands->SetComputeRootUnorderedAccessView(3,direct_->GetGPUVirtualAddress());commands->SetComputeRootUnorderedAccessView(4,bounce_->GetGPUVirtualAddress());
            commands->SetComputeRootShaderResourceView(8,wallSamples_->GetGPUVirtualAddress());commands->SetComputeRootShaderResourceView(9,wallGather_->GetGPUVirtualAddress());commands->SetComputeRootUnorderedAccessView(10,wallAtlas_->GetGPUVirtualAddress());
            commands->SetComputeRootShaderResourceView(5,lines_[slot_]->GetGPUVirtualAddress());commands->SetComputeRootUnorderedAccessView(6,lineIrradiance_->GetGPUVirtualAddress());commands->SetComputeRootUnorderedAccessView(7,lineBudgets_[slot_]->GetGPUVirtualAddress());
            commands->SetComputeRootShaderResourceView(11,tubeTrees_[slot_]->GetGPUVirtualAddress());
            commands->SetComputeRootShaderResourceView(12,factors_->GetGPUVirtualAddress());
            commands->SetComputeRootUnorderedAccessView(13,bounceWork_->GetGPUVirtualAddress());
            commands->SetComputeRootShaderResourceView(14,strokeShapes_[slot_]->GetGPUVirtualAddress());
            commands->SetComputeRootShaderResourceView(15,strokeRanges_[slot_]->GetGPUVirtualAddress());
            commands->SetComputeRootShaderResourceView(16,strokeIndices_[slot_]->GetGPUVirtualAddress());
        } else {
            commands->SetGraphicsRootSignature(root_.Get());commands->SetGraphicsRootConstantBufferView(0,cb);
            commands->SetGraphicsRootShaderResourceView(1,patches_->GetGPUVirtualAddress());commands->SetGraphicsRootUnorderedAccessView(2,wallReflect_->GetGPUVirtualAddress());
            commands->SetGraphicsRootUnorderedAccessView(3,direct_->GetGPUVirtualAddress());commands->SetGraphicsRootUnorderedAccessView(4,
                (wallPasses_%2?bounceWork_:bounce_)->GetGPUVirtualAddress());
            commands->SetGraphicsRootShaderResourceView(8,wallSamples_->GetGPUVirtualAddress());commands->SetGraphicsRootShaderResourceView(9,wallGather_->GetGPUVirtualAddress());commands->SetGraphicsRootUnorderedAccessView(10,wallAtlas_->GetGPUVirtualAddress());
            commands->SetGraphicsRootShaderResourceView(5,lines_[slot_]->GetGPUVirtualAddress());commands->SetGraphicsRootUnorderedAccessView(6,lineIrradiance_->GetGPUVirtualAddress());commands->SetGraphicsRootUnorderedAccessView(7,lineBudgets_[slot_]->GetGPUVirtualAddress());
            commands->SetGraphicsRootShaderResourceView(11,tubeTrees_[slot_]->GetGPUVirtualAddress());
            commands->SetGraphicsRootShaderResourceView(12,factors_->GetGPUVirtualAddress());
            commands->SetGraphicsRootUnorderedAccessView(13,bounceWork_->GetGPUVirtualAddress());
            commands->SetGraphicsRootShaderResourceView(14,strokeShapes_[slot_]->GetGPUVirtualAddress());
            commands->SetGraphicsRootShaderResourceView(15,strokeRanges_[slot_]->GetGPUVirtualAddress());
            commands->SetGraphicsRootShaderResourceView(16,strokeIndices_[slot_]->GetGPUVirtualAddress());
        }
    }
    void BakedRoomScene::PrepareLighting(ID3D12GraphicsCommandList* commands)
    {
        if(!staticUploaded_) {
            for(const auto& pair:staticUploads_) {
                commands->CopyBufferRegion(pair[1].Get(),0,pair[0].Get(),0,pair[0]->GetDesc().Width);
                D3D12_RESOURCE_BARRIER b{};b.Type=D3D12_RESOURCE_BARRIER_TYPE_TRANSITION;b.Transition.pResource=pair[1].Get();
                b.Transition.StateBefore=D3D12_RESOURCE_STATE_COPY_DEST;
                b.Transition.StateAfter=D3D12_RESOURCE_STATE_NON_PIXEL_SHADER_RESOURCE|D3D12_RESOURCE_STATE_PIXEL_SHADER_RESOURCE;
                b.Transition.Subresource=D3D12_RESOURCE_BARRIER_ALL_SUBRESOURCES;commands->ResourceBarrier(1,&b);
            }
            staticUploaded_=true;
        }
        Barrier(commands,direct_.Get());Barrier(commands,bounce_.Get());Barrier(commands,lineIrradiance_.Get());Barrier(commands,wallAtlas_.Get());Barrier(commands,wallReflect_.Get());Bind(commands,true);
        if(lineCount_) {
            Barrier(commands,lineBudgets_[slot_].Get());commands->SetPipelineState(lineBudgetPipeline_.Get());commands->Dispatch((lineCount_+63)/64,1,1);Barrier(commands,lineBudgets_[slot_].Get());
        }
        commands->SetPipelineState(directPipeline_.Get());commands->Dispatch((scene::PatchCount+63)/64,1,1);Barrier(commands,direct_.Get());Barrier(commands,lineIrradiance_.Get());
        Barrier(commands,wallReflect_.Get());
        Barrier(commands,bounceWork_.Get());
        Barrier(commands,bounce_.Get());
        ID3D12Resource* source=bounce_.Get();
        ID3D12Resource* target=bounceWork_.Get();
        commands->SetPipelineState(bounceStepPipe_.Get());
        for(std::uint32_t pass=0;pass<wallPasses_;++pass) {
            commands->SetComputeRootUnorderedAccessView(4,source->GetGPUVirtualAddress());
            commands->SetComputeRootUnorderedAccessView(13,target->GetGPUVirtualAddress());
            commands->Dispatch((scene::PatchCount+63)/64,1,1);
            Barrier(commands,target);
            std::swap(source,target);
        }
        commands->SetComputeRootUnorderedAccessView(4,source->GetGPUVirtualAddress());
        commands->SetPipelineState(gatherPipeline_.Get());commands->Dispatch((scene::LightingCount+63)/64,1,1);Barrier(commands,wallAtlas_.Get());
    }
    void BakedRoomScene::DrawScene(ID3D12GraphicsCommandList* commands)
    {
        Bind(commands,false);commands->SetPipelineState(scenePipeline_.Get());commands->IASetPrimitiveTopology(D3D_PRIMITIVE_TOPOLOGY_TRIANGLELIST);commands->DrawInstanced(3,1,0,0);
    }
}
