// Shared C-ABI Vulkan Compute Solo AV1 Encoder core library.
// Reuses the verified Phase 8A-10 Vulkan compute pipeline without external codec dependencies.
#include "solo_api.h"
#include "solo_format.h"
#include <vulkan/vulkan.h>
#include "solo_accel.h"

#ifdef _WIN32
#ifndef NOMINMAX
#define NOMINMAX
#endif
#include <windows.h>
#else
#include <dlfcn.h>
#include <unistd.h>
#endif

#include <algorithm>
#include <cctype>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <filesystem>
#include <fstream>
#include <stdexcept>
#include <string>
#include <vector>

namespace fs = std::filesystem;
using U = uint32_t;

namespace {

void checkVk(VkResult v) {
    if (v != VK_SUCCESS)
        throw std::runtime_error("Vulkan error " + std::to_string(int(v)));
}

void need(bool ok, const char *msg) {
    if (!ok)
        throw std::runtime_error(msg);
}

void writeErr(char *buf, size_t cap, const char *msg) {
    if (!buf || !cap)
        return;
    std::snprintf(buf, cap, "%s", msg ? msg : "unknown error");
}

// Tile grid in superblocks. Mirrors tools/solo.cpp and src/solo_v2.comp.
void tileGrid(U cols, U rows, U height, bool balanced, U &tc, U &tr) {
    tc = std::min(cols, 8u);
    tr = std::min(rows, 8u);
    if (!balanced)
        return;
    U best[5] = {~0u, ~0u, ~0u, ~0u, ~0u};
    for (U c = 1; c <= std::min(cols, 8u); c++) {
        for (U r = 1; r <= std::min(64u / c, rows); r++) {
            U w = (cols + c - 1) / c;
            U h = (rows + r - 1) / r;
            U diag = (height % 16 ? 8u : 4u) * w + 4u * h - 1u;
            if (diag > 48u || c * r * 4u * h > 768u)
                continue;
            U key[5] = {w * h, diag, w * h - (cols / c) * (rows / r), 64u - c * r, c > r ? c - r : r - c};
            if (std::lexicographical_compare(key, key + 5, best, best + 5)) {
                std::copy(key, key + 5, best);
                tc = c;
                tr = r;
            }
        }
    }
}

bool hasAssets(const fs::path &dir, bool v2) {
    std::error_code ec;
    const char *spv = v2 ? "solo_v2.spv" : "solo.spv";
    const char *tbl = v2 ? "av1_tables_v2.bin" : "av1_tables.bin";
    return fs::exists(dir / spv, ec) && fs::exists(dir / tbl, ec);
}

fs::path moduleDir() {
#ifdef _WIN32
    HMODULE hm = nullptr;
    if (GetModuleHandleExA(GET_MODULE_HANDLE_EX_FLAG_FROM_ADDRESS |
                           GET_MODULE_HANDLE_EX_FLAG_UNCHANGED_REFCOUNT,
                           reinterpret_cast<LPCSTR>(&moduleDir), &hm)) {
        char path[32768];
        DWORD len = GetModuleFileNameA(hm, path, sizeof(path));
        if (len && len < sizeof(path))
            return fs::path(std::string(path, len)).parent_path();
    }
    char path[32768];
    DWORD len = GetModuleFileNameA(nullptr, path, sizeof(path));
    if (len && len < sizeof(path))
        return fs::path(std::string(path, len)).parent_path();
#else
    Dl_info info{};
    if (dladdr(reinterpret_cast<const void *>(&moduleDir), &info) && info.dli_fname) {
        std::error_code ec;
        auto p = fs::canonical(info.dli_fname, ec);
        if (!ec)
            return p.parent_path();
        return fs::path(info.dli_fname).parent_path();
    }
    std::error_code ec;
    auto exe = fs::read_symlink("/proc/self/exe", ec);
    if (!ec)
        return exe.parent_path();
#endif
    return fs::current_path();
}

fs::path resolveAssetDir(const char *hint, bool v2) {
    std::vector<fs::path> candidates;
    if (hint && *hint) {
        fs::path h(hint);
        candidates.push_back(h);
        candidates.push_back(h / "build");
    }
    if (const char *env = std::getenv("SOLO_DIR"); env && *env) {
        fs::path e(env);
        candidates.push_back(e / "build");
        candidates.push_back(e);
    }
    fs::path mod = moduleDir();
    candidates.push_back(mod);
    candidates.push_back(mod / "solo");
    candidates.push_back(mod / "build");
    candidates.push_back(mod.parent_path());
    candidates.push_back(mod.parent_path() / "build");
    candidates.push_back(mod.parent_path().parent_path() / "build");
    candidates.push_back(fs::path("build"));
    candidates.push_back(fs::path("."));

    for (const auto &dir : candidates) {
        if (!dir.empty() && hasAssets(dir, v2))
            return dir;
    }
    throw std::runtime_error(v2
        ? "cannot locate solo_v2.spv and av1_tables_v2.bin (set SOLO_DIR or place next to plugin)"
        : "cannot locate solo.spv and av1_tables.bin (set SOLO_DIR or place next to plugin)");
}

std::vector<U> readWords(const fs::path &path) {
    std::ifstream f(path, std::ios::binary | std::ios::ate);
    if (!f)
        throw std::runtime_error("cannot read " + path.string());
    auto size = f.tellg();
    need(size > 0 && size % 4 == 0, "invalid shader/table binary size");
    std::vector<U> v(size_t(size) / 4);
    f.seekg(0);
    need(bool(f.read(reinterpret_cast<char *>(v.data()), size)), "short binary read");
    return v;
}

uint64_t fingerprint(const void *data, size_t size) {
    auto bytes = static_cast<const unsigned char *>(data);
    uint64_t h = 14695981039346656037ULL;
    for (size_t i = 0; i < size; i++)
        h = (h ^ bytes[i]) * 1099511628211ULL;
    return h;
}

// Parse AV1 OBU framing from an encoded keyframe and extract the Sequence Header OBU (type 1).
bool extractSequenceHeader(const uint8_t *data, size_t size, std::vector<uint8_t> &out) {
    size_t pos = 0;
    while (pos < size) {
        size_t obuStart = pos;
        uint8_t hdr = data[pos++];
        if (hdr & 0x80u)
            return false; // forbidden bit
        uint8_t obuType = (hdr >> 3) & 0x0Fu;
        bool hasExt = (hdr & 0x04u) != 0;
        bool hasSize = (hdr & 0x02u) != 0;
        if (hasExt) {
            if (pos >= size)
                return false;
            pos++;
        }
        size_t payloadSize = 0;
        if (hasSize) {
            unsigned shift = 0;
            bool done = false;
            for (int i = 0; i < 8 && pos < size; i++) {
                uint8_t b = data[pos++];
                payloadSize |= size_t(b & 0x7Fu) << shift;
                shift += 7;
                if (!(b & 0x80u)) {
                    done = true;
                    break;
                }
            }
            if (!done)
                return false;
        } else {
            payloadSize = size - pos;
        }
        if (pos + payloadSize > size)
            return false;
        size_t obuEnd = pos + payloadSize;
        if (obuType == 1u) {
            out.assign(data + obuStart, data + obuEnd);
            return true;
        }
        pos = obuEnd;
    }
    return false;
}

inline uint8_t clampU8(int v) {
    return static_cast<uint8_t>(v < 0 ? 0 : (v > 255 ? 255 : v));
}

} // namespace

struct SoloEncoder {
    VkInstance instance{};
    VkPhysicalDevice gpu{};
    VkDevice dev{};
    VkQueue queue{};
    VkBuffer buf[3]{};
    VkDeviceMemory mem[3]{};
    VkBuffer bufIn{};
    VkDeviceMemory memIn{};
    U *inHost = nullptr;
    bool inBound = false;
    const char *inputMode = "cached";
    U rangeCoop = 0;
    U subgroupSize = 0;
    VkCommandPool pool{};
    VkCommandBuffer cmd{};
    VkDescriptorPool dp{};
    VkDescriptorSetLayout dl{};
    VkDescriptorSet ds{};
    VkPipelineLayout pl{};
    VkPipeline pipes[23]{};
    VkShaderModule module{};
    VkFence fence{};
    VkPipelineCache cache{};
    fs::path assetDir;
    fs::path cachePath;
    uint64_t loadedHash = 0;
    U *host = nullptr;

    U width = 0;
    U height = 0;
    U fpsNum = 60;
    U fpsDen = 1;
    U userKbps = 0;
    U effKbps = 0;
    U qindex = 160;
    U gop = 120;
    U zone = 48;
    U lanes = 1;
    U flags = U(SOLO_FLAGS_QUALITY & UINT32_MAX);
    U flagsHigh = U(SOLO_FLAGS_QUALITY >> 32); // bits 32 to 63, Phase 11 onwards
    SoloAccel accel;
    SoloFormat fmt;
    bool useDot = false;
    const char *accelText = "dp4a=0 coopmat=0";
    U txRatio = 6;
    U frameIdx = 0;
    bool directInput = false;
    char deviceName[256]{};
    std::vector<uint8_t> seqHeader;

    static constexpr U CTRL = 46080 * 512 + 2 * (1920 * 1088 * 3 / 8);
    static constexpr U STAT = 817000;
    static constexpr U SRC = 32768;
    static constexpr U OBU = 840000;
    static constexpr U RECON = 1500000;

