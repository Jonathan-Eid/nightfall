// Standalone A/B check for the Intel zero-copy XR encode path (no Monado,
// OpenXR or headset). A Vulkan compute shader writes NV12 frames into linear
// DMA-BUF buffers that VA-API imports and encodes in place, exactly like
// meteor_vaapi_pipeline.h; "copy" writes the same bytes on the CPU into VA pool
// surfaces (the old path). Equal output files prove the zero-copy layout,
// memory type and synchronization; fps shows the encoder ceiling without the
// app. See docs/research/meteor-xr-intel-120hz.md.
//
//   glslangValidator -V --vn meteor_vaapi_zero_copy_fill test/meteor_vaapi_zero_copy_fill.comp -o meteor_vaapi_zero_copy_fill.h
//   c++ -O2 -std=c++17 -I. test/meteor_vaapi_zero_copy_bench.cpp -o zero-copy-bench -lvulkan -lva -lavcodec -lavutil
//   ./zero-copy-bench 4096 2176 240 zero-copy a.hevc && ./zero-copy-bench 4096 2176 240 copy b.hevc && cmp a.hevc b.hevc
//
// Modes: zero-copy (host-visible coherent export, as shipped), copy, and
// zero-copy-device-local (plain device-local export: encodes garbage on Arc 140V).
// PITCH_ALIGN=1 in the environment reproduces the unpadded-pitch failure.
#include <vulkan/vulkan.h>
#include <va/va.h>
#include <va/va_drmcommon.h>
#include <libdrm/drm_fourcc.h>
extern "C" {
#include <libavcodec/avcodec.h>
#include <libavutil/hwcontext.h>
#include <libavutil/hwcontext_vaapi.h>
}
#include "meteor_vaapi_zero_copy_fill.h"
#include <algorithm>
#include <chrono>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <fstream>
#include <string>
#include <unistd.h>
#include <vector>

using Clock = std::chrono::steady_clock;
static double elapsed_ms(Clock::time_point start) { return std::chrono::duration<double, std::milli>(Clock::now() - start).count(); }
static double percentile(std::vector<double> values, double fraction) {
    std::sort(values.begin(), values.end());
    return values.empty() ? 0 : values[size_t((values.size() - 1) * fraction)];
}
#define AV_CHECK(x) do { int r_ = (x); if (r_ < 0) { char e_[128]; av_strerror(r_, e_, sizeof e_); std::fprintf(stderr, "%s: %s\n", #x, e_); std::exit(1); } } while (0)
#define VA_CHECK(x) do { VAStatus s_ = (x); if (s_ != VA_STATUS_SUCCESS) { std::fprintf(stderr, "%s: %s\n", #x, vaErrorStr(s_)); std::exit(1); } } while (0)
#define VK_CHECK(x) do { VkResult r_ = (x); if (r_ != VK_SUCCESS) { std::fprintf(stderr, "%s: %d\n", #x, int(r_)); std::exit(1); } } while (0)

static unsigned pattern_byte(unsigned x, unsigned y, unsigned plane, unsigned frame) {
    return (x * 3u + y * 5u + frame * 7u + plane * 91u + ((x >> 6u) ^ (y >> 6u)) * 29u) & 255u;
}

static int free_slots;
static void release_slot(void *, uint8_t *) { ++free_slots; }

