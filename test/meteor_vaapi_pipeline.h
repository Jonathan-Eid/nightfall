// Pipelined Intel VA-API bridge (included by meteor_vulkan_vaapi_probe.cpp in
// METEOR_MONADO_BRIDGE builds only).
//
// The serial path spent ~36 ms per 4096x2176 frame: GPU pack, a 35 MB RGBA CPU
// copy, VA VPP RGBA->NV12 and a fully synchronous HEVC encode. Here:
//   stage 1 (Monado's submit call): pack the eyes, convert to NV12 in Vulkan
//     compute into a host-cached slot, wait for the GPU, return to Monado;
//   stage 2 (encoder thread): encode with async_depth 2 so the media engine
//     overlaps consecutive frames.
// By default the shader writes straight into the encoder's input: each NV12
// slot is a padded linear Vulkan buffer exported as DMA-BUF and imported as a VA
// surface, and the slot returns to the pool only when FFmpeg releases the frame.
// That removes the ~7 ms (4096x2176) CPU copy per frame that capped the old
// path near 90 fps. METEOR_XR_VAAPI_ZERO_COPY=0, or any export/import failure,
// falls back to copying a host-cached slot into a VA pool surface.
// Packets leave in submit order, exactly one per frame, through the deferred
// callback that owns that frame's poses (see meteor_encode_deferred_v1).
#pragma once
#include "meteor_nv12.comp.h"
#include <condition_variable>
#include <deque>
#include <mutex>

struct MeteorVaapiSlotRelease {
    std::mutex *mutex;
    std::condition_variable *wake;
    bool *busy;
};

// FFmpeg frees a zero-copy frame once the encoder no longer reads its surface.
static void meteor_vaapi_release_slot(void *opaque,uint8_t *) {
    auto *release=static_cast<MeteorVaapiSlotRelease*>(opaque);
    {std::lock_guard<std::mutex> lock(*release->mutex);*release->busy=false;}
    release->wake->notify_all();
}

struct MeteorVaapiPipelineJob {
    int slot;
    meteor_encoded_callback_v1 callback;
    void *context;
    uint64_t frame_id;
    Clock::time_point ready;
};

