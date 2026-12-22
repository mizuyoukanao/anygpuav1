// Times scalar, packed-dot and cooperative-matrix kernels on one Vulkan GPU
// and verifies that every variant returns the same integers.
//   solo_accel_bench device kernel:variant=file.spv ...
// BENCH_SHAPE=MxNxK picks another supported tile and BENCH_SUBGROUP=N a subgroup size.
#include <vulkan/vulkan.h>
#include <algorithm>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <fstream>
#include <map>
#include <stdexcept>
#include <string>
#include <vector>
using U = uint32_t;
static void check(VkResult r) { if (r != VK_SUCCESS) throw std::runtime_error("Vulkan error " + std::to_string(int(r))); }

int main(int argc, char **argv) try {
    if (argc < 3) return 2;
    VkApplicationInfo app{};
    app.sType = VK_STRUCTURE_TYPE_APPLICATION_INFO;
    app.apiVersion = VK_API_VERSION_1_3;
    VkInstanceCreateInfo ci{};
    ci.sType = VK_STRUCTURE_TYPE_INSTANCE_CREATE_INFO;
    ci.pApplicationInfo = &app;
    VkInstance instance{};
    check(vkCreateInstance(&ci, nullptr, &instance));
    U count = 0;
    check(vkEnumeratePhysicalDevices(instance, &count, nullptr));
    std::vector<VkPhysicalDevice> gpus(count);
    check(vkEnumeratePhysicalDevices(instance, &count, gpus.data()));
    VkPhysicalDevice gpu = gpus.at(std::stoul(argv[1]));
    VkPhysicalDeviceVulkan13Properties v13{};
    v13.sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_VULKAN_1_3_PROPERTIES;
    VkPhysicalDeviceVulkan11Properties v11{};
    v11.sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_VULKAN_1_1_PROPERTIES;
    v11.pNext = &v13;
    VkPhysicalDeviceProperties2 props{};
    props.sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_PROPERTIES_2;
    props.pNext = &v11;
    vkGetPhysicalDeviceProperties2(gpu, &props);
    // Pick the largest fp16 -> fp32 tile that divides a 16x16 product.
    U shape[3] = {0, 0, 0};
    const char *wanted = std::getenv("BENCH_SHAPE");
    if (auto query = reinterpret_cast<PFN_vkGetPhysicalDeviceCooperativeMatrixPropertiesKHR>(
            vkGetInstanceProcAddr(instance, "vkGetPhysicalDeviceCooperativeMatrixPropertiesKHR"))) {
        U n = 0;
        query(gpu, &n, nullptr);
        VkCooperativeMatrixPropertiesKHR init{};
        init.sType = VK_STRUCTURE_TYPE_COOPERATIVE_MATRIX_PROPERTIES_KHR;
        std::vector<VkCooperativeMatrixPropertiesKHR> list(n, init);
        query(gpu, &n, list.data());
        for (const auto &p : list)
            if (p.AType == VK_COMPONENT_TYPE_FLOAT16_KHR && p.BType == VK_COMPONENT_TYPE_FLOAT16_KHR &&
                p.CType == VK_COMPONENT_TYPE_FLOAT32_KHR && p.ResultType == VK_COMPONENT_TYPE_FLOAT32_KHR &&
                p.scope == VK_SCOPE_SUBGROUP_KHR && p.MSize && p.NSize && p.KSize && 16 % p.MSize == 0 &&
                16 % p.NSize == 0 && 16 % p.KSize == 0 &&
                (!wanted || std::to_string(p.MSize) + "x" + std::to_string(p.NSize) + "x" + std::to_string(p.KSize) == wanted) &&
                p.MSize * p.NSize * p.KSize > shape[0] * shape[1] * shape[2]) {
                shape[0] = p.MSize; shape[1] = p.NSize; shape[2] = p.KSize;
            }
    }
    U families = 0;
    vkGetPhysicalDeviceQueueFamilyProperties(gpu, &families, nullptr);
    std::vector<VkQueueFamilyProperties> list(families);
    vkGetPhysicalDeviceQueueFamilyProperties(gpu, &families, list.data());
    U family = 0;
    for (U i = 0; i < families; i++)
        if ((list[i].queueFlags & VK_QUEUE_COMPUTE_BIT) && !(list[i].queueFlags & VK_QUEUE_GRAPHICS_BIT) &&
            list[i].timestampValidBits) { family = i; break; }
    VkPhysicalDeviceCooperativeMatrixFeaturesKHR cm{};
    cm.sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_COOPERATIVE_MATRIX_FEATURES_KHR;
    VkPhysicalDeviceVulkan13Features f13{};
    f13.sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_VULKAN_1_3_FEATURES;
    f13.pNext = shape[0] ? &cm : nullptr;
    VkPhysicalDeviceVulkan12Features f12{};
    f12.sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_VULKAN_1_2_FEATURES;
    f12.pNext = &f13;
    VkPhysicalDeviceVulkan11Features f11{};
    f11.sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_VULKAN_1_1_FEATURES;
    f11.pNext = &f12;
    VkPhysicalDeviceFeatures2 features{};
    features.sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_FEATURES_2;
    features.pNext = &f11;
    vkGetPhysicalDeviceFeatures2(gpu, &features);
    features.features.robustBufferAccess = VK_FALSE;
    f13.robustImageAccess = VK_FALSE;
    const float priority = 1;
    VkDeviceQueueCreateInfo qi{};
    qi.sType = VK_STRUCTURE_TYPE_DEVICE_QUEUE_CREATE_INFO;
    qi.queueFamilyIndex = family;
    qi.queueCount = 1;
    qi.pQueuePriorities = &priority;
    const char *ext = VK_KHR_COOPERATIVE_MATRIX_EXTENSION_NAME;
    VkDeviceCreateInfo di{};
    di.sType = VK_STRUCTURE_TYPE_DEVICE_CREATE_INFO;
    di.pNext = &features;
    di.queueCreateInfoCount = 1;
    di.pQueueCreateInfos = &qi;
    di.enabledExtensionCount = shape[0] ? 1 : 0;
    di.ppEnabledExtensionNames = &ext;
    VkDevice dev{};
    check(vkCreateDevice(gpu, &di, nullptr, &dev));
    VkQueue queue{};
    vkGetDeviceQueue(dev, family, 0, &queue);
    VkPhysicalDeviceMemoryProperties mp{};
    vkGetPhysicalDeviceMemoryProperties(gpu, &mp);
    VkBuffer buffers[4]{};
    void *map[4]{};
    const VkDeviceSize size = 4u << 20;
    // 0, 1: device-local input/output; 2, 3: host-visible staging.
    for (U i = 0; i < 4; i++) {
        VkBufferCreateInfo bi{};
        bi.sType = VK_STRUCTURE_TYPE_BUFFER_CREATE_INFO;
        bi.size = size;
        bi.usage = VK_BUFFER_USAGE_STORAGE_BUFFER_BIT | VK_BUFFER_USAGE_TRANSFER_SRC_BIT | VK_BUFFER_USAGE_TRANSFER_DST_BIT;
        check(vkCreateBuffer(dev, &bi, nullptr, &buffers[i]));
        VkMemoryRequirements req{};
        vkGetBufferMemoryRequirements(dev, buffers[i], &req);
        const U want = i < 2 ? VK_MEMORY_PROPERTY_DEVICE_LOCAL_BIT
                             : VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT | VK_MEMORY_PROPERTY_HOST_COHERENT_BIT;
        U k = 0;
        while (!(req.memoryTypeBits >> k & 1) || (mp.memoryTypes[k].propertyFlags & want) != want) k++;
        VkMemoryAllocateInfo ai{};
        ai.sType = VK_STRUCTURE_TYPE_MEMORY_ALLOCATE_INFO;
        ai.allocationSize = req.size;
        ai.memoryTypeIndex = k;
        VkDeviceMemory mem{};
        check(vkAllocateMemory(dev, &ai, nullptr, &mem));
        check(vkBindBufferMemory(dev, buffers[i], mem, 0));
        if (i >= 2) check(vkMapMemory(dev, mem, 0, size, 0, &map[i]));
    }
    // Correlated bytes: a ramp plus noise, like neighbouring video rows.
    U seed = 1;
    for (U i = 0; i < size; i++) {
        seed = seed * 1664525u + 1013904223u;
        static_cast<uint8_t *>(map[2])[i] = uint8_t(i / 37 + (seed >> 27));
    }
    VkDescriptorSetLayoutBinding bind[2]{};
    for (U i = 0; i < 2; i++) bind[i] = {i, VK_DESCRIPTOR_TYPE_STORAGE_BUFFER, 1, VK_SHADER_STAGE_COMPUTE_BIT, nullptr};
    VkDescriptorSetLayoutCreateInfo li{};
    li.sType = VK_STRUCTURE_TYPE_DESCRIPTOR_SET_LAYOUT_CREATE_INFO;
    li.bindingCount = 2;
    li.pBindings = bind;
    VkDescriptorSetLayout layout{};
    check(vkCreateDescriptorSetLayout(dev, &li, nullptr, &layout));
    VkPipelineLayoutCreateInfo pi{};
    pi.sType = VK_STRUCTURE_TYPE_PIPELINE_LAYOUT_CREATE_INFO;
    pi.setLayoutCount = 1;
    pi.pSetLayouts = &layout;
    VkPipelineLayout pipeLayout{};
    check(vkCreatePipelineLayout(dev, &pi, nullptr, &pipeLayout));
    VkDescriptorPoolSize ps{VK_DESCRIPTOR_TYPE_STORAGE_BUFFER, 2};
    VkDescriptorPoolCreateInfo dpi{};
    dpi.sType = VK_STRUCTURE_TYPE_DESCRIPTOR_POOL_CREATE_INFO;
    dpi.maxSets = 1;
    dpi.poolSizeCount = 1;
    dpi.pPoolSizes = &ps;
    VkDescriptorPool dp{};
    check(vkCreateDescriptorPool(dev, &dpi, nullptr, &dp));
    VkDescriptorSetAllocateInfo da{};
    da.sType = VK_STRUCTURE_TYPE_DESCRIPTOR_SET_ALLOCATE_INFO;
    da.descriptorPool = dp;
    da.descriptorSetCount = 1;
    da.pSetLayouts = &layout;
    VkDescriptorSet set{};
    check(vkAllocateDescriptorSets(dev, &da, &set));
    VkDescriptorBufferInfo bufInfo[2]{{buffers[0], 0, size}, {buffers[1], 0, size}};
    VkWriteDescriptorSet wr{};
    wr.sType = VK_STRUCTURE_TYPE_WRITE_DESCRIPTOR_SET;
    wr.dstSet = set;
    wr.descriptorCount = 2;
    wr.descriptorType = VK_DESCRIPTOR_TYPE_STORAGE_BUFFER;
    wr.pBufferInfo = bufInfo;
    vkUpdateDescriptorSets(dev, 1, &wr, 0, nullptr);
    VkQueryPoolCreateInfo qpi{};
    qpi.sType = VK_STRUCTURE_TYPE_QUERY_POOL_CREATE_INFO;
    qpi.queryType = VK_QUERY_TYPE_TIMESTAMP;
    qpi.queryCount = 2;
    VkQueryPool queries{};
    check(vkCreateQueryPool(dev, &qpi, nullptr, &queries));
    VkCommandPoolCreateInfo cpi{};
    cpi.sType = VK_STRUCTURE_TYPE_COMMAND_POOL_CREATE_INFO;
    cpi.flags = VK_COMMAND_POOL_CREATE_RESET_COMMAND_BUFFER_BIT;
    cpi.queueFamilyIndex = family;
    VkCommandPool pool{};
    check(vkCreateCommandPool(dev, &cpi, nullptr, &pool));
    VkCommandBufferAllocateInfo ca{};
    ca.sType = VK_STRUCTURE_TYPE_COMMAND_BUFFER_ALLOCATE_INFO;
    ca.commandPool = pool;
    ca.commandBufferCount = 1;
    VkCommandBuffer cmd{};
    check(vkAllocateCommandBuffers(dev, &ca, &cmd));
    std::printf("device=%s subgroup=%u shape=%ux%ux%u\n", props.properties.deviceName, v11.subgroupSize, shape[0], shape[1], shape[2]);
    std::map<std::string, std::pair<uint64_t, double>> reference;
    std::map<std::string, std::vector<U>> expected;
    for (int a = 2; a < argc; a++) {
        const std::string arg = argv[a], key = arg.substr(0, arg.find('=')), kernel = key.substr(0, key.find(':'));
        const bool matrix = key.find(":coopmat") != std::string::npos;
        if (matrix && !shape[0]) { std::printf("%-20s unsupported\n", key.c_str()); continue; }
        std::ifstream f(arg.substr(arg.find('=') + 1), std::ios::binary);
        std::vector<char> code((std::istreambuf_iterator<char>(f)), {});
        VkShaderModuleCreateInfo mi{};
        mi.sType = VK_STRUCTURE_TYPE_SHADER_MODULE_CREATE_INFO;
        mi.codeSize = code.size();
        mi.pCode = reinterpret_cast<const U *>(code.data());
        VkShaderModule module{};
        check(vkCreateShaderModule(dev, &mi, nullptr, &module));
        // Matrix kernels run one subgroup per output tile, up to 64 lanes.
        U group = 64;
        VkPipelineShaderStageRequiredSubgroupSizeCreateInfo req{};
        req.sType = VK_STRUCTURE_TYPE_PIPELINE_SHADER_STAGE_REQUIRED_SUBGROUP_SIZE_CREATE_INFO;
        const char *force = std::getenv("BENCH_SUBGROUP");
        const U sub = force ? U(std::stoul(force)) : v11.subgroupSize;
        if (force) req.requiredSubgroupSize = sub;
        if (matrix) {
            const U tiles = 256 / (shape[0] * shape[1]) * (kernel == "mlp" ? 4 : 1);
            group = std::min(64u, sub * tiles);
        }
        U values[4] = {shape[0], shape[1], shape[2], group};
        VkSpecializationMapEntry map4[4] = {{0, 0, 4}, {1, 4, 4}, {2, 8, 4}, {3, 12, 4}};
        VkSpecializationInfo spec{4, map4, sizeof values, values};
        VkComputePipelineCreateInfo cp{};
        cp.sType = VK_STRUCTURE_TYPE_COMPUTE_PIPELINE_CREATE_INFO;
        cp.layout = pipeLayout;
        cp.stage.sType = VK_STRUCTURE_TYPE_PIPELINE_SHADER_STAGE_CREATE_INFO;
        cp.stage.stage = VK_SHADER_STAGE_COMPUTE_BIT;
        cp.stage.module = module;
        cp.stage.pName = "main";
        cp.stage.pSpecializationInfo = &spec;
        if (matrix) cp.stage.flags = VK_PIPELINE_SHADER_STAGE_CREATE_REQUIRE_FULL_SUBGROUPS_BIT;
        if (force) cp.stage.pNext = &req;
        VkPipeline pipe{};
        check(vkCreateComputePipelines(dev, VK_NULL_HANDLE, 1, &cp, nullptr, &pipe));
        const U groups = 8160, repeat = 16; // one 1080p frame of 16x16 blocks
        std::vector<double> times;
        uint64_t hash = 0;
        for (int run = 0; run < 24; run++) {
            VkCommandBufferBeginInfo begin{};
            begin.sType = VK_STRUCTURE_TYPE_COMMAND_BUFFER_BEGIN_INFO;
            check(vkBeginCommandBuffer(cmd, &begin));
            vkCmdResetQueryPool(cmd, queries, 0, 2);
            VkBufferCopy copy{0, 0, size};
            vkCmdCopyBuffer(cmd, buffers[2], buffers[0], 1, &copy);
            vkCmdFillBuffer(cmd, buffers[1], 0, size, 0);
            VkMemoryBarrier b{};
            b.sType = VK_STRUCTURE_TYPE_MEMORY_BARRIER;
            b.srcAccessMask = b.dstAccessMask = VK_ACCESS_MEMORY_READ_BIT | VK_ACCESS_MEMORY_WRITE_BIT;
            auto barrier = [&] { vkCmdPipelineBarrier(cmd, VK_PIPELINE_STAGE_ALL_COMMANDS_BIT, VK_PIPELINE_STAGE_ALL_COMMANDS_BIT, 0, 1, &b, 0, nullptr, 0, nullptr); };
            barrier();
            vkCmdBindPipeline(cmd, VK_PIPELINE_BIND_POINT_COMPUTE, pipe);
            vkCmdBindDescriptorSets(cmd, VK_PIPELINE_BIND_POINT_COMPUTE, pipeLayout, 0, 1, &set, 0, nullptr);
            vkCmdWriteTimestamp(cmd, VK_PIPELINE_STAGE_BOTTOM_OF_PIPE_BIT, queries, 0);
            for (U k = 0; k < repeat; k++) { vkCmdDispatch(cmd, groups, 1, 1); barrier(); }
            vkCmdWriteTimestamp(cmd, VK_PIPELINE_STAGE_BOTTOM_OF_PIPE_BIT, queries, 1);
            vkCmdCopyBuffer(cmd, buffers[1], buffers[3], 1, &copy);
            check(vkEndCommandBuffer(cmd));
            VkSubmitInfo sub2{};
            sub2.sType = VK_STRUCTURE_TYPE_SUBMIT_INFO;
            sub2.commandBufferCount = 1;
            sub2.pCommandBuffers = &cmd;
            check(vkQueueSubmit(queue, 1, &sub2, VK_NULL_HANDLE));
            check(vkQueueWaitIdle(queue));
            uint64_t t[2];
            check(vkGetQueryPoolResults(dev, queries, 0, 2, sizeof t, t, 8, VK_QUERY_RESULT_64_BIT | VK_QUERY_RESULT_WAIT_BIT));
            if (run >= 8) times.push_back(double(t[1] - t[0]) * props.properties.limits.timestampPeriod / repeat);
            if (!run) {
                hash = 1469598103934665603ull;
                for (U i = 0; i < size / 4; i++) hash = (hash ^ static_cast<U *>(map[3])[i]) * 1099511628211ull;
            }
        }
        std::sort(times.begin(), times.end());
        const double ns = times[times.size() / 2];
        const U *words = static_cast<U *>(map[3]);
        if (!reference.count(kernel)) {
            reference[kernel] = {hash, ns};
            expected[kernel].assign(words, words + size / 4);
        }
        std::printf("%-20s group=%-3u %9.1f us/1080p-pass  %.2fx  %s\n", key.c_str(), group, ns / 1000,
                    reference[kernel].second / ns, hash == reference[kernel].first ? "exact" : "MISMATCH");
        if (hash != reference[kernel].first) {
            U bad = 0, first = size / 4;
            for (U i = 0; i < size / 4; i++)
                if (words[i] != expected[kernel][i]) { bad++; first = std::min(first, i); }
            std::printf("  %u words differ, first at %u: %u instead of %u\n", bad, first, words[first], expected[kernel][first]);
        }
        std::fflush(stdout);
        vkDestroyPipeline(dev, pipe, nullptr);
        vkDestroyShaderModule(dev, module, nullptr);
    }
    return 0;
} catch (const std::exception &e) {
    std::fprintf(stderr, "%s\n", e.what());
    return 1;
}