    ~SoloEncoder() {
        if (dev) {
            vkDeviceWaitIdle(dev);
            if (host)
                vkUnmapMemory(dev, mem[0]);
            if (inHost)
                vkUnmapMemory(dev, memIn);
            if (bufIn)
                vkDestroyBuffer(dev, bufIn, nullptr);
            if (memIn)
                vkFreeMemory(dev, memIn, nullptr);
            if (pool)
                vkDestroyCommandPool(dev, pool, nullptr);
            if (fence)
                vkDestroyFence(dev, fence, nullptr);
            for (auto pipe : pipes)
                if (pipe)
                    vkDestroyPipeline(dev, pipe, nullptr);
            if (cache)
                vkDestroyPipelineCache(dev, cache, nullptr);
            if (module)
                vkDestroyShaderModule(dev, module, nullptr);
            if (pl)
                vkDestroyPipelineLayout(dev, pl, nullptr);
            if (dp)
                vkDestroyDescriptorPool(dev, dp, nullptr);
            if (dl)
                vkDestroyDescriptorSetLayout(dev, dl, nullptr);
            for (int i = 0; i < 3; i++) {
                if (buf[i])
                    vkDestroyBuffer(dev, buf[i], nullptr);
                if (mem[i])
                    vkFreeMemory(dev, mem[i], nullptr);
            }
            vkDestroyDevice(dev, nullptr);
        }
        if (instance)
            vkDestroyInstance(instance, nullptr);
    }

    U *inputWords() const { return inHost ? inHost : host; }
    uint8_t *inputBytes() const { return reinterpret_cast<uint8_t *>(inputWords() + fmt.source()); }

    void openCache(const VkPhysicalDeviceProperties &props, const std::vector<U> &shader) {
        char name[160];
        std::snprintf(name, sizeof(name), "solo-%04x-%04x-%016llx-%llu.cache",
                      props.vendorID, props.deviceID,
                      static_cast<unsigned long long>(fingerprint(shader.data(), shader.size() * 4) ^ (fmt.extended() ? fmt.spec() : 0u)),
                      static_cast<unsigned long long>(uint64_t(flagsHigh) << 32 | flags));

        // Try assetDir first; fall back to OS temp directory when installed under Program Files.
        std::error_code ec;
        fs::path primary = assetDir / name;
        fs::path fallback = fs::temp_directory_path(ec) / name;
        cachePath = primary;
        fs::path readPath = fs::exists(primary, ec) ? primary : (fs::exists(fallback, ec) ? fallback : primary);

        std::ifstream f(readPath, std::ios::binary | std::ios::ate);
        auto size = f ? f.tellg() : std::streampos(-1);
        std::vector<char> data;
        VkPipelineCacheCreateInfo info{};
        info.sType = VK_STRUCTURE_TYPE_PIPELINE_CACHE_CREATE_INFO;
        if (size >= 40 && size <= 64 * 1024 * 1024) {
            data.resize(size_t(size) - 8);
            uint64_t hash = 0;
            f.seekg(0);
            if (f.read(reinterpret_cast<char *>(&hash), 8) &&
                f.read(data.data(), std::streamsize(data.size())) &&
                fingerprint(data.data(), data.size()) == hash) {
                U header[4];
                std::memcpy(header, data.data(), 16);
                if (header[0] == 32 && header[1] == VK_PIPELINE_CACHE_HEADER_VERSION_ONE &&
                    header[2] == props.vendorID && header[3] == props.deviceID &&
                    !std::memcmp(data.data() + 16, props.pipelineCacheUUID, VK_UUID_SIZE)) {
                    loadedHash = hash;
                    info.initialDataSize = data.size();
                    info.pInitialData = data.data();
                }
            }
        }
        if (vkCreatePipelineCache(dev, &info, nullptr, &cache) != VK_SUCCESS) {
            info.initialDataSize = 0;
            info.pInitialData = nullptr;
            checkVk(vkCreatePipelineCache(dev, &info, nullptr, &cache));
        }
    }

    void saveCache() {
        size_t size = 0;
        if (vkGetPipelineCacheData(dev, cache, &size, nullptr) != VK_SUCCESS || !size || size > (64u << 20))
            return;
        std::vector<char> data(size);
        if (vkGetPipelineCacheData(dev, cache, &size, data.data()) != VK_SUCCESS)
            return;
        auto hash = fingerprint(data.data(), size);
        if (hash == loadedHash)
            return;
        auto tryWrite = [&](const fs::path &p) -> bool {
            std::ofstream f(p, std::ios::binary);
            if (!f)
                return false;
            f.write(reinterpret_cast<const char *>(&hash), 8);
            f.write(data.data(), std::streamsize(size));
            return bool(f);
        };
        if (!tryWrite(cachePath)) {
            std::error_code ec;
            fs::path fallback = fs::temp_directory_path(ec) / cachePath.filename();
            if (!ec)
                tryWrite(fallback);
        }
    }

    void submit() {
        checkVk(vkEndCommandBuffer(cmd));
        checkVk(vkResetFences(dev, 1, &fence));
        VkSubmitInfo sub{};
        sub.sType = VK_STRUCTURE_TYPE_SUBMIT_INFO;
        sub.commandBufferCount = 1;
        sub.pCommandBuffers = &cmd;
        checkVk(vkQueueSubmit(queue, 1, &sub, fence));
        checkVk(vkWaitForFences(dev, 1, &fence, VK_TRUE, 10000000000ULL));
    }