int main(int argc, char **argv) {
    if (argc != 6) {
        std::fprintf(stderr, "usage: %s WIDTH HEIGHT FRAMES zero-copy|copy|zero-copy-device-local OUT.hevc\n", argv[0]);
        return 2;
    }
    const int width = std::atoi(argv[1]), height = std::atoi(argv[2]), frames = std::atoi(argv[3]);
    const std::string mode = argv[4];
    const bool zero_copy = mode != "copy", device_local = mode == "zero-copy-device-local";
    if (width % 8 || height % 2 || frames < 1 || (mode != "copy" && mode != "zero-copy" && !device_local)) return 2;
    const char *align_text = std::getenv("PITCH_ALIGN");
    const size_t align = align_text ? size_t(std::max(1, std::atoi(align_text))) : 256;
    const size_t pitch = (size_t(width) + align - 1) / align * align, bytes = pitch * height * 3 / 2;
    constexpr int slots = 4;

    AVBufferRef *device_ref = nullptr;
    AV_CHECK(av_hwdevice_ctx_create(&device_ref, AV_HWDEVICE_TYPE_VAAPI, "/dev/dri/renderD128", nullptr, 0));
    VADisplay display = static_cast<AVVAAPIDeviceContext *>(reinterpret_cast<AVHWDeviceContext *>(device_ref->data)->hwctx)->display;
    AVBufferRef *pool = av_hwframe_ctx_alloc(device_ref);
    auto *frames_context = reinterpret_cast<AVHWFramesContext *>(pool->data);
    frames_context->format = AV_PIX_FMT_VAAPI; frames_context->sw_format = AV_PIX_FMT_NV12;
    frames_context->width = width; frames_context->height = height; frames_context->initial_pool_size = 8;
    AV_CHECK(av_hwframe_ctx_init(pool));
    // Same encoder settings as the bridge at 120 Hz / 200 Mbps / quality 7.
    AVCodecContext *encoder = avcodec_alloc_context3(avcodec_find_encoder_by_name("hevc_vaapi"));
    encoder->width = width; encoder->height = height; encoder->pix_fmt = AV_PIX_FMT_VAAPI;
    encoder->time_base = {1, 120}; encoder->framerate = {120, 1}; encoder->bit_rate = 200000000;
    encoder->gop_size = 120; encoder->max_b_frames = 0; encoder->hw_frames_ctx = av_buffer_ref(pool);
    encoder->profile = AV_PROFILE_HEVC_MAIN; encoder->compression_level = 7;
    AVDictionary *options = nullptr;
    av_dict_set(&options, "rc_mode", "CBR", 0); av_dict_set(&options, "async_depth", "2", 0);
    AV_CHECK(avcodec_open2(encoder, encoder->codec, &options));

    VkDevice device = VK_NULL_HANDLE; VkQueue queue = VK_NULL_HANDLE; VkCommandBuffer command = VK_NULL_HANDLE;
    VkFence fence = VK_NULL_HANDLE; VkPipeline pipeline = VK_NULL_HANDLE; VkPipelineLayout layout = VK_NULL_HANDLE;
    VkBuffer buffers[slots]{}; VkDescriptorSet sets[slots]{}; VASurfaceID surfaces[slots]{};
    bool released[slots]{};
    const uint32_t family = 0;
    if (zero_copy) {
        VkApplicationInfo app{VK_STRUCTURE_TYPE_APPLICATION_INFO}; app.apiVersion = VK_API_VERSION_1_2;
        VkInstanceCreateInfo instance_info{VK_STRUCTURE_TYPE_INSTANCE_CREATE_INFO}; instance_info.pApplicationInfo = &app;
        VkInstance instance; VK_CHECK(vkCreateInstance(&instance_info, nullptr, &instance));
        uint32_t count = 0; vkEnumeratePhysicalDevices(instance, &count, nullptr);
        std::vector<VkPhysicalDevice> gpus(count); vkEnumeratePhysicalDevices(instance, &count, gpus.data());
        VkPhysicalDevice gpu = VK_NULL_HANDLE;
        for (VkPhysicalDevice candidate : gpus) {
            VkPhysicalDeviceProperties properties; vkGetPhysicalDeviceProperties(candidate, &properties);
            if (properties.vendorID == 0x8086) gpu = candidate;
        }
        if (!gpu) { std::fprintf(stderr, "No Intel Vulkan device\n"); return 1; }
        const float priority = 1;
        VkDeviceQueueCreateInfo queue_info{VK_STRUCTURE_TYPE_DEVICE_QUEUE_CREATE_INFO};
        queue_info.queueFamilyIndex = family; queue_info.queueCount = 1; queue_info.pQueuePriorities = &priority;
        const char *extensions[] = {"VK_KHR_external_memory_fd", "VK_EXT_external_memory_dma_buf"};
        VkDeviceCreateInfo device_info{VK_STRUCTURE_TYPE_DEVICE_CREATE_INFO};
        device_info.queueCreateInfoCount = 1; device_info.pQueueCreateInfos = &queue_info;
        device_info.enabledExtensionCount = 2; device_info.ppEnabledExtensionNames = extensions;
        VK_CHECK(vkCreateDevice(gpu, &device_info, nullptr, &device)); vkGetDeviceQueue(device, family, 0, &queue);
        auto get_fd = reinterpret_cast<PFN_vkGetMemoryFdKHR>(vkGetDeviceProcAddr(device, "vkGetMemoryFdKHR"));
        VkPhysicalDeviceMemoryProperties memory; vkGetPhysicalDeviceMemoryProperties(gpu, &memory);

        VkDescriptorSetLayoutBinding binding{0, VK_DESCRIPTOR_TYPE_STORAGE_BUFFER, 1, VK_SHADER_STAGE_COMPUTE_BIT, nullptr};
        VkDescriptorSetLayoutCreateInfo set_layout_info{VK_STRUCTURE_TYPE_DESCRIPTOR_SET_LAYOUT_CREATE_INFO};
        set_layout_info.bindingCount = 1; set_layout_info.pBindings = &binding;
        VkDescriptorSetLayout set_layout; VK_CHECK(vkCreateDescriptorSetLayout(device, &set_layout_info, nullptr, &set_layout));
        VkPushConstantRange push{VK_SHADER_STAGE_COMPUTE_BIT, 0, 20};
        VkPipelineLayoutCreateInfo layout_info{VK_STRUCTURE_TYPE_PIPELINE_LAYOUT_CREATE_INFO};
        layout_info.setLayoutCount = 1; layout_info.pSetLayouts = &set_layout; layout_info.pushConstantRangeCount = 1; layout_info.pPushConstantRanges = &push;
        VK_CHECK(vkCreatePipelineLayout(device, &layout_info, nullptr, &layout));
        VkShaderModuleCreateInfo module_info{VK_STRUCTURE_TYPE_SHADER_MODULE_CREATE_INFO};
        module_info.codeSize = sizeof(meteor_vaapi_zero_copy_fill); module_info.pCode = meteor_vaapi_zero_copy_fill;
        VkShaderModule module; VK_CHECK(vkCreateShaderModule(device, &module_info, nullptr, &module));
        VkComputePipelineCreateInfo pipeline_info{VK_STRUCTURE_TYPE_COMPUTE_PIPELINE_CREATE_INFO}; pipeline_info.layout = layout;
        pipeline_info.stage = {VK_STRUCTURE_TYPE_PIPELINE_SHADER_STAGE_CREATE_INFO};
        pipeline_info.stage.stage = VK_SHADER_STAGE_COMPUTE_BIT; pipeline_info.stage.module = module; pipeline_info.stage.pName = "main";
        VK_CHECK(vkCreateComputePipelines(device, VK_NULL_HANDLE, 1, &pipeline_info, nullptr, &pipeline));
        VkDescriptorPoolSize pool_size{VK_DESCRIPTOR_TYPE_STORAGE_BUFFER, slots};
        VkDescriptorPoolCreateInfo descriptor_pool_info{VK_STRUCTURE_TYPE_DESCRIPTOR_POOL_CREATE_INFO};
        descriptor_pool_info.maxSets = slots; descriptor_pool_info.poolSizeCount = 1; descriptor_pool_info.pPoolSizes = &pool_size;
        VkDescriptorPool descriptor_pool; VK_CHECK(vkCreateDescriptorPool(device, &descriptor_pool_info, nullptr, &descriptor_pool));

        const VkMemoryPropertyFlags wanted = device_local ? VK_MEMORY_PROPERTY_DEVICE_LOCAL_BIT
                                                          : VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT | VK_MEMORY_PROPERTY_HOST_COHERENT_BIT;
        for (int slot = 0; slot < slots; ++slot) {
            VkExternalMemoryBufferCreateInfo external{VK_STRUCTURE_TYPE_EXTERNAL_MEMORY_BUFFER_CREATE_INFO};
            external.handleTypes = VK_EXTERNAL_MEMORY_HANDLE_TYPE_DMA_BUF_BIT_EXT;
            VkBufferCreateInfo buffer_info{VK_STRUCTURE_TYPE_BUFFER_CREATE_INFO};
            buffer_info.pNext = &external; buffer_info.size = bytes; buffer_info.usage = VK_BUFFER_USAGE_STORAGE_BUFFER_BIT;
            VK_CHECK(vkCreateBuffer(device, &buffer_info, nullptr, &buffers[slot]));
            VkMemoryRequirements requirements; vkGetBufferMemoryRequirements(device, buffers[slot], &requirements);
            uint32_t type = UINT32_MAX;
            for (uint32_t i = 0; i < memory.memoryTypeCount && type == UINT32_MAX; ++i)
                if ((requirements.memoryTypeBits & (1u << i)) && (memory.memoryTypes[i].propertyFlags & wanted) == wanted) type = i;
            if (type == UINT32_MAX) { std::fprintf(stderr, "No suitable exportable memory type\n"); return 1; }
            VkMemoryDedicatedAllocateInfo dedicated{VK_STRUCTURE_TYPE_MEMORY_DEDICATED_ALLOCATE_INFO}; dedicated.buffer = buffers[slot];
            VkExportMemoryAllocateInfo export_info{VK_STRUCTURE_TYPE_EXPORT_MEMORY_ALLOCATE_INFO};
            export_info.pNext = &dedicated; export_info.handleTypes = VK_EXTERNAL_MEMORY_HANDLE_TYPE_DMA_BUF_BIT_EXT;
            VkMemoryAllocateInfo allocation{VK_STRUCTURE_TYPE_MEMORY_ALLOCATE_INFO};
            allocation.pNext = &export_info; allocation.allocationSize = requirements.size; allocation.memoryTypeIndex = type;
            VkDeviceMemory memory_handle; VK_CHECK(vkAllocateMemory(device, &allocation, nullptr, &memory_handle));
            VK_CHECK(vkBindBufferMemory(device, buffers[slot], memory_handle, 0));
            VkMemoryGetFdInfoKHR fd_info{VK_STRUCTURE_TYPE_MEMORY_GET_FD_INFO_KHR};
            fd_info.memory = memory_handle; fd_info.handleType = VK_EXTERNAL_MEMORY_HANDLE_TYPE_DMA_BUF_BIT_EXT;
            int fd = -1; VK_CHECK(get_fd(device, &fd_info, &fd));
            VADRMPRIMESurfaceDescriptor shared{};
            shared.fourcc = VA_FOURCC_NV12; shared.width = width; shared.height = height; shared.num_objects = 1;
            shared.objects[0].fd = fd; shared.objects[0].size = uint32_t(requirements.size); shared.objects[0].drm_format_modifier = DRM_FORMAT_MOD_LINEAR;
            shared.num_layers = 1; shared.layers[0].drm_format = DRM_FORMAT_NV12; shared.layers[0].num_planes = 2;
            shared.layers[0].offset[1] = uint32_t(pitch * height); shared.layers[0].pitch[0] = shared.layers[0].pitch[1] = uint32_t(pitch);
            VASurfaceAttrib attributes[2]{};
            attributes[0].type = VASurfaceAttribMemoryType; attributes[0].flags = VA_SURFACE_ATTRIB_SETTABLE;
            attributes[0].value.type = VAGenericValueTypeInteger; attributes[0].value.value.i = VA_SURFACE_ATTRIB_MEM_TYPE_DRM_PRIME_2;
            attributes[1].type = VASurfaceAttribExternalBufferDescriptor; attributes[1].flags = VA_SURFACE_ATTRIB_SETTABLE;
            attributes[1].value.type = VAGenericValueTypePointer; attributes[1].value.value.p = &shared;
            VA_CHECK(vaCreateSurfaces(display, VA_RT_FORMAT_YUV420, width, height, &surfaces[slot], 1, attributes, 2));
            close(fd);
            VkDescriptorSetAllocateInfo set_info{VK_STRUCTURE_TYPE_DESCRIPTOR_SET_ALLOCATE_INFO};
            set_info.descriptorPool = descriptor_pool; set_info.descriptorSetCount = 1; set_info.pSetLayouts = &set_layout;
            VK_CHECK(vkAllocateDescriptorSets(device, &set_info, &sets[slot]));
            VkDescriptorBufferInfo descriptor{buffers[slot], 0, VK_WHOLE_SIZE};
            VkWriteDescriptorSet write{VK_STRUCTURE_TYPE_WRITE_DESCRIPTOR_SET};
            write.dstSet = sets[slot]; write.descriptorCount = 1; write.descriptorType = VK_DESCRIPTOR_TYPE_STORAGE_BUFFER; write.pBufferInfo = &descriptor;
            vkUpdateDescriptorSets(device, 1, &write, 0, nullptr);
        }
        VkCommandPoolCreateInfo command_pool_info{VK_STRUCTURE_TYPE_COMMAND_POOL_CREATE_INFO};
        command_pool_info.flags = VK_COMMAND_POOL_CREATE_RESET_COMMAND_BUFFER_BIT; command_pool_info.queueFamilyIndex = family;
        VkCommandPool command_pool; VK_CHECK(vkCreateCommandPool(device, &command_pool_info, nullptr, &command_pool));
        VkCommandBufferAllocateInfo command_info{VK_STRUCTURE_TYPE_COMMAND_BUFFER_ALLOCATE_INFO};
        command_info.commandPool = command_pool; command_info.commandBufferCount = 1;
        VK_CHECK(vkAllocateCommandBuffers(device, &command_info, &command));
        VkFenceCreateInfo fence_info{VK_STRUCTURE_TYPE_FENCE_CREATE_INFO}; VK_CHECK(vkCreateFence(device, &fence_info, nullptr, &fence));
    }

    std::ofstream output(argv[5], std::ios::binary);
    AVPacket *packet = av_packet_alloc(); AVFrame *frame = av_frame_alloc();
    std::vector<double> fill_ms; int packets = 0;
    free_slots = slots;
    auto drain = [&] {
        for (;;) {
            const int result = avcodec_receive_packet(encoder, packet);
            if (result == AVERROR(EAGAIN) || result == AVERROR_EOF) return;
            AV_CHECK(result);
            ++packets; output.write(reinterpret_cast<const char *>(packet->data), packet->size); av_packet_unref(packet);
        }
    };
    const auto start = Clock::now();
    for (int index = 0; index < frames; ++index) {
        const int slot = index % slots;
        const auto fill_start = Clock::now();
        if (zero_copy) {
            if (free_slots <= 0) { std::fprintf(stderr, "All slots held by the encoder at frame %d\n", index); return 1; }
            --free_slots;
            VK_CHECK(vkResetCommandBuffer(command, 0));
            VkCommandBufferBeginInfo begin{VK_STRUCTURE_TYPE_COMMAND_BUFFER_BEGIN_INFO}; begin.flags = VK_COMMAND_BUFFER_USAGE_ONE_TIME_SUBMIT_BIT;
            VK_CHECK(vkBeginCommandBuffer(command, &begin));
            if (released[slot]) {
                VkBufferMemoryBarrier acquire{VK_STRUCTURE_TYPE_BUFFER_MEMORY_BARRIER}; acquire.buffer = buffers[slot]; acquire.size = VK_WHOLE_SIZE;
                acquire.srcQueueFamilyIndex = VK_QUEUE_FAMILY_EXTERNAL; acquire.dstQueueFamilyIndex = family; acquire.dstAccessMask = VK_ACCESS_SHADER_WRITE_BIT;
                vkCmdPipelineBarrier(command, VK_PIPELINE_STAGE_TOP_OF_PIPE_BIT, VK_PIPELINE_STAGE_COMPUTE_SHADER_BIT, 0, 0, nullptr, 1, &acquire, 0, nullptr);
            }
            vkCmdBindPipeline(command, VK_PIPELINE_BIND_POINT_COMPUTE, pipeline);
            vkCmdBindDescriptorSets(command, VK_PIPELINE_BIND_POINT_COMPUTE, layout, 0, 1, &sets[slot], 0, nullptr);
            const uint32_t parameters[5] = {uint32_t(width), uint32_t(height), uint32_t(pitch / 4), uint32_t(pitch * height / 4), uint32_t(index)};
            vkCmdPushConstants(command, layout, VK_SHADER_STAGE_COMPUTE_BIT, 0, sizeof(parameters), parameters);
            vkCmdDispatch(command, (uint32_t(width) / 4 + 7) / 8, (uint32_t(height) + 7) / 8, 1);
            VkBufferMemoryBarrier release{VK_STRUCTURE_TYPE_BUFFER_MEMORY_BARRIER}; release.buffer = buffers[slot]; release.size = VK_WHOLE_SIZE;
            release.srcAccessMask = VK_ACCESS_SHADER_WRITE_BIT; release.srcQueueFamilyIndex = family; release.dstQueueFamilyIndex = VK_QUEUE_FAMILY_EXTERNAL;
            vkCmdPipelineBarrier(command, VK_PIPELINE_STAGE_COMPUTE_SHADER_BIT, VK_PIPELINE_STAGE_BOTTOM_OF_PIPE_BIT, 0, 0, nullptr, 1, &release, 0, nullptr);
            released[slot] = true;
            VK_CHECK(vkEndCommandBuffer(command));
            VkSubmitInfo submit{VK_STRUCTURE_TYPE_SUBMIT_INFO}; submit.commandBufferCount = 1; submit.pCommandBuffers = &command;
            VK_CHECK(vkQueueSubmit(queue, 1, &submit, fence));
            VK_CHECK(vkWaitForFences(device, 1, &fence, VK_TRUE, UINT64_MAX)); VK_CHECK(vkResetFences(device, 1, &fence));
            frame->format = AV_PIX_FMT_VAAPI; frame->width = width; frame->height = height;
            frame->data[3] = reinterpret_cast<uint8_t *>(uintptr_t(surfaces[slot]));
            frame->buf[0] = av_buffer_create(reinterpret_cast<uint8_t *>(uintptr_t(surfaces[slot])), 0, release_slot, nullptr, AV_BUFFER_FLAG_READONLY);
            frame->hw_frames_ctx = av_buffer_ref(pool);
        } else {
            AV_CHECK(av_hwframe_get_buffer(pool, frame, 0));
            VAImage image{}; VA_CHECK(vaDeriveImage(display, VASurfaceID(reinterpret_cast<uintptr_t>(frame->data[3])), &image));
            void *mapped = nullptr; VA_CHECK(vaMapBuffer(display, image.buf, &mapped));
            auto *base = static_cast<uint8_t *>(mapped);
            for (int y = 0; y < height; ++y) {
                uint8_t *row = base + image.offsets[0] + size_t(y) * image.pitches[0];
                for (int x = 0; x < width; ++x) row[x] = uint8_t(pattern_byte(x, y, 0, index));
            }
            for (int y = 0; y < height / 2; ++y) {
                uint8_t *row = base + image.offsets[1] + size_t(y) * image.pitches[1];
                for (int x = 0; x < width; ++x) row[x] = uint8_t(pattern_byte(x, y, 1, index));
            }
            VA_CHECK(vaUnmapBuffer(display, image.buf)); VA_CHECK(vaDestroyImage(display, image.image_id));
        }
        fill_ms.push_back(elapsed_ms(fill_start));
        frame->pts = index;
        AV_CHECK(avcodec_send_frame(encoder, frame)); av_frame_unref(frame); drain();
    }
    AV_CHECK(avcodec_send_frame(encoder, nullptr)); drain();
    const double total = elapsed_ms(start);
    // The copy mode's fill includes generating the pattern on the CPU, so its
    // fps understates the shipped copy path; compare output bytes, not speed.
    std::printf("%s %dx%d pitch=%zu: %.1f fps including fill | fill p50 %.2f ms | %d packets\n",
                mode.c_str(), width, height, pitch, frames * 1000.0 / total, percentile(fill_ms, .5), packets);
    return packets == frames ? 0 : 1;
}