static int meteor_vaapi_pipelined_bridge(FFmpeg &api,AVBufferRef *hardware,VADisplay display,VkPhysicalDevice gpu,
                                         VkDevice device,VkQueue queue,uint32_t family,
                                         const VkPhysicalDeviceMemoryProperties &memory_properties,
                                         int width,int height,bool hevc,const char *output_path) {
    // Copy path: one slot uploading, one filling. Zero-copy: one filling plus up
    // to three held by the encoder (async_depth 2 and the frame being drained).
    constexpr int max_slots=4;
    int slot_count=2;
    const uint32_t eye_size=width/2,eye_height=height;
    require(meteor_eye_size_valid(eye_size)&&meteor_eye_size_valid(eye_height),"Invalid XR eye dimensions");
    require(width%8==0 && height%2==0,"NV12 conversion needs width%8 and even height");
    require(meteor_eye_formats_compatible(request.eye_formats[0],request.eye_formats[1]),"Mixed source transfer functions");
    const VkFormat packed_format=meteor_eye_format_srgb(request.eye_formats[0])?VK_FORMAT_R8G8B8A8_SRGB:VK_FORMAT_R8G8B8A8_UNORM;
    auto find_memory=[&](uint32_t bits,VkMemoryPropertyFlags needed,VkMemoryPropertyFlags preferred) {
        uint32_t chosen=memory_properties.memoryTypeCount;
        for(uint32_t i=0;i<memory_properties.memoryTypeCount;++i) {
            const VkMemoryPropertyFlags flags=memory_properties.memoryTypes[i].propertyFlags;
            if(!(bits&(1u<<i)) || (flags&needed)!=needed) continue;
            if(chosen==memory_properties.memoryTypeCount) chosen=i;
            if((flags&preferred)==preferred) {chosen=i;break;}
        }
        require(chosen<memory_properties.memoryTypeCount,"No suitable Vulkan memory type");
        return chosen;
    };

    // Packed stereo image: SRGB/UNORM for composition, read back through a UNORM
    // view so the display bytes reach the encoder unchanged.
    VkImageCreateInfo packed_info{VK_STRUCTURE_TYPE_IMAGE_CREATE_INFO};packed_info.imageType=VK_IMAGE_TYPE_2D;
    packed_info.flags=VK_IMAGE_CREATE_MUTABLE_FORMAT_BIT;
    packed_info.format=packed_format;packed_info.extent={uint32_t(width),uint32_t(height),1};
    packed_info.mipLevels=1;packed_info.arrayLayers=1;packed_info.samples=VK_SAMPLE_COUNT_1_BIT;packed_info.tiling=VK_IMAGE_TILING_OPTIMAL;
    packed_info.usage=VK_IMAGE_USAGE_TRANSFER_DST_BIT|VK_IMAGE_USAGE_TRANSFER_SRC_BIT|VK_IMAGE_USAGE_COLOR_ATTACHMENT_BIT|VK_IMAGE_USAGE_SAMPLED_BIT;
    VkImage packed;VK_CHECK(vkCreateImage(device,&packed_info,nullptr,&packed));
    VkMemoryRequirements packed_requirements;vkGetImageMemoryRequirements(device,packed,&packed_requirements);
    VkMemoryAllocateInfo packed_allocation{VK_STRUCTURE_TYPE_MEMORY_ALLOCATE_INFO};packed_allocation.allocationSize=packed_requirements.size;
    packed_allocation.memoryTypeIndex=find_memory(packed_requirements.memoryTypeBits,VK_MEMORY_PROPERTY_DEVICE_LOCAL_BIT,VK_MEMORY_PROPERTY_DEVICE_LOCAL_BIT);
    VkDeviceMemory packed_memory;VK_CHECK(vkAllocateMemory(device,&packed_allocation,nullptr,&packed_memory));VK_CHECK(vkBindImageMemory(device,packed,packed_memory,0));
    VkImageViewCreateInfo view_info{VK_STRUCTURE_TYPE_IMAGE_VIEW_CREATE_INFO};view_info.image=packed;view_info.viewType=VK_IMAGE_VIEW_TYPE_2D;
    view_info.format=VK_FORMAT_R8G8B8A8_UNORM;view_info.subresourceRange={VK_IMAGE_ASPECT_COLOR_BIT,0,1,0,1};
    VkImageView packed_view;VK_CHECK(vkCreateImageView(device,&view_info,nullptr,&packed_view));
    VkSamplerCreateInfo sampler_info{VK_STRUCTURE_TYPE_SAMPLER_CREATE_INFO};sampler_info.magFilter=sampler_info.minFilter=VK_FILTER_NEAREST;
    sampler_info.addressModeU=sampler_info.addressModeV=sampler_info.addressModeW=VK_SAMPLER_ADDRESS_MODE_CLAMP_TO_EDGE;
    VkSampler sampler;VK_CHECK(vkCreateSampler(device,&sampler_info,nullptr,&sampler));
    MeteorQuadCompositor quads;bool quad_initialized=false;
    uint32_t previous_quads=UINT32_MAX,previous_projection=UINT32_MAX;

    // NV12 slots written by the conversion shader: exported VA input surfaces
    // (zero-copy) or host-cached buffers copied by the encoder thread.
    VkDeviceSize nv12_size=0;uint32_t nv12_pitch=uint32_t(width);
    VkBuffer nv12_buffers[max_slots]{};VkDeviceMemory nv12_memory[max_slots]{};const uint8_t *nv12_pixels[max_slots]{};
    VASurfaceID nv12_surfaces[max_slots];std::fill(nv12_surfaces,nv12_surfaces+max_slots,VASurfaceID(VA_INVALID_SURFACE));
    auto destroy_slots=[&] {
        for(int slot=0;slot<max_slots;++slot) {
            if(nv12_surfaces[slot]!=VA_INVALID_SURFACE) vaDestroySurfaces(display,&nv12_surfaces[slot],1);
            if(nv12_pixels[slot]) vkUnmapMemory(device,nv12_memory[slot]);
            if(nv12_buffers[slot]) vkDestroyBuffer(device,nv12_buffers[slot],nullptr);
            if(nv12_memory[slot]) vkFreeMemory(device,nv12_memory[slot],nullptr);
            nv12_surfaces[slot]=VA_INVALID_SURFACE;nv12_pixels[slot]=nullptr;nv12_buffers[slot]=VK_NULL_HANDLE;nv12_memory[slot]=VK_NULL_HANDLE;
        }
    };
    auto create_slots=[&](bool exported) {
        slot_count=exported?max_slots:2;
        // VA rejects or misreads unpadded linear NV12 at widths like 3552.
        nv12_pitch=exported?(uint32_t(width)+255u)/256u*256u:uint32_t(width);
        nv12_size=VkDeviceSize(nv12_pitch)*height*3/2;
        auto get_fd=exported?reinterpret_cast<PFN_vkGetMemoryFdKHR>(vkGetDeviceProcAddr(device,"vkGetMemoryFdKHR")):nullptr;
        require(!exported || get_fd,"vkGetMemoryFdKHR is unavailable");
        require(nv12_size<=UINT32_MAX,"NV12 surface too large for a VA descriptor");
        for(int slot=0;slot<slot_count;++slot) {
            VkExternalMemoryBufferCreateInfo external{VK_STRUCTURE_TYPE_EXTERNAL_MEMORY_BUFFER_CREATE_INFO};
            external.handleTypes=VK_EXTERNAL_MEMORY_HANDLE_TYPE_DMA_BUF_BIT_EXT;
            VkBufferCreateInfo info{VK_STRUCTURE_TYPE_BUFFER_CREATE_INFO};info.pNext=exported?&external:nullptr;
            info.size=nv12_size;info.usage=VK_BUFFER_USAGE_STORAGE_BUFFER_BIT;info.sharingMode=VK_SHARING_MODE_EXCLUSIVE;
            VK_CHECK(vkCreateBuffer(device,&info,nullptr,&nv12_buffers[slot]));
            VkMemoryRequirements requirements;vkGetBufferMemoryRequirements(device,nv12_buffers[slot],&requirements);
            VkMemoryAllocateInfo allocation{VK_STRUCTURE_TYPE_MEMORY_ALLOCATE_INFO};allocation.allocationSize=requirements.size;
            VkMemoryDedicatedAllocateInfo dedicated{VK_STRUCTURE_TYPE_MEMORY_DEDICATED_ALLOCATE_INFO};dedicated.buffer=nv12_buffers[slot];
            VkExportMemoryAllocateInfo export_info{VK_STRUCTURE_TYPE_EXPORT_MEMORY_ALLOCATE_INFO};
            export_info.pNext=&dedicated;export_info.handleTypes=VK_EXTERNAL_MEMORY_HANDLE_TYPE_DMA_BUF_BIT_EXT;
            if(exported) {
                // Host-visible coherent, uncached memory: on Arc 140V (Xe2) plain
                // device-local memory may be compressed, and VA encodes garbage
                // from it even though Vulkan reads it back correctly.
                uint32_t chosen=memory_properties.memoryTypeCount;
                const VkMemoryPropertyFlags needed=VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT|VK_MEMORY_PROPERTY_HOST_COHERENT_BIT;
                for(uint32_t i=0;i<memory_properties.memoryTypeCount;++i) {
                    const VkMemoryPropertyFlags flags=memory_properties.memoryTypes[i].propertyFlags;
                    if(!(requirements.memoryTypeBits&(1u<<i)) || (flags&needed)!=needed) continue;
                    if(chosen==memory_properties.memoryTypeCount || !(flags&VK_MEMORY_PROPERTY_HOST_CACHED_BIT)) {chosen=i;}
                    if(!(flags&VK_MEMORY_PROPERTY_HOST_CACHED_BIT)) break;
                }
                require(chosen<memory_properties.memoryTypeCount,"No host-coherent memory for DMA-BUF export");
                allocation.memoryTypeIndex=chosen;allocation.pNext=&export_info;
            } else {
                allocation.memoryTypeIndex=find_memory(requirements.memoryTypeBits,VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT|VK_MEMORY_PROPERTY_HOST_COHERENT_BIT,
                                                       VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT|VK_MEMORY_PROPERTY_HOST_COHERENT_BIT|VK_MEMORY_PROPERTY_HOST_CACHED_BIT);
            }
            VK_CHECK(vkAllocateMemory(device,&allocation,nullptr,&nv12_memory[slot]));VK_CHECK(vkBindBufferMemory(device,nv12_buffers[slot],nv12_memory[slot],0));
            if(!exported) {
                void *mapped=nullptr;VK_CHECK(vkMapMemory(device,nv12_memory[slot],0,VK_WHOLE_SIZE,0,&mapped));nv12_pixels[slot]=static_cast<const uint8_t*>(mapped);
                continue;
            }
            VkMemoryGetFdInfoKHR fd_info{VK_STRUCTURE_TYPE_MEMORY_GET_FD_INFO_KHR};fd_info.memory=nv12_memory[slot];
            fd_info.handleType=VK_EXTERNAL_MEMORY_HANDLE_TYPE_DMA_BUF_BIT_EXT;
            int fd=-1;VK_CHECK(get_fd(device,&fd_info,&fd));
            VADRMPRIMESurfaceDescriptor shared{};shared.fourcc=VA_FOURCC_NV12;shared.width=width;shared.height=height;
            shared.num_objects=1;shared.objects[0].fd=fd;shared.objects[0].size=uint32_t(requirements.size);
            shared.objects[0].drm_format_modifier=DRM_FORMAT_MOD_LINEAR;
            shared.num_layers=1;shared.layers[0].drm_format=DRM_FORMAT_NV12;shared.layers[0].num_planes=2;
            shared.layers[0].offset[1]=nv12_pitch*uint32_t(height);shared.layers[0].pitch[0]=shared.layers[0].pitch[1]=nv12_pitch;
            VASurfaceAttrib attributes[2]{};
            attributes[0].type=VASurfaceAttribMemoryType;attributes[0].flags=VA_SURFACE_ATTRIB_SETTABLE;
            attributes[0].value.type=VAGenericValueTypeInteger;attributes[0].value.value.i=VA_SURFACE_ATTRIB_MEM_TYPE_DRM_PRIME_2;
            attributes[1].type=VASurfaceAttribExternalBufferDescriptor;attributes[1].flags=VA_SURFACE_ATTRIB_SETTABLE;
            attributes[1].value.type=VAGenericValueTypePointer;attributes[1].value.value.p=&shared;
            const VAStatus imported=vaCreateSurfaces(display,VA_RT_FORMAT_YUV420,width,height,&nv12_surfaces[slot],1,attributes,2);
            close(fd);
            require(imported==VA_STATUS_SUCCESS,std::string("VA import of NV12 DMA-BUF failed: ")+vaErrorStr(imported));
        }
    };
    const char *zero_copy_setting=std::getenv("METEOR_XR_VAAPI_ZERO_COPY");
    bool zero_copy=!(zero_copy_setting && !std::strcmp(zero_copy_setting,"0"));
    if(zero_copy) {
        try {create_slots(true);}
        catch(const std::exception &error) {
            std::fprintf(stderr,"METEOR_VAAPI_ZERO_COPY unavailable: %s; copying through the CPU\n",error.what());
            destroy_slots();zero_copy=false;
        }
    }
    if(!zero_copy) create_slots(false);

    // RGBA -> NV12 compute pipeline.
    VkDescriptorSetLayoutBinding bindings[2]{};
    bindings[0].binding=0;bindings[0].descriptorType=VK_DESCRIPTOR_TYPE_COMBINED_IMAGE_SAMPLER;bindings[0].descriptorCount=1;bindings[0].stageFlags=VK_SHADER_STAGE_COMPUTE_BIT;
    bindings[1].binding=1;bindings[1].descriptorType=VK_DESCRIPTOR_TYPE_STORAGE_BUFFER;bindings[1].descriptorCount=1;bindings[1].stageFlags=VK_SHADER_STAGE_COMPUTE_BIT;
    VkDescriptorSetLayoutCreateInfo set_info{VK_STRUCTURE_TYPE_DESCRIPTOR_SET_LAYOUT_CREATE_INFO};set_info.bindingCount=2;set_info.pBindings=bindings;
    VkDescriptorSetLayout set_layout;VK_CHECK(vkCreateDescriptorSetLayout(device,&set_info,nullptr,&set_layout));
    VkPushConstantRange push{VK_SHADER_STAGE_COMPUTE_BIT,0,16};
    VkPipelineLayoutCreateInfo layout_info{VK_STRUCTURE_TYPE_PIPELINE_LAYOUT_CREATE_INFO};layout_info.setLayoutCount=1;layout_info.pSetLayouts=&set_layout;
    layout_info.pushConstantRangeCount=1;layout_info.pPushConstantRanges=&push;
    VkPipelineLayout pipeline_layout;VK_CHECK(vkCreatePipelineLayout(device,&layout_info,nullptr,&pipeline_layout));
    VkShaderModuleCreateInfo shader_info{VK_STRUCTURE_TYPE_SHADER_MODULE_CREATE_INFO};shader_info.codeSize=sizeof(meteor_nv12_comp);shader_info.pCode=meteor_nv12_comp;
    VkShaderModule shader;VK_CHECK(vkCreateShaderModule(device,&shader_info,nullptr,&shader));
    VkComputePipelineCreateInfo compute_info{VK_STRUCTURE_TYPE_COMPUTE_PIPELINE_CREATE_INFO};compute_info.layout=pipeline_layout;
    compute_info.stage={VK_STRUCTURE_TYPE_PIPELINE_SHADER_STAGE_CREATE_INFO};compute_info.stage.stage=VK_SHADER_STAGE_COMPUTE_BIT;
    compute_info.stage.module=shader;compute_info.stage.pName="main";
    VkPipeline pipeline;VK_CHECK(vkCreateComputePipelines(device,VK_NULL_HANDLE,1,&compute_info,nullptr,&pipeline));
    VkDescriptorPoolSize pool_sizes[2]{{VK_DESCRIPTOR_TYPE_COMBINED_IMAGE_SAMPLER,max_slots},{VK_DESCRIPTOR_TYPE_STORAGE_BUFFER,max_slots}};
    VkDescriptorPoolCreateInfo pool_info{VK_STRUCTURE_TYPE_DESCRIPTOR_POOL_CREATE_INFO};pool_info.maxSets=max_slots;pool_info.poolSizeCount=2;pool_info.pPoolSizes=pool_sizes;
    VkDescriptorPool descriptor_pool;VK_CHECK(vkCreateDescriptorPool(device,&pool_info,nullptr,&descriptor_pool));
    VkDescriptorSet sets[max_slots];
    for(int slot=0;slot<slot_count;++slot) {
        VkDescriptorSetAllocateInfo allocation{VK_STRUCTURE_TYPE_DESCRIPTOR_SET_ALLOCATE_INFO};allocation.descriptorPool=descriptor_pool;
        allocation.descriptorSetCount=1;allocation.pSetLayouts=&set_layout;VK_CHECK(vkAllocateDescriptorSets(device,&allocation,&sets[slot]));
        VkDescriptorImageInfo image_descriptor{sampler,packed_view,VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL};
        VkDescriptorBufferInfo buffer_descriptor{nv12_buffers[slot],0,nv12_size};
        VkWriteDescriptorSet writes[2]{{VK_STRUCTURE_TYPE_WRITE_DESCRIPTOR_SET},{VK_STRUCTURE_TYPE_WRITE_DESCRIPTOR_SET}};
        writes[0].dstSet=sets[slot];writes[0].dstBinding=0;writes[0].descriptorCount=1;writes[0].descriptorType=VK_DESCRIPTOR_TYPE_COMBINED_IMAGE_SAMPLER;writes[0].pImageInfo=&image_descriptor;
        writes[1].dstSet=sets[slot];writes[1].dstBinding=1;writes[1].descriptorCount=1;writes[1].descriptorType=VK_DESCRIPTOR_TYPE_STORAGE_BUFFER;writes[1].pBufferInfo=&buffer_descriptor;
        vkUpdateDescriptorSets(device,2,writes,0,nullptr);
    }
    VkCommandPoolCreateInfo command_pool_info{VK_STRUCTURE_TYPE_COMMAND_POOL_CREATE_INFO};command_pool_info.flags=VK_COMMAND_POOL_CREATE_RESET_COMMAND_BUFFER_BIT;command_pool_info.queueFamilyIndex=family;
    VkCommandPool command_pool;VK_CHECK(vkCreateCommandPool(device,&command_pool_info,nullptr,&command_pool));
    VkCommandBufferAllocateInfo command_info{VK_STRUCTURE_TYPE_COMMAND_BUFFER_ALLOCATE_INFO};command_info.commandPool=command_pool;command_info.level=VK_COMMAND_BUFFER_LEVEL_PRIMARY;command_info.commandBufferCount=1;
    VkCommandBuffer command;VK_CHECK(vkAllocateCommandBuffers(device,&command_info,&command));
    VkFenceCreateInfo fence_info{VK_STRUCTURE_TYPE_FENCE_CREATE_INFO};VkFence fence;VK_CHECK(vkCreateFence(device,&fence_info,nullptr,&fence));

    // Encoder: same stream contract as the serial path, plus overlapped frames.
    AVBufferRef *frame_pool=api.av_hwframe_ctx_alloc_fn(hardware);require(frame_pool,"Cannot create VA frame pool");
    auto *frame_context=reinterpret_cast<AVHWFramesContext*>(frame_pool->data);
    frame_context->format=AV_PIX_FMT_VAAPI;frame_context->sw_format=AV_PIX_FMT_NV12;
    frame_context->width=width;frame_context->height=height;frame_context->initial_pool_size=6;
    api.check(api.av_hwframe_ctx_init_fn(frame_pool),"VA frame pool initialization");
    const AVCodec *encoder=api.avcodec_find_encoder_by_name_fn(hevc?"hevc_vaapi":"h264_vaapi");require(encoder,"Requested VA-API encoder is absent from system FFmpeg");
    AVCodecContext *encoding=api.avcodec_alloc_context3_fn(encoder);require(encoding,"Cannot allocate encoder");
    encoding->width=width;encoding->height=height;encoding->pix_fmt=AV_PIX_FMT_VAAPI;
    int encoder_hz=72;uint32_t encoder_bitrate=40'000'000;
    if(const char *rate=std::getenv("XRT_COMPOSITOR_NULL_FPS")) {encoder_hz=std::stoi(rate);require(encoder_hz>=20 && encoder_hz<=144,"Invalid XR refresh rate");}
    require(meteor_encoder_bitrate(std::getenv("METEOR_XR_BITRATE_MBPS"),encoder_bitrate,&encoder_bitrate),"Invalid VA-API bitrate");
    const char *foveated=std::getenv("METEOR_XR_FOVEATED_ENCODING");
    require(!foveated || !std::strcmp(foveated,"0"),"VA-API spike does not support foveated QP maps");
    encoding->time_base={1,encoder_hz};encoding->framerate={encoder_hz,1};encoding->bit_rate=encoder_bitrate;
    encoding->gop_size=encoder_hz;encoding->max_b_frames=0;encoding->hw_frames_ctx=api.av_buffer_ref_fn(frame_pool);
    encoding->profile=hevc?AV_PROFILE_HEVC_MAIN:AV_PROFILE_H264_MAIN;
    // Media-engine speed/quality trade (1 = best .. 7 = fastest). On Arc 140V a
    // 4096x2176 HEVC stream at 90 Hz saturates the video engine with the driver
    // default, while level 7 measured 78% busy with equal PSNR at 200 Mbps. Use
    // the fast level only for high pixel rates; METEOR_XR_VAAPI_QUALITY overrides.
    if(double(width)*height*encoder_hz>500e6) encoding->compression_level=7;
    if(const char *quality=std::getenv("METEOR_XR_VAAPI_QUALITY")) {
        encoding->compression_level=std::stoi(quality);require(encoding->compression_level>=1 && encoding->compression_level<=7,"Invalid VA-API quality level");
    }
    encoding->color_range=AVCOL_RANGE_MPEG;encoding->color_primaries=AVCOL_PRI_BT709;
    encoding->color_trc=meteor_eye_format_srgb(request.eye_formats[0])?AVCOL_TRC_IEC61966_2_1:AVCOL_TRC_BT709;encoding->colorspace=AVCOL_SPC_BT709;
    AVDictionary *options=nullptr;
    api.av_dict_set_fn(&options,"rc_mode","CBR",0);api.av_dict_set_fn(&options,"async_depth","2",0);
    std::fprintf(stderr,"VA encoder configuration: codec=%s profile=%d rc=CBR fps=%d dimensions=%dx%d\n",hevc?"hevc":"h264",encoding->profile,encoder_hz,width,height);
    api.check(api.avcodec_open2_fn(encoding,encoder,&options),"Opening hardware encoder");api.av_dict_free_fn(&options);
    std::fprintf(stderr,"Using pipelined GPU NV12 conversion (Intel): slots=%d async_depth=2 quality=%d zero_copy=%d pitch=%u\n",
                 slot_count,encoding->compression_level,zero_copy?1:0,nv12_pitch);
    std::fprintf(stderr,"METEOR_VIDEO_CONFIG eye_size=%u bitrate_bps=%u\n",eye_size,encoder_bitrate);
    std::fprintf(stderr,"METEOR_VIDEO_CODEC codec=%s fps=%d\n",hevc?"h265":"h264",encoder_hz);
    std::fprintf(stderr,"METEOR_ENCODER_INIT backend=vaapi codec=%s width=%d height=%d\n",hevc?"hevc":"h264",width,height);
    std::fprintf(stderr,"METEOR_SOURCE_FORMAT left=%d right=%d packed=%d preserve_display_bytes=1\n",int(request.eye_formats[0]),int(request.eye_formats[1]),int(packed_format));
    std::ofstream output(output_path,std::ios::binary);require(bool(output),"Cannot open encoded output");

    // Hand-off between the submit thread and the encoder thread.
    std::mutex mutex;std::condition_variable wake;
    std::deque<MeteorVaapiPipelineJob> queued;bool slot_busy[max_slots]{};bool stopping=false;std::string failure;
    MeteorVaapiSlotRelease releases[max_slots];
    for(int slot=0;slot<max_slots;++slot) releases[slot]={&mutex,&wake,&slot_busy[slot]};
    bool slot_released[max_slots]{}; // Zero-copy: the slot's ownership was released to VA.
    long long encoded_frames=0;
    std::thread encoder_thread([&] {
        AVFrame *frame=api.av_frame_alloc_fn();AVPacket *packet=api.av_packet_alloc_fn();
        std::deque<MeteorVaapiPipelineJob> in_encoder;int64_t pts=0;
        VAImage put_image{};put_image.image_id=VA_INVALID_ID;
        try {
            require(frame&&packet,"Cannot allocate frame/packet");
            auto copy_nv12=[&](uint8_t *base,const VAImage &image,const uint8_t *source) {
                for(int y=0;y<height;++y) std::memcpy(base+image.offsets[0]+size_t(y)*image.pitches[0],source+size_t(y)*width,width);
                const uint8_t *chroma=source+size_t(width)*height;
                for(int y=0;y<height/2;++y) std::memcpy(base+image.offsets[1]+size_t(y)*image.pitches[1],chroma+size_t(y)*width,width);
            };
            auto drain=[&] {
                while(true) {
                    int result=api.avcodec_receive_packet_fn(encoding,packet);
                    if(result==AVERROR(EAGAIN)||result==AVERROR_EOF) break;
                    api.check(result,"Receiving encoded packet");
                    require(!in_encoder.empty(),"VA encoder produced more packets than frames");
                    MeteorVaapiPipelineJob job=in_encoder.front();in_encoder.pop_front();
                    output.write(reinterpret_cast<char*>(packet->data),packet->size);output.flush();require(bool(output),"Cannot write packet");
                    if(job.callback) require(job.callback(job.context,packet->data,packet->size),"Encoded callback failed");
                    std::fprintf(stderr,"METEOR_VAAPI_PIPELINE frame=%llu packet_us=%lld bytes=%d\n",(unsigned long long)job.frame_id,
                        (long long)(milliseconds(job.ready)*1000),packet->size);
                    ++encoded_frames;
                    api.av_packet_unref_fn(packet);
                }
            };
            while(true) {
                MeteorVaapiPipelineJob job;
                {
                    std::unique_lock<std::mutex> lock(mutex);
                    wake.wait(lock,[&]{return !queued.empty()||stopping;});
                    if(queued.empty()) break;
                    job=queued.front();queued.pop_front();
                }
                const auto upload_start=Clock::now();
                if(zero_copy) {
                    // The shader already wrote this slot's VA surface; FFmpeg's
                    // release of the frame returns the slot (meteor_vaapi_release_slot).
                    frame->format=AV_PIX_FMT_VAAPI;frame->width=width;frame->height=height;
                    frame->data[3]=reinterpret_cast<uint8_t*>(uintptr_t(nv12_surfaces[job.slot]));
                    frame->buf[0]=api.av_buffer_create_fn(reinterpret_cast<uint8_t*>(uintptr_t(nv12_surfaces[job.slot])),0,
                                                          meteor_vaapi_release_slot,&releases[job.slot],AV_BUFFER_FLAG_READONLY);
                    require(frame->buf[0],"Cannot wrap the NV12 VA surface");
                    frame->hw_frames_ctx=api.av_buffer_ref_fn(frame_pool);require(frame->hw_frames_ctx,"Cannot reference the VA frame pool");
                } else {
                    api.check(api.av_hwframe_get_buffer_fn(frame_pool,frame,0),"Getting encoder surface");
                    const VASurfaceID surface=VASurfaceID(reinterpret_cast<uintptr_t>(frame->data[3]));
                    VAImage derived{};void *pixels=nullptr;
                    if(put_image.image_id==VA_INVALID_ID && vaDeriveImage(display,surface,&derived)==VA_STATUS_SUCCESS) {
                        if(derived.format.fourcc==VA_FOURCC_NV12 && vaMapBuffer(display,derived.buf,&pixels)==VA_STATUS_SUCCESS) {
                            copy_nv12(static_cast<uint8_t*>(pixels),derived,nv12_pixels[job.slot]);
                            VA_CHECK(vaUnmapBuffer(display,derived.buf));
                        } else pixels=nullptr;
                        VA_CHECK(vaDestroyImage(display,derived.image_id));
                    }
                    if(!pixels) { // Driver without a mappable NV12 surface: stage through a VA image.
                        if(put_image.image_id==VA_INVALID_ID) {
                            VAImageFormat nv12{};nv12.fourcc=VA_FOURCC_NV12;nv12.byte_order=VA_LSB_FIRST;nv12.bits_per_pixel=12;
                            VA_CHECK(vaCreateImage(display,&nv12,width,height,&put_image));
                            std::fprintf(stderr,"METEOR_VAAPI_UPLOAD mode=put_image\n");
                        }
                        VA_CHECK(vaMapBuffer(display,put_image.buf,&pixels));copy_nv12(static_cast<uint8_t*>(pixels),put_image,nv12_pixels[job.slot]);
                        VA_CHECK(vaUnmapBuffer(display,put_image.buf));
                        VA_CHECK(vaPutImage(display,surface,put_image.image_id,0,0,width,height,0,0,width,height));
                    }
                    {std::lock_guard<std::mutex> lock(mutex);slot_busy[job.slot]=false;}
                    wake.notify_all();
                }
                const double upload_ms=milliseconds(upload_start);
                const auto encode_start=Clock::now();
                frame->pts=pts++;
                api.check(api.avcodec_send_frame_fn(encoding,frame),"Sending encoder frame");
                api.av_frame_unref_fn(frame);
                in_encoder.push_back(job);
                drain();
                std::fprintf(stderr,"METEOR_VAAPI_TIMING encode_us=%lld vpp_us=%lld\n",(long long)(milliseconds(encode_start)*1000),(long long)(upload_ms*1000));
            }
            api.check(api.avcodec_send_frame_fn(encoding,nullptr),"Flushing encoder");drain();
            require(in_encoder.empty(),"VA encoder dropped a frame");
        } catch(const std::exception &error) {
            std::lock_guard<std::mutex> lock(mutex);failure=error.what();
            for(bool &busy:slot_busy) busy=false;
        }
        wake.notify_all();
        if(put_image.image_id!=VA_INVALID_ID) vaDestroyImage(display,put_image.image_id);
        api.av_packet_free_fn(&packet);api.av_frame_free_fn(&frame);
    });
    auto stop_encoder=[&] {
        {std::lock_guard<std::mutex> lock(mutex);stopping=true;}
        wake.notify_all();
        if(encoder_thread.joinable()) encoder_thread.join();
    };

    MeteorLiveBitrate bitrate_updates;bool applied_foveation=false;
    try {
        while(true) {
            require(request.device==device && request.gpu==gpu && request.queue==queue && request.queue_family==family,"Compositor device changed");
            require((request.eye_size?request.eye_size:256)==eye_size && (request.eye_height?request.eye_height:eye_size)==eye_height,"XR dimensions changed within a session");
            require(meteor_eye_formats_compatible(request.eye_formats[0],request.eye_formats[1]) &&
                    meteor_eye_format_srgb(request.eye_formats[0])==(packed_format==VK_FORMAT_R8G8B8A8_SRGB),"Source transfer function changed");
            require(request.quad_count<=METEOR_MAX_QUADS && (!request.quad_count || request.quads),"Invalid layers");
            if(previous_quads!=request.quad_count || previous_projection!=request.projection_present) {
                std::fprintf(stderr,"METEOR_COMPOSITION projection=%u quads=%u gpu=1\n",request.projection_present,request.quad_count);
                previous_quads=request.quad_count;previous_projection=request.projection_present;
            }
            if(request.quad_count&&!quad_initialized) {quads.init(gpu,device,packed,packed_format,eye_size,eye_height);quad_initialized=true;}
            bitrate_updates.poll(std::getenv("METEOR_PROBE_OUTPUT"),40'000'000,encoder_bitrate,[](uint32_t) {return 95;});
            meteor_poll_foveation(std::getenv("METEOR_PROBE_OUTPUT"),applied_foveation,false);
            const auto wait_start=Clock::now();
            int slot=-1;
            {
                std::unique_lock<std::mutex> lock(mutex);
                wake.wait(lock,[&]{
                    if(!failure.empty()) return true;
                    for(int i=0;i<slot_count;++i) if(!slot_busy[i]) {slot=i;return true;}
                    return false;
                });
                if(!failure.empty()) throw std::runtime_error(failure);
                slot_busy[slot]=true;
            }
            const double slot_wait_ms=milliseconds(wait_start);
            const auto start=Clock::now();
            VK_CHECK(vkResetCommandBuffer(command,0));
            VkCommandBufferBeginInfo begin{VK_STRUCTURE_TYPE_COMMAND_BUFFER_BEGIN_INFO};begin.flags=VK_COMMAND_BUFFER_USAGE_ONE_TIME_SUBMIT_BIT;
            VK_CHECK(vkBeginCommandBuffer(command,&begin));
            VkImageMemoryBarrier target{VK_STRUCTURE_TYPE_IMAGE_MEMORY_BARRIER};target.image=packed;
            target.oldLayout=VK_IMAGE_LAYOUT_UNDEFINED;target.newLayout=VK_IMAGE_LAYOUT_TRANSFER_DST_OPTIMAL;
            target.srcQueueFamilyIndex=target.dstQueueFamilyIndex=VK_QUEUE_FAMILY_IGNORED;
            target.srcAccessMask=VK_ACCESS_SHADER_READ_BIT;target.dstAccessMask=VK_ACCESS_TRANSFER_WRITE_BIT;
            target.subresourceRange={VK_IMAGE_ASPECT_COLOR_BIT,0,1,0,1};
            vkCmdPipelineBarrier(command,VK_PIPELINE_STAGE_COMPUTE_SHADER_BIT,VK_PIPELINE_STAGE_TRANSFER_BIT,0,0,nullptr,0,nullptr,1,&target);
            meteor_record_stereo(command,&request,packed,family,eye_size,eye_height,quads);
            target.oldLayout=request.quad_count?VK_IMAGE_LAYOUT_COLOR_ATTACHMENT_OPTIMAL:VK_IMAGE_LAYOUT_TRANSFER_DST_OPTIMAL;
            target.newLayout=VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL;
            target.srcAccessMask=request.quad_count?VK_ACCESS_COLOR_ATTACHMENT_WRITE_BIT:VK_ACCESS_TRANSFER_WRITE_BIT;
            target.dstAccessMask=VK_ACCESS_SHADER_READ_BIT;
            vkCmdPipelineBarrier(command,request.quad_count?VK_PIPELINE_STAGE_COLOR_ATTACHMENT_OUTPUT_BIT:VK_PIPELINE_STAGE_TRANSFER_BIT,
                                 VK_PIPELINE_STAGE_COMPUTE_SHADER_BIT,0,0,nullptr,0,nullptr,1,&target);
            if(zero_copy && slot_released[slot]) { // Reacquire the VA surface's memory from the external owner.
                VkBufferMemoryBarrier acquire{VK_STRUCTURE_TYPE_BUFFER_MEMORY_BARRIER};acquire.buffer=nv12_buffers[slot];acquire.size=VK_WHOLE_SIZE;
                acquire.srcQueueFamilyIndex=VK_QUEUE_FAMILY_EXTERNAL;acquire.dstQueueFamilyIndex=family;
                acquire.srcAccessMask=0;acquire.dstAccessMask=VK_ACCESS_SHADER_WRITE_BIT;
                vkCmdPipelineBarrier(command,VK_PIPELINE_STAGE_TOP_OF_PIPE_BIT,VK_PIPELINE_STAGE_COMPUTE_SHADER_BIT,0,0,nullptr,1,&acquire,0,nullptr);
            }
            vkCmdBindPipeline(command,VK_PIPELINE_BIND_POINT_COMPUTE,pipeline);
            vkCmdBindDescriptorSets(command,VK_PIPELINE_BIND_POINT_COMPUTE,pipeline_layout,0,1,&sets[slot],0,nullptr);
            const uint32_t parameters[4]={uint32_t(width),uint32_t(height),nv12_pitch/4u,nv12_pitch*uint32_t(height)/4u};
            vkCmdPushConstants(command,pipeline_layout,VK_SHADER_STAGE_COMPUTE_BIT,0,sizeof(parameters),parameters);
            vkCmdDispatch(command,(uint32_t(width)/4+7)/8,(uint32_t(height)/2+7)/8,1);
            VkBufferMemoryBarrier handoff{VK_STRUCTURE_TYPE_BUFFER_MEMORY_BARRIER};handoff.buffer=nv12_buffers[slot];handoff.size=VK_WHOLE_SIZE;
            handoff.srcAccessMask=VK_ACCESS_SHADER_WRITE_BIT;
            if(zero_copy) { // Release to VA (another engine reads the DMA-BUF).
                handoff.srcQueueFamilyIndex=family;handoff.dstQueueFamilyIndex=VK_QUEUE_FAMILY_EXTERNAL;handoff.dstAccessMask=0;
                vkCmdPipelineBarrier(command,VK_PIPELINE_STAGE_COMPUTE_SHADER_BIT,VK_PIPELINE_STAGE_BOTTOM_OF_PIPE_BIT,0,0,nullptr,1,&handoff,0,nullptr);
                slot_released[slot]=true;
            } else {
                handoff.srcQueueFamilyIndex=handoff.dstQueueFamilyIndex=VK_QUEUE_FAMILY_IGNORED;handoff.dstAccessMask=VK_ACCESS_HOST_READ_BIT;
                vkCmdPipelineBarrier(command,VK_PIPELINE_STAGE_COMPUTE_SHADER_BIT,VK_PIPELINE_STAGE_HOST_BIT,0,0,nullptr,1,&handoff,0,nullptr);
            }
            VK_CHECK(vkEndCommandBuffer(command));
            VkSubmitInfo submit{VK_STRUCTURE_TYPE_SUBMIT_INFO};submit.commandBufferCount=1;submit.pCommandBuffers=&command;
            VK_CHECK(vkQueueSubmit(queue,1,&submit,fence));VK_CHECK(vkWaitForFences(device,1,&fence,VK_TRUE,10'000'000'000ULL));
            VK_CHECK(vkResetFences(device,1,&fence));
            std::fprintf(stderr,"GPU_PACK frame=%llu us=%lld slot_wait_us=%lld\n",(unsigned long long)request.frame_id,
                (long long)(milliseconds(start)*1000),(long long)(slot_wait_ms*1000));
            {
                std::lock_guard<std::mutex> lock(mutex);
                queued.push_back({slot,request.encoded_callback,request.callback_context,request.frame_id,Clock::now()});
            }
            wake.notify_all();
            bridge_complete(); // The borrowed images are no longer read by the GPU.
            if(!bridge_next(request)) break;
        }
    } catch(...) {
        stop_encoder();
        throw;
    }
    stop_encoder();
    if(!failure.empty()) throw std::runtime_error(failure);
    std::fprintf(stderr,"METEOR_ENCODER_DRAIN frames=%lld backend=vaapi\n",encoded_frames);
    output.close();
    api.avcodec_free_context_fn(&encoding);api.av_buffer_unref_fn(&frame_pool);
    VK_CHECK(vkDeviceWaitIdle(device));
    vkDestroyFence(device,fence,nullptr);vkDestroyCommandPool(device,command_pool,nullptr);
    vkDestroyPipeline(device,pipeline,nullptr);vkDestroyShaderModule(device,shader,nullptr);
    vkDestroyDescriptorPool(device,descriptor_pool,nullptr);vkDestroyPipelineLayout(device,pipeline_layout,nullptr);
    vkDestroyDescriptorSetLayout(device,set_layout,nullptr);
    destroy_slots();
    if(quad_initialized) quads.destroy();
    vkDestroySampler(device,sampler,nullptr);vkDestroyImageView(device,packed_view,nullptr);
    vkDestroyImage(device,packed,nullptr);vkFreeMemory(device,packed_memory,nullptr);
    return 0;
}