    void init(const SoloConfig &cfg) {
        fmt.set(cfg.bit_depth, cfg.chroma_format);
        width = cfg.width;
        height = cfg.height;
        fpsNum = cfg.fps_num ? cfg.fps_num : 60u;
        fpsDen = cfg.fps_den ? cfg.fps_den : 1u;
        qindex = cfg.qindex ? cfg.qindex : 160u;
        gop = cfg.gop ? cfg.gop : 120u;
        zone = cfg.deadzone ? cfg.deadzone : 48u;
        const uint64_t mask = (cfg.flags == SOLO_FLAGS_DEFAULT || cfg.flags == UINT32_MAX) ? SOLO_FLAGS_QUALITY : cfg.flags;
        flags = U(mask);
        flagsHigh = U(mask >> 32);
        need(!fmt.extended() || ((flags & 3584u) == 3584u && !(flags & 8388608u)),
             "extended formats require a filtered single-reference v2 preset");
        userKbps = cfg.kbps;
        effKbps = solo_effective_kbps(userKbps, fpsNum, fpsDen);

        need(width >= 64 && width <= 1920 && (width % 64) == 0,
             "width must be 64..1920 and a multiple of 64");
        need(height >= 8 && height <= 1088 && (height % 2) == 0 &&
             ((flags & 1024u) != 0u || (height % 8) == 0),
             "height must be 8..1088 and even (a multiple of 8 without the v2 pipeline)");
        need(qindex >= 1 && qindex <= 255, "qindex must be 1..255");
        need(gop >= 1, "gop must be >= 1");
        need(zone >= 32 && zone <= 128, "deadzone must be 32..128");
        need(cfg.warmup <= 1000, "warmup must be 0..1000");

        need(!(flags & 65536u) || (flags & 2048u), "GOLDEN requires filtered reference output");
        need((!(flags & (1u << 28)) || (flags & 1024u)) &&
             (!(flags & 8388608u) || (flags & 65536u)),
             "unsupported flags combination");
        need(!(flags >> 25) || ((flags & (1u << 25)) && (flags & 491431u) == 491431u && !(flags & 4194304u)),
             "v2 flags require Phase 5 base");
        need(!(flags & (1u << 28)) || (flags & (1u << 25)), "balanced tiles require Jev v2");
        need(!(flags & (1u << 29)) || (flags & (1u << 25)), "Phase 8B requires Jev v2");
        need(!(flags & (1u << 30)) || (flags & (1u << 29)), "Phase 9 requires Phase 8B");
        need(!(flags & (1u << 31)) || (flags & ~SOLO_FLAGS_EXPERIMENT) == SOLO_FLAGS_PHASE10, "Phase 10 requires the exact Phase 9 base");
        need(!flagsHigh || (mask & ~(uint64_t(SOLO_FLAGS_EXPERIMENT) | SOLO_FLAGS_EXPERIMENT_FILTER_MARGIN | SOLO_FLAGS_EXPERIMENT_DB_STRONG | SOLO_FLAGS_EXPERIMENT_COOP4 | SOLO_FLAG_PHASE13)) == SOLO_FLAGS_PHASE11, "Phase 11 requires the exact Phase 10 base");
        need(!(flags & (1u << 27)) || !(flags & 16777216u), "choose one TX set");
        U jev = (flags >> 19) & 15u;
        need(!jev || ((jev == 1 || jev == 2 || jev == 4 || jev == 8) &&
                      (flags & 523264u) == (491431u & 523264u)),
             "Jev requires Phase 5 base and one mode");
        need((flags < 16384u || (flags & 1024u)) && (!(flags & 256u) || (flags & 1u)) &&
             (!(flags & 256u) || (flags & 128u)) && (!(flags & 24u) || (flags & 1u)) && effKbps <= 100000u,
             "unsupported flags or bitrate");

        VkApplicationInfo app{};
        app.sType = VK_STRUCTURE_TYPE_APPLICATION_INFO;
        app.pApplicationName = "AnyGPU Solo AV1";
        app.apiVersion = SoloAccel::apiVersion();
        VkInstanceCreateInfo ci{};
        ci.sType = VK_STRUCTURE_TYPE_INSTANCE_CREATE_INFO;
        ci.pApplicationInfo = &app;
        checkVk(vkCreateInstance(&ci, nullptr, &instance));

        U count = 0;
        checkVk(vkEnumeratePhysicalDevices(instance, &count, nullptr));
        need(count > 0, "no Vulkan GPU found");
        need(cfg.device_index < count, "Vulkan device index out of range");
        std::vector<VkPhysicalDevice> gpus(count);
        checkVk(vkEnumeratePhysicalDevices(instance, &count, gpus.data()));
        gpu = gpus[cfg.device_index];

        VkPhysicalDeviceProperties props{};
        vkGetPhysicalDeviceProperties(gpu, &props);
        std::snprintf(deviceName, sizeof(deviceName), "%s", props.deviceName);

        vkGetPhysicalDeviceQueueFamilyProperties(gpu, &count, nullptr);
        std::vector<VkQueueFamilyProperties> list(count);
        vkGetPhysicalDeviceQueueFamilyProperties(gpu, &count, list.data());

        int qMode = cfg.queue_mode;
        if (qMode == SOLO_QUEUE_AUTO) {
            if (const char *env = std::getenv("SOLO_QUEUE")) {
                if (!std::strcmp(env, "graphics"))
                    qMode = SOLO_QUEUE_GRAPHICS;
                else if (!std::strcmp(env, "compute"))
                    qMode = SOLO_QUEUE_COMPUTE;
            }
        }
        auto usable = [&](U f) { return (list[f].queueFlags & VK_QUEUE_COMPUTE_BIT) != 0; };
        U family = count;
        for (int pass = 0; pass < 3 && family == count; pass++) {
            for (U f = 0; f < count; f++) {
                bool graphics = (list[f].queueFlags & VK_QUEUE_GRAPHICS_BIT) != 0;
                bool wanted = (pass == 2) ||
                              (pass == 0 ? (qMode == SOLO_QUEUE_GRAPHICS ? graphics : !graphics)
                                         : (qMode == SOLO_QUEUE_GRAPHICS ? !graphics : graphics));
                if (usable(f) && wanted) {
                    family = f;
                    break;
                }
            }
        }
        need(family < count, "no Vulkan compute queue available");

        lanes = cfg.lanes ? cfg.lanes : (props.vendorID == 0x1002 && !(flags & 1024u) ? 16u : 1u);
        need(lanes >= 1 && lanes <= 64, "lanes must be 1..64");

        VkPhysicalDeviceSubgroupProperties sub{};
        sub.sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_SUBGROUP_PROPERTIES;
        if (props.apiVersion >= VK_API_VERSION_1_1) {
            VkPhysicalDeviceProperties2 p2{};
            p2.sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_PROPERTIES_2;
            p2.pNext = &sub;
            vkGetPhysicalDeviceProperties2(gpu, &p2);
        }
        subgroupSize = sub.subgroupSize;
        // Coder, two CDF adapters and tape fetcher, plus the range follower in Phase 11.
        const U rangeRoles = (flagsHigh & 1u) ? ((flagsHigh & 8192u) ? 7u : 5u) : 4u;
        const bool coopOk = (flags & 1024u) && lanes == 1u && subgroupSize >= 16u && subgroupSize <= 64u &&
                            (sub.supportedStages & VK_SHADER_STAGE_COMPUTE_BIT) &&
                            (sub.supportedOperations & VK_SUBGROUP_FEATURE_BASIC_BIT) &&
                            rangeRoles * subgroupSize <= props.limits.maxComputeWorkGroupSize[0] &&
                            rangeRoles * subgroupSize <= props.limits.maxComputeWorkGroupInvocations;
        bool coop = coopOk && props.deviceType != VK_PHYSICAL_DEVICE_TYPE_INTEGRATED_GPU;
        if (cfg.range_coop == SOLO_RANGE_COOP_OFF)
            coop = false;
        else if (cfg.range_coop == SOLO_RANGE_COOP_ON)
            coop = coopOk;
        else if (const char *env = std::getenv("SOLO_RANGE_COOP")) {
            if (!std::strcmp(env, "0"))
                coop = false;
            else if (!std::strcmp(env, "1"))
                coop = coopOk;
        }
        rangeCoop = coop ? subgroupSize : 0u;

        float priority = 1.0f;
        VkDeviceQueueCreateInfo qi{};
        qi.sType = VK_STRUCTURE_TYPE_DEVICE_QUEUE_CREATE_INFO;
        qi.queueFamilyIndex = family;
        qi.queueCount = 1;
        qi.pQueuePriorities = &priority;
        VkDeviceCreateInfo di{};
        di.sType = VK_STRUCTURE_TYPE_DEVICE_CREATE_INFO;
        di.queueCreateInfoCount = 1;
        di.pQueueCreateInfos = &qi;
        // Optional speedups. The Vulkan 1.1 shader is the bit-exact fallback.
        const bool v2 = (flags & 1024u) != 0;
        assetDir = resolveAssetDir(cfg.asset_dir, v2);
        accel.probe(instance, gpu, props.apiVersion);
        std::error_code ec;
        useDot = !fmt.extended() && v2 && accel.useDot(SoloAccel::choice("SOLO_DP4A")) &&
                 fs::is_regular_file(assetDir / "solo_v2_dp4a.spv", ec);
        if (useDot)
            accelText = "dp4a=1 coopmat=0";
        (void)SoloAccel::choice("SOLO_COOPMAT"); // validated only: no matrix kernel beat the scalar one
        VkPhysicalDeviceVulkan13Features f13{};
        f13.sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_VULKAN_1_3_FEATURES;
        f13.shaderIntegerDotProduct = useDot ? VK_TRUE : VK_FALSE;
        // SPIR-V 1.6 declares workgroup sizes with LocalSizeId, which needs maintenance4.
        f13.maintenance4 = f13.shaderIntegerDotProduct;
        if (useDot)
            di.pNext = &f13;
        checkVk(vkCreateDevice(gpu, &di, nullptr, &dev));
        vkGetDeviceQueue(dev, family, 0, &queue);

        const U scratchMiB = fmt.extended() ? 328u : (flags & 65536u) ? 131u : (flags & 1024u) ? 128u : 96u;
        need(props.limits.maxStorageBufferRange >= (scratchMiB << 20),
             "insufficient GPU storage buffer range");

        VkDescriptorSetLayoutBinding binding[3]{};
        VkDescriptorBufferInfo infos[3]{};
        VkPhysicalDeviceMemoryProperties memory{};
        vkGetPhysicalDeviceMemoryProperties(gpu, &memory);
        for (U i = 0; i < 3; i++) {
            VkBufferCreateInfo bi{};
            bi.sType = VK_STRUCTURE_TYPE_BUFFER_CREATE_INFO;
            bi.size = VkDeviceSize(i == 0 ? fmt.transportMiB() : i == 1 ? scratchMiB : fmt.inputMiB()) << 20;
            bi.usage = VK_BUFFER_USAGE_STORAGE_BUFFER_BIT |
                       (i == 0 ? VK_BUFFER_USAGE_TRANSFER_SRC_BIT
                        : i == 1 ? VK_BUFFER_USAGE_INDIRECT_BUFFER_BIT
                                 : VK_BUFFER_USAGE_TRANSFER_DST_BIT);
            checkVk(vkCreateBuffer(dev, &bi, nullptr, &buf[i]));
            VkMemoryRequirements req{};
            vkGetBufferMemoryRequirements(dev, buf[i], &req);
            VkMemoryAllocateInfo ai{};
            ai.sType = VK_STRUCTURE_TYPE_MEMORY_ALLOCATE_INFO;
            ai.allocationSize = req.size;
            U mflags = i ? VK_MEMORY_PROPERTY_DEVICE_LOCAL_BIT
                         : (VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT | VK_MEMORY_PROPERTY_HOST_COHERENT_BIT);
            U k = 0;
            while (k < memory.memoryTypeCount &&
                   (!(req.memoryTypeBits & (1u << k)) ||
                    (memory.memoryTypes[k].propertyFlags & mflags) != mflags))
                k++;
            need(k < memory.memoryTypeCount, "no suitable Vulkan memory type");
            if (i == 0 && !std::getenv("SOLO_UNCACHED")) {
                U wanted = mflags | VK_MEMORY_PROPERTY_HOST_CACHED_BIT;
                for (U j = 0; j < memory.memoryTypeCount; j++) {
                    if ((req.memoryTypeBits & (1u << j)) &&
                        (memory.memoryTypes[j].propertyFlags & wanted) == wanted) {
                        k = j;
                        break;
                    }
                }
            }
            ai.memoryTypeIndex = k;
            checkVk(vkAllocateMemory(dev, &ai, nullptr, &mem[i]));
            checkVk(vkBindBufferMemory(dev, buf[i], mem[i], 0));
            infos[i] = {buf[i], 0, bi.size};
            binding[i] = {i, VK_DESCRIPTOR_TYPE_STORAGE_BUFFER, 1, VK_SHADER_STAGE_COMPUTE_BIT, nullptr};
        }
        checkVk(vkMapMemory(dev, mem[0], 0, VK_WHOLE_SIZE, 0, reinterpret_cast<void **>(&host)));

        const bool uma = props.deviceType == VK_PHYSICAL_DEVICE_TYPE_INTEGRATED_GPU;
        int inMode = cfg.input_mode;
        if (inMode == SOLO_INPUT_AUTO) {
            if (const char *env = std::getenv("SOLO_INPUT_MODE")) {
                if (!std::strcmp(env, "wc"))
                    inMode = SOLO_INPUT_WC;
                else if (!std::strcmp(env, "rebar"))
                    inMode = SOLO_INPUT_REBAR;
                else
                    inMode = SOLO_INPUT_CACHED;
            } else {
                inMode = SOLO_INPUT_CACHED;
            }
        }
        auto findType = [&](U bits, U required, U avoid) -> U {
            for (U j = 0; j < memory.memoryTypeCount; j++) {
                U f = memory.memoryTypes[j].propertyFlags;
                if ((bits & (1u << j)) && (f & required) == required && !(f & avoid))
                    return j;
            }
            return ~0u;
        };
        directInput = (flags & 1024u) && uma && inMode == SOLO_INPUT_CACHED && !std::getenv("SOLO_STAGE_INPUT");
        if (inMode != SOLO_INPUT_CACHED) {
            VkBufferCreateInfo bi{};
            bi.sType = VK_STRUCTURE_TYPE_BUFFER_CREATE_INFO;
            bi.size = fmt.inputMiB() << 20;
            bi.usage = VK_BUFFER_USAGE_STORAGE_BUFFER_BIT | VK_BUFFER_USAGE_TRANSFER_SRC_BIT;
            checkVk(vkCreateBuffer(dev, &bi, nullptr, &bufIn));
            VkMemoryRequirements req{};
            vkGetBufferMemoryRequirements(dev, bufIn, &req);
            const U visible = VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT | VK_MEMORY_PROPERTY_HOST_COHERENT_BIT;
            U k = ~0u;
            if (inMode == SOLO_INPUT_REBAR) {
                k = findType(req.memoryTypeBits, visible | VK_MEMORY_PROPERTY_DEVICE_LOCAL_BIT,
                             VK_MEMORY_PROPERTY_HOST_CACHED_BIT);
                if (k == ~0u)
                    k = findType(req.memoryTypeBits, visible | VK_MEMORY_PROPERTY_DEVICE_LOCAL_BIT, 0);
                if (k == ~0u)
                    inMode = SOLO_INPUT_WC;
            }
            if (inMode == SOLO_INPUT_WC) {
                k = findType(req.memoryTypeBits, visible,
                             VK_MEMORY_PROPERTY_HOST_CACHED_BIT | (uma ? 0u : U(VK_MEMORY_PROPERTY_DEVICE_LOCAL_BIT)));
                if (k == ~0u)
                    k = findType(req.memoryTypeBits, visible, VK_MEMORY_PROPERTY_HOST_CACHED_BIT);
                if (k == ~0u)
                    k = findType(req.memoryTypeBits, visible, 0);
            }
            need(k != ~0u, "no suitable input memory type");
            VkMemoryAllocateInfo ai{};
            ai.sType = VK_STRUCTURE_TYPE_MEMORY_ALLOCATE_INFO;
            ai.allocationSize = req.size;
            ai.memoryTypeIndex = k;
            if (vkAllocateMemory(dev, &ai, nullptr, &memIn) != VK_SUCCESS) {
                need(inMode == SOLO_INPUT_REBAR, "input memory allocation failed");
                inMode = SOLO_INPUT_WC;
                k = findType(req.memoryTypeBits, visible,
                             VK_MEMORY_PROPERTY_HOST_CACHED_BIT | VK_MEMORY_PROPERTY_DEVICE_LOCAL_BIT);
                need(k != ~0u, "no suitable fallback input memory type");
                ai.memoryTypeIndex = k;
                checkVk(vkAllocateMemory(dev, &ai, nullptr, &memIn));
            }
            checkVk(vkBindBufferMemory(dev, bufIn, memIn, 0));
            checkVk(vkMapMemory(dev, memIn, 0, VK_WHOLE_SIZE, 0, reinterpret_cast<void **>(&inHost)));
            inBound = (inMode == SOLO_INPUT_REBAR);
            if (inBound)
                infos[2] = {bufIn, 0, fmt.inputMiB() << 20};
        }
        inputMode = directInput ? "direct"
                    : inMode == SOLO_INPUT_CACHED ? "cached"
                    : inMode == SOLO_INPUT_WC ? "wc"
                    : "rebar";

        auto tbl = readWords(assetDir / (fmt.extended() ? "av1_tables_v2_ext.bin" : v2 ? "av1_tables_v2.bin" : "av1_tables.bin"));
        need(tbl.size() < SRC, "AV1 table overflow");
        std::copy(tbl.begin(), tbl.end(), host);
        if (inHost)
            std::copy(tbl.begin(), tbl.end(), inHost);

        VkDescriptorSetLayoutCreateInfo li{};
        li.sType = VK_STRUCTURE_TYPE_DESCRIPTOR_SET_LAYOUT_CREATE_INFO;
        li.bindingCount = 3;
        li.pBindings = binding;
        checkVk(vkCreateDescriptorSetLayout(dev, &li, nullptr, &dl));
        VkDescriptorPoolSize ps{VK_DESCRIPTOR_TYPE_STORAGE_BUFFER, 3};
        VkDescriptorPoolCreateInfo pi{};
        pi.sType = VK_STRUCTURE_TYPE_DESCRIPTOR_POOL_CREATE_INFO;
        pi.maxSets = 1;
        pi.poolSizeCount = 1;
        pi.pPoolSizes = &ps;
        checkVk(vkCreateDescriptorPool(dev, &pi, nullptr, &dp));
        VkDescriptorSetAllocateInfo dai{};
        dai.sType = VK_STRUCTURE_TYPE_DESCRIPTOR_SET_ALLOCATE_INFO;
        dai.descriptorPool = dp;
        dai.descriptorSetCount = 1;
        dai.pSetLayouts = &dl;
        checkVk(vkAllocateDescriptorSets(dev, &dai, &ds));
        if (directInput)
            infos[2] = {buf[0], 0, fmt.inputMiB() << 20};
        VkWriteDescriptorSet wr{};
        wr.sType = VK_STRUCTURE_TYPE_WRITE_DESCRIPTOR_SET;
        wr.dstSet = ds;
        wr.descriptorCount = 3;
        wr.descriptorType = VK_DESCRIPTOR_TYPE_STORAGE_BUFFER;
        wr.pBufferInfo = infos;
        vkUpdateDescriptorSets(dev, 1, &wr, 0, nullptr);

        VkPushConstantRange range{VK_SHADER_STAGE_COMPUTE_BIT, 0, 52};
        VkPipelineLayoutCreateInfo lo{};
        lo.sType = VK_STRUCTURE_TYPE_PIPELINE_LAYOUT_CREATE_INFO;
        lo.setLayoutCount = 1;
        lo.pSetLayouts = &dl;
        lo.pushConstantRangeCount = 1;
        lo.pPushConstantRanges = &range;
        checkVk(vkCreatePipelineLayout(dev, &lo, nullptr, &pl));

        auto shader = readWords(assetDir / (fmt.extended() ? "solo_v2_ext.spv" : useDot ? "solo_v2_dp4a.spv" : v2 ? "solo_v2.spv" : "solo.spv"));
        openCache(props, shader);
        VkShaderModuleCreateInfo mi{};
        mi.sType = VK_STRUCTURE_TYPE_SHADER_MODULE_CREATE_INFO;
        mi.codeSize = shader.size() * 4;
        mi.pCode = shader.data();
        checkVk(vkCreateShaderModule(dev, &mi, nullptr, &module));

        VkComputePipelineCreateInfo cp{};
        cp.sType = VK_STRUCTURE_TYPE_COMPUTE_PIPELINE_CREATE_INFO;
        cp.layout = pl;
        cp.stage.sType = VK_STRUCTURE_TYPE_PIPELINE_SHADER_STAGE_CREATE_INFO;
        cp.stage.stage = VK_SHADER_STAGE_COMPUTE_BIT;
        cp.stage.module = module;
        cp.stage.pName = "main";
        VkSpecializationMapEntry fields[] = {
            {0, 0, sizeof(U)},       {1, sizeof(U), sizeof(U)},     {2, 2 * sizeof(U), sizeof(U)},
            {3, 3 * sizeof(U), sizeof(U)}, {4, 4 * sizeof(U), sizeof(U)}, {5, 5 * sizeof(U), sizeof(U)},
            {6, 6 * sizeof(U), sizeof(U)}, {7, 7 * sizeof(U), sizeof(U)}, {8, 8 * sizeof(U), sizeof(U)},
            {9, 9 * sizeof(U), sizeof(U)}, {10, 10 * sizeof(U), sizeof(U)}, {11, 11 * sizeof(U), sizeof(U)}
        };
        U bankWords = v2 ? tbl.back() : 0u;
        need(!v2 || (bankWords > 0 && bankWords <= 2048u), "invalid CDF table size");
        U cacheLanes = v2 ? (lanes * bankWords * 4u + 2048u <= props.limits.maxComputeSharedMemorySize ? lanes : 0u)
                          : U(lanes == 1u);
        U values[] = {
            0u, flags & 512u, cacheLanes, 64u, flags & 65536u, flags & 8388608u,
            (flags & (1u << 27)) ? 2u : U(bool(flags & 16777216u)), (flags >> 25) & 7u, rangeCoop, flags, flagsHigh, fmt.spec()
        };
        VkSpecializationInfo spec{fmt.extended() ? 12u : v2 ? 11u : 3u, fields,
                                  fmt.extended() ? sizeof(values) : (v2 ? 11u : 3u) * sizeof(U), values};
        cp.stage.pSpecializationInfo = &spec;
        for (U i = 0; i < (v2 ? 23u : 10u); i++) {
            if (i >= 10 && i <= 12 && !(flags & 2048u))
                continue;
            if ((i == 20 || i == 22) && !(flagsHigh & 1u))
                continue;
            if (i == 21 && !(flags & 4194304u))
                continue;
            if (i == 15 && !(flags & 393216u))
                continue;
            if ((i == 16 || i == 18) && !(flags & 262144u))
                continue;
            if ((i == 17 || i == 19) && !(flags & 131072u))
                continue;
            values[0] = i;
            values[3] = i == 3 ? (rangeCoop ? rangeRoles * rangeCoop : std::max(32u, lanes))
                        : i == 12 ? (subgroupSize >= 64u ? 64u : 32u) : 64u;
            checkVk(vkCreateComputePipelines(dev, cache, 1, &cp, nullptr, &pipes[i]));
        }
        saveCache();

        VkCommandPoolCreateInfo poolInfo{};
        poolInfo.sType = VK_STRUCTURE_TYPE_COMMAND_POOL_CREATE_INFO;
        poolInfo.flags = VK_COMMAND_POOL_CREATE_RESET_COMMAND_BUFFER_BIT;
        poolInfo.queueFamilyIndex = family;
        checkVk(vkCreateCommandPool(dev, &poolInfo, nullptr, &pool));
        VkCommandBufferAllocateInfo ca{};
        ca.sType = VK_STRUCTURE_TYPE_COMMAND_BUFFER_ALLOCATE_INFO;
        ca.commandPool = pool;
        ca.commandBufferCount = 1;
        checkVk(vkAllocateCommandBuffers(dev, &ca, &cmd));
        VkFenceCreateInfo fi{};
        fi.sType = VK_STRUCTURE_TYPE_FENCE_CREATE_INFO;
        checkVk(vkCreateFence(dev, &fi, nullptr, &fence));

        VkCommandBufferBeginInfo begin{};
        begin.sType = VK_STRUCTURE_TYPE_COMMAND_BUFFER_BEGIN_INFO;
        checkVk(vkBeginCommandBuffer(cmd, &begin));
        VkBufferCopy upload{0, 0, tbl.size() * 4};
        if (!directInput && !inBound)
            vkCmdCopyBuffer(cmd, buf[0], buf[2], 1, &upload);
        VkMemoryBarrier barrier{};
        barrier.sType = VK_STRUCTURE_TYPE_MEMORY_BARRIER;
        barrier.srcAccessMask = VK_ACCESS_TRANSFER_WRITE_BIT;
        barrier.dstAccessMask = VK_ACCESS_SHADER_READ_BIT;
        vkCmdPipelineBarrier(cmd, VK_PIPELINE_STAGE_TRANSFER_BIT, VK_PIPELINE_STAGE_COMPUTE_SHADER_BIT,
                             0, 1, &barrier, 0, nullptr, 0, nullptr);
        submit();

        // Run warmup (at least 1 zero keyframe) so sequence header OBU is immediately available
        // for OBS/FFmpeg extradata. Real frame 0 resets all rate control and reference buffers.
        const size_t frameBytes = fmt.bytes(width, height);
        std::memset(inputBytes(), 0, frameBytes);
        U probeCount = cfg.warmup ? cfg.warmup : 1u;
        for (U i = 0; i < probeCount; i++) {
            U bytes = encodeCurrent(i);
            if (i == 0) {
                const uint8_t *obu = reinterpret_cast<const uint8_t *>(host + OBU + 4);
                need(extractSequenceHeader(obu, bytes, seqHeader) && !seqHeader.empty(),
                     "failed to extract AV1 sequence header");
            }
        }
        frameIdx = 0;
    }

