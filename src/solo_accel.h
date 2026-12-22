// Optional Vulkan 1.3 capabilities used by the Solo encoder. Everything here
// changes speed only: each accelerated shader returns the scalar integers.
#pragma once
#include <vulkan/vulkan.h>
#include <cstdint>
#include <cstdlib>
#include <cstring>
#include <stdexcept>
#include <string>
#include <vector>

struct SoloAccel {
    bool vulkan13 = false;
    bool dotSupported = false;    // packed signed 4x8 dot products exist
    bool dotAccelerated = false;  // ... and the driver calls them fast
    bool subgroupControl = false; // a pipeline can require a subgroup size
    uint32_t subgroupMin = 0, subgroupMax = 0;
    // Best fp16 x fp16 -> fp32 cooperative matrix tile (M x N x K), or zeros.
    // Shapes differ by vendor (16x16x16, 8x16x16, 8x8x16...), so they are
    // always enumerated and never assumed.
    uint32_t matrix[3] = {0, 0, 0};

    static uint32_t apiVersion() {
        uint32_t version = VK_API_VERSION_1_1;
        vkEnumerateInstanceVersion(&version);
        return version >= VK_API_VERSION_1_3 ? VK_API_VERSION_1_3 : VK_API_VERSION_1_1;
    }
    void probe(VkInstance instance, VkPhysicalDevice gpu, uint32_t deviceVersion) {
        *this = SoloAccel{};
        if (apiVersion() < VK_API_VERSION_1_3 || deviceVersion < VK_API_VERSION_1_3) return;
        vulkan13 = true;
        VkPhysicalDeviceVulkan13Properties p13{};
        p13.sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_VULKAN_1_3_PROPERTIES;
        VkPhysicalDeviceProperties2 props{};
        props.sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_PROPERTIES_2;
        props.pNext = &p13;
        vkGetPhysicalDeviceProperties2(gpu, &props);
        VkPhysicalDeviceVulkan13Features f13{};
        f13.sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_VULKAN_1_3_FEATURES;
        VkPhysicalDeviceFeatures2 features{};
        features.sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_FEATURES_2;
        features.pNext = &f13;
        vkGetPhysicalDeviceFeatures2(gpu, &features);
        dotSupported = f13.shaderIntegerDotProduct && f13.maintenance4;
        dotAccelerated = dotSupported && p13.integerDotProduct4x8BitPackedSignedAccelerated;
        subgroupControl = f13.subgroupSizeControl && (p13.requiredSubgroupSizeStages & VK_SHADER_STAGE_COMPUTE_BIT);
        subgroupMin = p13.minSubgroupSize;
        subgroupMax = p13.maxSubgroupSize;
        uint32_t count = 0;
        vkEnumerateDeviceExtensionProperties(gpu, nullptr, &count, nullptr);
        std::vector<VkExtensionProperties> list(count);
        vkEnumerateDeviceExtensionProperties(gpu, nullptr, &count, list.data());
        bool found = false;
        for (const auto &e : list) found = found || !std::strcmp(e.extensionName, "VK_KHR_cooperative_matrix");
#ifdef VK_KHR_cooperative_matrix
        const auto query = reinterpret_cast<PFN_vkGetPhysicalDeviceCooperativeMatrixPropertiesKHR>(
            vkGetInstanceProcAddr(instance, "vkGetPhysicalDeviceCooperativeMatrixPropertiesKHR"));
        if (!found || !query) return;
        count = 0;
        if (query(gpu, &count, nullptr) != VK_SUCCESS || !count) return;
        VkCooperativeMatrixPropertiesKHR init{};
        init.sType = VK_STRUCTURE_TYPE_COOPERATIVE_MATRIX_PROPERTIES_KHR;
        std::vector<VkCooperativeMatrixPropertiesKHR> shapes(count, init);
        if (query(gpu, &count, shapes.data()) != VK_SUCCESS) return;
        for (const auto &s : shapes)
            if (s.AType == VK_COMPONENT_TYPE_FLOAT16_KHR && s.BType == VK_COMPONENT_TYPE_FLOAT16_KHR &&
                s.CType == VK_COMPONENT_TYPE_FLOAT32_KHR && s.ResultType == VK_COMPONENT_TYPE_FLOAT32_KHR &&
                s.scope == VK_SCOPE_SUBGROUP_KHR && s.MSize && s.NSize && s.KSize &&
                16 % s.MSize == 0 && 16 % s.NSize == 0 && 16 % s.KSize == 0 &&
                s.MSize * s.NSize * s.KSize > matrix[0] * matrix[1] * matrix[2]) {
                matrix[0] = s.MSize; matrix[1] = s.NSize; matrix[2] = s.KSize;
            }
#else
        (void)found; (void)instance;
#endif
    }
    // Environment switch: unset or "auto", "0" or "1".
    static int choice(const char *name) {
        const char *v = std::getenv(name);
        if (!v || !std::strcmp(v, "auto")) return -1;
        if (std::strcmp(v, "0") && std::strcmp(v, "1")) throw std::runtime_error(std::string(name) + " must be auto, 0 or 1");
        return v[0] - '0';
    }
    bool useDot(int wanted) const { return wanted < 0 ? dotAccelerated : wanted == 1 && dotSupported; }
};
