// Prints the matrix and integer-dot-product capabilities that decide which
// optional Solo shader variant can run on each Vulkan device.
#include <vulkan/vulkan.h>
#include <cstdint>
#include <cstdio>
#include <cstring>
#include <vector>

static const char *typeName(VkComponentTypeKHR t) {
    switch (t) {
    case VK_COMPONENT_TYPE_FLOAT16_KHR: return "f16";
    case VK_COMPONENT_TYPE_FLOAT32_KHR: return "f32";
    case VK_COMPONENT_TYPE_FLOAT64_KHR: return "f64";
    case VK_COMPONENT_TYPE_SINT8_KHR: return "i8";
    case VK_COMPONENT_TYPE_SINT16_KHR: return "i16";
    case VK_COMPONENT_TYPE_SINT32_KHR: return "i32";
    case VK_COMPONENT_TYPE_SINT64_KHR: return "i64";
    case VK_COMPONENT_TYPE_UINT8_KHR: return "u8";
    case VK_COMPONENT_TYPE_UINT16_KHR: return "u16";
    case VK_COMPONENT_TYPE_UINT32_KHR: return "u32";
    case VK_COMPONENT_TYPE_UINT64_KHR: return "u64";
    default: return "?";
    }
}

int main() {
    VkApplicationInfo app{};
    app.sType = VK_STRUCTURE_TYPE_APPLICATION_INFO;
    app.apiVersion = VK_API_VERSION_1_3;
    VkInstanceCreateInfo ci{};
    ci.sType = VK_STRUCTURE_TYPE_INSTANCE_CREATE_INFO;
    ci.pApplicationInfo = &app;
    VkInstance instance{};
    if (vkCreateInstance(&ci, nullptr, &instance) != VK_SUCCESS)
        return 1;
    uint32_t count = 0;
    vkEnumeratePhysicalDevices(instance, &count, nullptr);
    std::vector<VkPhysicalDevice> gpus(count);
    vkEnumeratePhysicalDevices(instance, &count, gpus.data());
    auto query = reinterpret_cast<PFN_vkGetPhysicalDeviceCooperativeMatrixPropertiesKHR>(
        vkGetInstanceProcAddr(instance, "vkGetPhysicalDeviceCooperativeMatrixPropertiesKHR"));
    for (uint32_t i = 0; i < count; i++) {
        uint32_t n = 0;
        vkEnumerateDeviceExtensionProperties(gpus[i], nullptr, &n, nullptr);
        std::vector<VkExtensionProperties> exts(n);
        vkEnumerateDeviceExtensionProperties(gpus[i], nullptr, &n, exts.data());
        auto has = [&](const char *name) {
            for (const auto &e : exts)
                if (!std::strcmp(e.extensionName, name))
                    return true;
            return false;
        };
        const bool coop = has(VK_KHR_COOPERATIVE_MATRIX_EXTENSION_NAME);
        VkPhysicalDeviceProperties base{};
        vkGetPhysicalDeviceProperties(gpus[i], &base);
        if (base.apiVersion < VK_API_VERSION_1_3) {
            std::printf("device %u: %s (Vulkan < 1.3)\n", i, base.deviceName);
            continue;
        }
        VkPhysicalDeviceCooperativeMatrixPropertiesKHR cm{};
        cm.sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_COOPERATIVE_MATRIX_PROPERTIES_KHR;
        VkPhysicalDeviceVulkan13Properties v13{};
        v13.sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_VULKAN_1_3_PROPERTIES;
        v13.pNext = coop ? &cm : nullptr;
        VkPhysicalDeviceVulkan11Properties v11{};
        v11.sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_VULKAN_1_1_PROPERTIES;
        v11.pNext = &v13;
        VkPhysicalDeviceProperties2 p2{};
        p2.sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_PROPERTIES_2;
        p2.pNext = &v11;
        vkGetPhysicalDeviceProperties2(gpus[i], &p2);
        VkPhysicalDeviceCooperativeMatrixFeaturesKHR cf{};
        cf.sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_COOPERATIVE_MATRIX_FEATURES_KHR;
        VkPhysicalDeviceVulkan13Features f13{};
        f13.sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_VULKAN_1_3_FEATURES;
        f13.pNext = coop ? &cf : nullptr;
        VkPhysicalDeviceVulkan12Features f12{};
        f12.sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_VULKAN_1_2_FEATURES;
        f12.pNext = &f13;
        VkPhysicalDeviceVulkan11Features f11{};
        f11.sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_VULKAN_1_1_FEATURES;
        f11.pNext = &f12;
        VkPhysicalDeviceFeatures2 f2{};
        f2.sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_FEATURES_2;
        f2.pNext = &f11;
        vkGetPhysicalDeviceFeatures2(gpus[i], &f2);
        std::printf("device %u: %s vendor=%04x api=%u.%u\n", i, p2.properties.deviceName, p2.properties.vendorID,
                    VK_API_VERSION_MAJOR(base.apiVersion), VK_API_VERSION_MINOR(base.apiVersion));
        std::printf("  subgroup default=%u min=%u max=%u required_compute=%u full=%u size_control=%u ops=%x shared=%u\n",
                    v11.subgroupSize, v13.minSubgroupSize, v13.maxSubgroupSize,
                    (v13.requiredSubgroupSizeStages & VK_SHADER_STAGE_COMPUTE_BIT) != 0, f13.computeFullSubgroups,
                    f13.subgroupSizeControl, v11.subgroupSupportedOperations,
                    base.limits.maxComputeSharedMemorySize);
        std::printf("  float16=%u int8=%u int16=%u storage16=%u storage8=%u memory_model=%u\n", f12.shaderFloat16,
                    f12.shaderInt8, f2.features.shaderInt16, f11.storageBuffer16BitAccess,
                    f12.storageBuffer8BitAccess, f12.vulkanMemoryModel);
        std::printf("  dot=%u accelerated: 8bit u/s/mixed=%u/%u/%u packed4x8 u/s/mixed=%u/%u/%u 16bit u/s/mixed=%u/%u/%u\n",
                    f13.shaderIntegerDotProduct, v13.integerDotProduct8BitUnsignedAccelerated,
                    v13.integerDotProduct8BitSignedAccelerated, v13.integerDotProduct8BitMixedSignednessAccelerated,
                    v13.integerDotProduct4x8BitPackedUnsignedAccelerated,
                    v13.integerDotProduct4x8BitPackedSignedAccelerated,
                    v13.integerDotProduct4x8BitPackedMixedSignednessAccelerated,
                    v13.integerDotProduct16BitUnsignedAccelerated, v13.integerDotProduct16BitSignedAccelerated,
                    v13.integerDotProduct16BitMixedSignednessAccelerated);
        if (!coop || !query)
            continue;
        std::printf("  cooperativeMatrix=%u compute=%u\n", cf.cooperativeMatrix,
                    (cm.cooperativeMatrixSupportedStages & VK_SHADER_STAGE_COMPUTE_BIT) != 0);
        n = 0;
        query(gpus[i], &n, nullptr);
        VkCooperativeMatrixPropertiesKHR init{};
        init.sType = VK_STRUCTURE_TYPE_COOPERATIVE_MATRIX_PROPERTIES_KHR;
        std::vector<VkCooperativeMatrixPropertiesKHR> props(n, init);
        query(gpus[i], &n, props.data());
        for (const auto &p : props)
            std::printf("  M=%-2u N=%-2u K=%-2u A=%-3s B=%-3s C=%-3s R=%-3s sat=%u scope=%u\n", p.MSize, p.NSize, p.KSize,
                        typeName(p.AType), typeName(p.BType), typeName(p.CType), typeName(p.ResultType),
                        p.saturatingAccumulation, unsigned(p.scope));
    }
    vkDestroyInstance(instance, nullptr);
    return 0;
}