    U encodeCurrent(U frame) {
        const bool v2 = (flags & 1024u) != 0;
        const U w = width;
        const U h = (height + 7u) & ~7u;
        fmt.pad(inputBytes(), w, height);
        const U cols = w / 64u;
        const U rows = (h + 63u) / 64u;
        const U blocks = cols * rows;
        U tc = 0, tr = 0;
        tileGrid(cols, rows, h, (flags & (1u << 28)) != 0, tc, tr);
        const U tw = (cols + tc - 1u) / tc;
        const U th = (rows + tr - 1u) / tr;
        const U count = v2 ? tc * tr : blocks;
        need(cols / tc < 256u && rows / tr < 256u, "frame too large for tile grid");
        constexpr U ctrlV2 = 34816u * 64u;
        const bool wide = (flags & 131072u) != 0;
        const bool split = (flags & 262144u) && (frame % gop != 0);
        const U jobs = w / 16u * (h / 16u) + w / 8u * ((h / 8u) % 2u);
        const U syntaxJobs = split ? w / 8u * (h / 8u) : jobs;

        checkVk(vkResetCommandBuffer(cmd, 0));
        VkCommandBufferBeginInfo bi{};
        bi.sType = VK_STRUCTURE_TYPE_COMMAND_BUFFER_BEGIN_INFO;
        checkVk(vkBeginCommandBuffer(cmd, &bi));
        vkCmdBindDescriptorSets(cmd, VK_PIPELINE_BIND_POINT_COMPUTE, pl, 0, 1, &ds, 0, nullptr);
        VkBufferCopy upload{4 * fmt.source(), 4 * fmt.source(), fmt.bytes(w, h)};
        if (!directInput && !inBound)
            vkCmdCopyBuffer(cmd, inHost ? bufIn : buf[0], buf[2], 1, &upload);

        for (U stage = 0; stage < 10; stage++) {
            constexpr U order[] = {7, 6, 8, 9, 0, 1, 2, 3, 4, 5};
            U i = order[stage];
            VkMemoryBarrier b{};
            b.sType = VK_STRUCTURE_TYPE_MEMORY_BARRIER;
            const bool intraP = v2 && (flags & 4096u) && (frame % gop != 0) && i == 0;
            const bool indirect = intraP || (!v2 && (i == 8 || (i == 9 && (flags & 256u))) && (flags & 32u));
            b.srcAccessMask = VK_ACCESS_SHADER_WRITE_BIT | (stage ? 0u : U(VK_ACCESS_TRANSFER_WRITE_BIT));
            b.dstAccessMask = VK_ACCESS_SHADER_READ_BIT | VK_ACCESS_SHADER_WRITE_BIT |
                              (indirect ? U(VK_ACCESS_INDIRECT_COMMAND_READ_BIT) : 0u);
            vkCmdPipelineBarrier(cmd,
                VK_PIPELINE_STAGE_COMPUTE_SHADER_BIT | (stage ? 0u : U(VK_PIPELINE_STAGE_TRANSFER_BIT)),
                VK_PIPELINE_STAGE_COMPUTE_SHADER_BIT | (indirect ? U(VK_PIPELINE_STAGE_DRAW_INDIRECT_BIT) : 0u),
                0, 1, &b, 0, nullptr, 0, nullptr);
            vkCmdBindPipeline(cmd, VK_PIPELINE_BIND_POINT_COMPUTE, pipes[i]);
            U args[] = {
                w, h, frame, count, i, qindex, 64u | ((h - height) << 8), 0u, gop,
                v2 ? (lanes | (tc << 8) | (tr << 16)) : lanes,
                v2 ? (zone | ((cols / tc) << 8) | ((rows / tr) << 16)) : zone,
                flags, effKbps
            };
            if ((flags & 16777216u) && !(flags >> 25))
                args[11] |= txRatio << 25;
            if (!v2)
                vkCmdPushConstants(cmd, pl, VK_SHADER_STAGE_COMPUTE_BIT, 0, sizeof(args), args);
            if (v2) {
                bool key = (frame % gop == 0);
                U diagonals = (h % 16u ? 8u : 4u) * tw + th * 4u - 1u;
                // Phase 11 codes the intra blocks of a tile in one group.
                const bool tileIntra = i == 0 && !key && (flagsHigh & 1u);
                U passes = tileIntra ? 2u : (i == 0 && key) ? diagonals : intraP ? 1u + diagonals : i == 1 ? 2u : 1u;
                for (U pass = 0; pass < passes; pass++) {
                    if (pass) {
                        b.dstAccessMask = VK_ACCESS_SHADER_READ_BIT | VK_ACCESS_SHADER_WRITE_BIT;
                        vkCmdPipelineBarrier(cmd, VK_PIPELINE_STAGE_COMPUTE_SHADER_BIT,
                                             VK_PIPELINE_STAGE_COMPUTE_SHADER_BIT,
                                             0, 1, &b, 0, nullptr, 0, nullptr);
                    }
                    args[4] = pass;
                    vkCmdPushConstants(cmd, pl, VK_SHADER_STAGE_COMPUTE_BIT, 0, sizeof(args), args);
                    U groups[] = {
                        key ? count * th * 4u : jobs,
                        pass ? (syntaxJobs + 63u) / 64u : blocks,
                        (syntaxJobs + 63u) / 64u,
                        (count + lanes - 1u) / lanes,
                        1u,
                        count,
                        key ? ((flags & (32768u | (1u << 26))) ? blocks : 1u) : w / 32u * ((h + 31u) / 32u),
                        key ? 1u : (w * h / 32u + 63u) / 64u,
                        jobs,
                        1u
                    };
                    if (i == 0 && !pass && (wide || (flags & 262144u))) {
                        auto publish = [&]() {
                            b.dstAccessMask = VK_ACCESS_SHADER_READ_BIT | VK_ACCESS_SHADER_WRITE_BIT |
                                              VK_ACCESS_INDIRECT_COMMAND_READ_BIT;
                            vkCmdPipelineBarrier(cmd, VK_PIPELINE_STAGE_COMPUTE_SHADER_BIT,
                                                 VK_PIPELINE_STAGE_COMPUTE_SHADER_BIT | VK_PIPELINE_STAGE_DRAW_INDIRECT_BIT,
                                                 0, 1, &b, 0, nullptr, 0, nullptr);
                        };
                        if (!key && (flagsHigh & 1u) && h >= 16u) {
                            // Motion field: each colour of the checkerboard twice, up to 720
                            // rows once, then the filter and intra decision. See solo_v2_motion.glsl.
                            vkCmdBindPipeline(cmd, VK_PIPELINE_BIND_POINT_COMPUTE, pipes[20]);
                            for (const U step : {4u, 6u, 0u, 2u, 1u}) {
                                if (h <= 720u && (step & 5u) == 0u) {
                                    continue;
                                }
                                args[4] = step;
                                vkCmdPushConstants(cmd, pl, VK_SHADER_STAGE_COMPUTE_BIT, 0, sizeof(args), args);
                                vkCmdDispatch(cmd, step == 1u ? w / 16u * (h / 16u) : (w / 32u * (h / 16u) + 1u) / 2u, 1, 1);
                                publish();
                            }
                            args[4] = 0u;
                            vkCmdPushConstants(cmd, pl, VK_SHADER_STAGE_COMPUTE_BIT, 0, sizeof(args), args);
                        }
                        vkCmdBindPipeline(cmd, VK_PIPELINE_BIND_POINT_COMPUTE, pipes[15]);
                        vkCmdDispatch(cmd, w / 32u * ((h + 31u) / 32u), 1, 1);
                        publish();
                        if (split) {
                            vkCmdBindPipeline(cmd, VK_PIPELINE_BIND_POINT_COMPUTE, pipes[16]);
                            vkCmdDispatchIndirect(cmd, buf[1], 4 * (ctrlV2 + 24u));
                            publish();
                            vkCmdBindPipeline(cmd, VK_PIPELINE_BIND_POINT_COMPUTE, pipes[18]);
                            vkCmdDispatchIndirect(cmd, buf[1], 4 * (ctrlV2 + 27u));
                        }
                        if (!key && wide) {
                            vkCmdBindPipeline(cmd, VK_PIPELINE_BIND_POINT_COMPUTE, pipes[17]);
                            vkCmdDispatchIndirect(cmd, buf[1], 4 * (ctrlV2 + 30u));
                        }
                        vkCmdBindPipeline(cmd, VK_PIPELINE_BIND_POINT_COMPUTE, pipes[0]);
                    }
                    if (i == 0 && key && wide && pass) {
                        vkCmdBindPipeline(cmd, VK_PIPELINE_BIND_POINT_COMPUTE, pipes[19]);
                        vkCmdDispatchIndirect(cmd, buf[1], 4 * (ctrlV2 + 30u));
                        vkCmdBindPipeline(cmd, VK_PIPELINE_BIND_POINT_COMPUTE, pipes[0]);
                    }
                    if (i == 0 && !key && !pass) {
                        if (h >= 16u) {
                            vkCmdBindPipeline(cmd, VK_PIPELINE_BIND_POINT_COMPUTE, pipes[13]);
                            vkCmdDispatch(cmd, w / 16u * (h / 16u), 1, 1);
                        }
                        if (h % 16u) {
                            vkCmdBindPipeline(cmd, VK_PIPELINE_BIND_POINT_COMPUTE, pipes[14]);
                            vkCmdDispatch(cmd, w / 8u, 1, 1);
                        }
                        vkCmdBindPipeline(cmd, VK_PIPELINE_BIND_POINT_COMPUTE, pipes[0]);
                    } else if (tileIntra) {
                        vkCmdBindPipeline(cmd, VK_PIPELINE_BIND_POINT_COMPUTE, pipes[22]);
                        vkCmdDispatch(cmd, count, 1, 1);
                    } else if (intraP && pass) {
                        constexpr U cells = 32768u;
                        constexpr U plane = 1920u * 1088u * 3u / 8u;
                        constexpr U meta = 34816u * 64u + 256u + 2u * plane + 2u * 1920u * 1088u / 4u +
                                           2u * 1920u * 1088u / 16u + 2048u;
                        constexpr U commands = meta + cells * (6u + 96u + 752u) + 8u * 8704u + cells + 4096u + 48u * 768u;
                        vkCmdDispatchIndirect(cmd, buf[1], 4 * (commands + fmt.commandOffset() + 3u * (pass - 1u)));
                    } else {
                        vkCmdDispatch(cmd, groups[i], 1, 1);
                    }
                }
                // Deblock next to syntax, then run CDEF alongside the serial range
                // lanes: the barrier before the range stage covers both.
                if ((i == 2u || i == 3u) && (flags & 2048u)) {
                    for (U filter = i == 2u ? 10 : 12; filter <= (i == 2u ? 11u : 12u); filter++) {
                        if (filter == 11 && (flagsHigh & 1u)) {
                            // Phase 11: blocks with many coefficients take a group each.
                            args[4] = 1u;
                            b.dstAccessMask |= VK_ACCESS_INDIRECT_COMMAND_READ_BIT;
                            vkCmdPipelineBarrier(cmd, VK_PIPELINE_STAGE_COMPUTE_SHADER_BIT,
                                                 VK_PIPELINE_STAGE_COMPUTE_SHADER_BIT | VK_PIPELINE_STAGE_DRAW_INDIRECT_BIT,
                                                 0, 1, &b, 0, nullptr, 0, nullptr);
                            b.dstAccessMask &= ~VK_ACCESS_INDIRECT_COMMAND_READ_BIT;
                            vkCmdPushConstants(cmd, pl, VK_SHADER_STAGE_COMPUTE_BIT, 0, sizeof(args), args);
                            vkCmdBindPipeline(cmd, VK_PIPELINE_BIND_POINT_COMPUTE, pipes[2]);
                            vkCmdDispatchIndirect(cmd, buf[1], 4 * (ctrlV2 + 52u));
                            args[4] = 0u;
                            vkCmdPushConstants(cmd, pl, VK_SHADER_STAGE_COMPUTE_BIT, 0, sizeof(args), args);
                        } else if (filter == 11) {
                            vkCmdPipelineBarrier(cmd, VK_PIPELINE_STAGE_COMPUTE_SHADER_BIT,
                                                 VK_PIPELINE_STAGE_COMPUTE_SHADER_BIT,
                                                 0, 1, &b, 0, nullptr, 0, nullptr);
                        }
                        vkCmdBindPipeline(cmd, VK_PIPELINE_BIND_POINT_COMPUTE, pipes[filter]);
                        if (filter == 12)
                            vkCmdDispatch(cmd, w / 8u * (h / 8u), 1, 1);
                        else if (filter == 10)
                            vkCmdDispatch(cmd, w / 16u + 1u, (h + 63u) / 64u + 1u, 3);
                        else
                            vkCmdDispatch(cmd, h / 16u + 1u, w / 64u, 3);
                        if (split && filter != 12) {
                            b.dstAccessMask |= VK_ACCESS_INDIRECT_COMMAND_READ_BIT;
                            vkCmdPipelineBarrier(cmd, VK_PIPELINE_STAGE_COMPUTE_SHADER_BIT,
                                                 VK_PIPELINE_STAGE_COMPUTE_SHADER_BIT | VK_PIPELINE_STAGE_DRAW_INDIRECT_BIT,
                                                 0, 1, &b, 0, nullptr, 0, nullptr);
                            b.dstAccessMask &= ~VK_ACCESS_INDIRECT_COMMAND_READ_BIT;
                            args[4] = 100u;
                            vkCmdPushConstants(cmd, pl, VK_SHADER_STAGE_COMPUTE_BIT, 0, sizeof(args), args);
                            vkCmdDispatchIndirect(cmd, buf[1], 4 * (ctrlV2 + 27u));
                            args[4] = 0u;
                            vkCmdPushConstants(cmd, pl, VK_SHADER_STAGE_COMPUTE_BIT, 0, sizeof(args), args);
                        }
                    }
                }
            } else if (indirect) {
                vkCmdDispatchIndirect(cmd, buf[1], 4 * CTRL);
            } else {
                vkCmdDispatch(cmd, i == 7 ? 1u : i == 0 ? count * 64u : i == 1 ? count * 8u
                                 : i == 3 ? (count + lanes - 1u) / lanes : i == 4 ? 1u : count, 1, 1);
            }
        }

        VkMemoryBarrier b{};
        b.sType = VK_STRUCTURE_TYPE_MEMORY_BARRIER;
        b.srcAccessMask = VK_ACCESS_SHADER_WRITE_BIT;
        b.dstAccessMask = VK_ACCESS_HOST_READ_BIT;
        vkCmdPipelineBarrier(cmd, VK_PIPELINE_STAGE_COMPUTE_SHADER_BIT, VK_PIPELINE_STAGE_HOST_BIT,
                             0, 1, &b, 0, nullptr, 0, nullptr);
        submit();

        need(host[OBU + 1] == 0 && host[OBU + 2] == frame && host[OBU + 3] == count &&
             host[OBU] > 0 && host[OBU] < (RECON - OBU - 4u) * 4u,
             "GPU encoder status error");
        need(host[STAT + 1] <= (((flags >> 19) & 15u) ? w / 16u * (h / 16u)
                                : (flags & 262144u) ? w / 32u * ((h + 31u) / 32u) : count) &&
             host[STAT + 1] == host[STAT + 3],
             "GPU queue mismatch");
        if ((flags >> 19) & 15u)
            need(host[STAT + 13] == host[STAT + 14] && host[STAT + 13] <= jobs, "GPU refine count mismatch");
        return host[OBU];
    }

    int finishFrame(int forceKey, SoloPacket *out, char *errBuf, size_t errCap) {
        try {
            need(out != nullptr, "null output packet");
            if (forceKey && (frameIdx % gop != 0))
                frameIdx = 0;
            const U cur = frameIdx;
            const U bytes = encodeCurrent(cur);
            out->data = reinterpret_cast<const uint8_t *>(host + OBU + 4);
            out->size = bytes;
            out->is_keyframe = (cur % gop == 0) ? 1 : 0;
            out->frame_index = cur;
            frameIdx = cur + 1u;
            return 0;
        } catch (const std::exception &e) {
            writeErr(errBuf, errCap, e.what());
            return -1;
        }
    }
};

extern "C" {

void solo_config_default(SoloConfig *cfg) {
    if (!cfg)
        return;
    std::memset(cfg, 0, sizeof(*cfg));
    cfg->device_index = 0;
    cfg->width = 1920;
    cfg->height = 1080;
    cfg->fps_num = 60;
    cfg->fps_den = 1;
    cfg->kbps = 8000;
    cfg->qindex = 160;
    cfg->gop = 120;
    cfg->deadzone = 48;
    cfg->flags = SOLO_FLAGS_QUALITY;
    cfg->warmup = 0;
    cfg->queue_mode = SOLO_QUEUE_AUTO;
    cfg->input_mode = SOLO_INPUT_AUTO;
    cfg->range_coop = SOLO_RANGE_COOP_AUTO;
    cfg->lanes = 0;
    cfg->asset_dir = nullptr;
    cfg->bit_depth = cfg->chroma_format = 0;
}

uint64_t solo_preset_flags(const char *name) {
    if (!name || !*name)
        return 0;
    std::string s;
    for (const char *p = name; *p; p++)
        s.push_back(static_cast<char>(std::tolower(static_cast<unsigned char>(*p))));
    if (s == "13" || s == "phase13")
        return SOLO_FLAGS_PHASE13;
    if (s == "11" || s == "phase11")
        return SOLO_FLAGS_PHASE11;
    if (s == "quality" || s == "hq")
        return SOLO_FLAGS_QUALITY;
    if (s == "10" || s == "phase10")
        return SOLO_FLAGS_PHASE10;
    if (s == "9" || s == "phase9")
        return SOLO_FLAGS_PHASE9;
    if (s == "8b" || s == "phase8b")
        return SOLO_FLAGS_PHASE8B;
    if (s == "balanced" || s == "8a" || s == "phase8a" || s == "igpu")
        return SOLO_FLAGS_BALANCED;
    if (s == "fast" || s == "7b" || s == "phase7b")
        return SOLO_FLAGS_FAST;
    if (s == "rule" || s == "rule_v2" || s == "5" || s == "phase5")
        return SOLO_FLAGS_RULE_V2;
    return 0;
}

uint32_t solo_effective_kbps(uint32_t kbps, uint32_t fps_num, uint32_t fps_den) {
    if (kbps == 0)
        return 0;
    if (fps_num == 0 || fps_den == 0)
        return kbps > 100000u ? 100000u : kbps;
    if (fps_num == 60u * fps_den)
        return kbps > 100000u ? 100000u : kbps;
    double scaled = double(kbps) * (60.0 * double(fps_den) / double(fps_num));
    if (scaled < 1.0)
        return 1u;
    if (scaled > 100000.0)
        return 100000u;
    return static_cast<uint32_t>(scaled + 0.5);
}

uint32_t solo_list_devices(SoloDeviceInfo *out, uint32_t max_count) {
    VkApplicationInfo app{};
    app.sType = VK_STRUCTURE_TYPE_APPLICATION_INFO;
    app.pApplicationName = "AnyGPU Solo AV1 Probe";
    app.apiVersion = VK_API_VERSION_1_1;
    VkInstanceCreateInfo ci{};
    ci.sType = VK_STRUCTURE_TYPE_INSTANCE_CREATE_INFO;
    ci.pApplicationInfo = &app;
    VkInstance inst{};
    if (vkCreateInstance(&ci, nullptr, &inst) != VK_SUCCESS)
        return 0;
    U count = 0;
    if (vkEnumeratePhysicalDevices(inst, &count, nullptr) != VK_SUCCESS || !count) {
        vkDestroyInstance(inst, nullptr);
        return 0;
    }
    std::vector<VkPhysicalDevice> gpus(count);
    if (vkEnumeratePhysicalDevices(inst, &count, gpus.data()) != VK_SUCCESS) {
        vkDestroyInstance(inst, nullptr);
        return 0;
    }
    if (out && max_count > 0) {
        U n = std::min(count, max_count);
        for (U i = 0; i < n; i++) {
            VkPhysicalDeviceProperties p{};
            vkGetPhysicalDeviceProperties(gpus[i], &p);
            out[i].index = i;
            out[i].vendor_id = p.vendorID;
            out[i].device_id = p.deviceID;
            out[i].device_type = static_cast<uint32_t>(p.deviceType);
            std::snprintf(out[i].name, sizeof(out[i].name), "%s", p.deviceName);
        }
    }
    vkDestroyInstance(inst, nullptr);
    return count;
}

SoloEncoder *solo_create(const SoloConfig *cfg, char *err_buf, size_t err_cap) {
    if (!cfg) {
        writeErr(err_buf, err_cap, "null config");
        return nullptr;
    }
    try {
        auto *enc = new SoloEncoder();
        try {
            enc->init(*cfg);
            return enc;
        } catch (...) {
            delete enc;
            throw;
        }
    } catch (const std::exception &e) {
        writeErr(err_buf, err_cap, e.what());
        return nullptr;
    }
}

void solo_destroy(SoloEncoder *enc) {
    delete enc;
}

int solo_get_sequence_header(const SoloEncoder *enc, const uint8_t **data, size_t *size) {
    if (!enc || !data || !size || enc->seqHeader.empty())
        return 0;
    *data = enc->seqHeader.data();
    *size = enc->seqHeader.size();
    return 1;
}

void solo_get_device_name(const SoloEncoder *enc, char *buf, size_t cap) {
    if (!buf || !cap)
        return;
    std::snprintf(buf, cap, "%s", enc ? enc->deviceName : "");
}

const char *solo_get_input_mode(const SoloEncoder *enc) {
    return enc ? enc->inputMode : "";
}

const char *solo_get_acceleration(const SoloEncoder *enc) {
    return enc ? enc->accelText : "";
}

int solo_set_bitrate(SoloEncoder *enc, uint32_t kbps) {
    if (!enc)
        return -1;
    uint32_t eff = solo_effective_kbps(kbps, enc->fpsNum, enc->fpsDen);
    if (eff > 100000u)
        return -1;
    enc->userKbps = kbps;
    enc->effKbps = eff;
    return 0;
}

int solo_encode_planar(SoloEncoder *enc,
                     const uint8_t *y, int y_stride,
                     const uint8_t *u, int u_stride,
                     const uint8_t *v, int v_stride,
                     int force_key,
                     SoloPacket *out,
                     char *err_buf, size_t err_cap) {
    if (!enc || !y || !u || !v) {
        writeErr(err_buf, err_cap, "null argument");
        return -1;
    }
    const U w = enc->width * (enc->fmt.depth == 10 ? 2u : 1u);
    const U h = enc->height;
    const U cw = enc->fmt.chroma == 444 ? w : w / 2u;
    const U ch = enc->fmt.chroma == 420 ? h / 2u : h;
    if (y_stride < int(w) || u_stride < int(cw) || v_stride < int(cw)) {
        writeErr(err_buf, err_cap, "invalid planar plane stride");
        return -1;
    }
    uint8_t *dstY = enc->inputBytes();
    uint8_t *dstU = dstY + size_t(w) * h;
    uint8_t *dstV = dstU + size_t(cw) * ch;

    if (y_stride == int(w)) {
        std::memcpy(dstY, y, size_t(w) * h);
    } else {
        for (U row = 0; row < h; row++)
            std::memcpy(dstY + size_t(row) * w, y + size_t(row) * y_stride, w);
    }
    if (u_stride == int(cw)) {
        std::memcpy(dstU, u, size_t(cw) * ch);
    } else {
        for (U row = 0; row < ch; row++)
            std::memcpy(dstU + size_t(row) * cw, u + size_t(row) * u_stride, cw);
    }
    if (v_stride == int(cw)) {
        std::memcpy(dstV, v, size_t(cw) * ch);
    } else {
        for (U row = 0; row < ch; row++)
            std::memcpy(dstV + size_t(row) * cw, v + size_t(row) * v_stride, cw);
    }
    return enc->finishFrame(force_key, out, err_buf, err_cap);
}

int solo_encode_i420(SoloEncoder *enc,
                     const uint8_t *y, int y_stride,
                     const uint8_t *u, int u_stride,
                     const uint8_t *v, int v_stride,
                     int force_key,
                     SoloPacket *out,
                     char *err_buf, size_t err_cap) {
    if (enc && enc->fmt.extended()) {
        writeErr(err_buf, err_cap, "I420 requires 8-bit 4:2:0");
        return -1;
    }
    return solo_encode_planar(enc, y, y_stride, u, u_stride, v, v_stride, force_key, out, err_buf, err_cap);
}

int solo_encode_p010(SoloEncoder *enc,
                     const uint8_t *y, int y_stride,
                     const uint8_t *uv, int uv_stride,
                     int force_key,
                     SoloPacket *out,
                     char *err_buf, size_t err_cap) {
    if (!enc || !y || !uv || enc->fmt.depth != 10 || enc->fmt.chroma != 420 ||
        y_stride < int(enc->width * 2) || uv_stride < int(enc->width * 2)) {
        writeErr(err_buf, err_cap, "P010 requires 10-bit 4:2:0 and valid byte strides");
        return -1;
    }
    const U w = enc->width, h = enc->height;
    uint8_t *dst = enc->inputBytes();
    auto store = [](uint8_t *to, const uint8_t *from) {
        uint16_t v;
        std::memcpy(&v, from, 2);
        v >>= 6;
        std::memcpy(to, &v, 2);
    };
    for (U row = 0; row < h; ++row)
        for (U x = 0; x < w; ++x)
            store(dst + 2 * (row * w + x), y + size_t(row) * y_stride + 2 * x);
    dst += 2 * w * h;
    for (U row = 0; row < h / 2; ++row)
        for (U x = 0; x < w / 2; ++x) {
            const uint8_t *pair = uv + size_t(row) * uv_stride + 4 * x;
            uint8_t *u = dst + row * w + 2 * x;
            store(u, pair);
            store(u + w * h / 2, pair + 2);
        }
    return enc->finishFrame(force_key, out, err_buf, err_cap);
}

int solo_encode_nv12(SoloEncoder *enc,
                     const uint8_t *y, int y_stride,
                     const uint8_t *uv, int uv_stride,
                     int force_key,
                     SoloPacket *out,
                     char *err_buf, size_t err_cap) {
    if (!enc || !y || !uv) {
        writeErr(err_buf, err_cap, "null argument");
        return -1;
    }
    if (enc->fmt.extended()) {
        writeErr(err_buf, err_cap, "input requires an 8-bit 4:2:0 encoder");
        return -1;
    }
    const U w = enc->width;
    const U h = enc->height;
    const U cw = w / 2u;
    const U ch = h / 2u;
    if (y_stride < int(w) || uv_stride < int(w)) {
        writeErr(err_buf, err_cap, "invalid NV12 plane stride");
        return -1;
    }
    uint8_t *dstY = enc->inputBytes();
    uint8_t *dstU = dstY + size_t(w) * h;
    uint8_t *dstV = dstU + size_t(cw) * ch;

    if (y_stride == int(w)) {
        std::memcpy(dstY, y, size_t(w) * h);
    } else {
        for (U row = 0; row < h; row++)
            std::memcpy(dstY + size_t(row) * w, y + size_t(row) * y_stride, w);
    }
    for (U row = 0; row < ch; row++) {
        const uint8_t *src = uv + size_t(row) * uv_stride;
        uint8_t *du = dstU + size_t(row) * cw;
        uint8_t *dv = dstV + size_t(row) * cw;
        for (U x = 0; x < cw; x++) {
            du[x] = src[2u * x];
            dv[x] = src[2u * x + 1u];
        }
    }
    return enc->finishFrame(force_key, out, err_buf, err_cap);
}

int solo_encode_yuy2(SoloEncoder *enc,
                     const uint8_t *yuy2, int stride,
                     int force_key,
                     SoloPacket *out,
                     char *err_buf, size_t err_cap) {
    if (!enc || !yuy2) {
        writeErr(err_buf, err_cap, "null argument");
        return -1;
    }
    if (enc->fmt.extended()) {
        writeErr(err_buf, err_cap, "input requires an 8-bit 4:2:0 encoder");
        return -1;
    }
    const U w = enc->width;
    const U h = enc->height;
    const U cw = w / 2u;
    const U ch = h / 2u;
    if (stride < int(w * 2u)) {
        writeErr(err_buf, err_cap, "invalid YUY2 stride");
        return -1;
    }
    uint8_t *dstY = enc->inputBytes();
    uint8_t *dstU = dstY + size_t(w) * h;
    uint8_t *dstV = dstU + size_t(cw) * ch;

    for (U cy = 0; cy < ch; cy++) {
        const uint8_t *r0 = yuy2 + size_t(2u * cy) * stride;
        const uint8_t *r1 = yuy2 + size_t(2u * cy + 1u) * stride;
        uint8_t *dy0 = dstY + size_t(2u * cy) * w;
        uint8_t *dy1 = dstY + size_t(2u * cy + 1u) * w;
        uint8_t *du = dstU + size_t(cy) * cw;
        uint8_t *dv = dstV + size_t(cy) * cw;
        for (U cx = 0; cx < cw; cx++) {
            const U off = cx * 4u;
            dy0[2u * cx]      = r0[off + 0u];
            dy0[2u * cx + 1u] = r0[off + 2u];
            dy1[2u * cx]      = r1[off + 0u];
            dy1[2u * cx + 1u] = r1[off + 2u];
            du[cx] = static_cast<uint8_t>((unsigned(r0[off + 1u]) + unsigned(r1[off + 1u]) + 1u) >> 1);
            dv[cx] = static_cast<uint8_t>((unsigned(r0[off + 3u]) + unsigned(r1[off + 3u]) + 1u) >> 1);
        }
    }
    return enc->finishFrame(force_key, out, err_buf, err_cap);
}

int solo_encode_bgr24(SoloEncoder *enc,
                      const uint8_t *bgr, int stride, int bottom_up,
                      int force_key,
                      SoloPacket *out,
                      char *err_buf, size_t err_cap) {
    if (!enc || !bgr) {
        writeErr(err_buf, err_cap, "null argument");
        return -1;
    }
    if (enc->fmt.extended()) {
        writeErr(err_buf, err_cap, "input requires an 8-bit 4:2:0 encoder");
        return -1;
    }
    const U w = enc->width;
    const U h = enc->height;
    const U cw = w / 2u;
    const U ch = h / 2u;
    if (stride < int(w * 3u)) {
        writeErr(err_buf, err_cap, "invalid BGR24 stride");
        return -1;
    }
    uint8_t *dstY = enc->inputBytes();
    uint8_t *dstU = dstY + size_t(w) * h;
    uint8_t *dstV = dstU + size_t(cw) * ch;

    // BT.709 limited-range integer matrix (8-bit, scaled by 256):
    // Y  =  16 + ( 47*R + 157*G +  16*B + 128) >> 8
    // Cb = 128 + (-26*R -  87*G + 112*B + 128) >> 8
    // Cr = 128 + (112*R - 102*G -  10*B + 128) >> 8
    for (U cy = 0; cy < ch; cy++) {
        U y0 = 2u * cy;
        U y1 = y0 + 1u;
        const uint8_t *r0 = bgr + size_t(bottom_up ? (h - 1u - y0) : y0) * stride;
        const uint8_t *r1 = bgr + size_t(bottom_up ? (h - 1u - y1) : y1) * stride;
        uint8_t *dy0 = dstY + size_t(y0) * w;
        uint8_t *dy1 = dstY + size_t(y1) * w;
        uint8_t *du = dstU + size_t(cy) * cw;
        uint8_t *dv = dstV + size_t(cy) * cw;
        for (U cx = 0; cx < cw; cx++) {
            const U o0 = (2u * cx) * 3u;
            const U o1 = o0 + 3u;
            int b00 = r0[o0 + 0], g00 = r0[o0 + 1], rr00 = r0[o0 + 2];
            int b01 = r0[o1 + 0], g01 = r0[o1 + 1], rr01 = r0[o1 + 2];
            int b10 = r1[o0 + 0], g10 = r1[o0 + 1], rr10 = r1[o0 + 2];
            int b11 = r1[o1 + 0], g11 = r1[o1 + 1], rr11 = r1[o1 + 2];
            dy0[2u * cx]      = clampU8(16 + ((47 * rr00 + 157 * g00 + 16 * b00 + 128) >> 8));
            dy0[2u * cx + 1u] = clampU8(16 + ((47 * rr01 + 157 * g01 + 16 * b01 + 128) >> 8));
            dy1[2u * cx]      = clampU8(16 + ((47 * rr10 + 157 * g10 + 16 * b10 + 128) >> 8));
            dy1[2u * cx + 1u] = clampU8(16 + ((47 * rr11 + 157 * g11 + 16 * b11 + 128) >> 8));
            int rAvg = (rr00 + rr01 + rr10 + rr11 + 2) >> 2;
            int gAvg = (g00 + g01 + g10 + g11 + 2) >> 2;
            int bAvg = (b00 + b01 + b10 + b11 + 2) >> 2;
            du[cx] = clampU8(128 + ((-26 * rAvg - 87 * gAvg + 112 * bAvg + 128) >> 8));
            dv[cx] = clampU8(128 + ((112 * rAvg - 102 * gAvg - 10 * bAvg + 128) >> 8));
        }
    }
    return enc->finishFrame(force_key, out, err_buf, err_cap);
}

} // extern "C"
