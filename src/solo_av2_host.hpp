#pragma once
// Solo GPU AV2: shared Vulkan host for the standalone AV2 encoder.
// The CPU reads I420 frames, records one submission per frame and writes the
// finished Section 5 temporal units. Every coding decision, the entropy coding
// and the OBU assembly run in Vulkan compute shaders (src/solo_av2.comp).
#include <vulkan/vulkan.h>
#include <algorithm>
#include <atomic>
#include <chrono>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <fstream>
#include <stdexcept>
#include <string>
#include <thread>
#include <vector>
#ifdef _WIN32
#ifndef NOMINMAX
#define NOMINMAX
#endif
#include <windows.h>
#include <fcntl.h>
#include <io.h>
#else
#include <unistd.h>
#include <dlfcn.h>
#endif

namespace {

constexpr uint32_t SLOTS = 2;           // frames in flight
constexpr uint32_t MAX_STAMPS = 256;
constexpr uint32_t IN_TILES = 16256, IN_PICTURE = 16384, H_STREAM = 64;

enum Stage : uint32_t {
    BEGIN, INGEST, PYRAMID, COARSE, MIDDLE, INTEGER, PARTITION, SUBPEL, INTER, SKIPMERGE, INTRA,
    DEBLOCK, CDEF, MVPRED, MODES, COEFS, RANGE, HEADER, PACK, RATE, COMPACT, CC_STATS, CC_FIT, CC_APPLY, STAGES
};
const char* const STAGE_NAMES[STAGES] = {
    "begin", "ingest", "pyramid", "coarse", "middle", "integer", "partition", "subpel", "inter",
    "skipmerge", "intra", "deblock", "cdef", "mvpred", "modes", "coefs", "range", "header", "pack", "rate", "compact",
    "cc-stats", "cc-fit", "cc-apply"};
// Invocations per workgroup.
const uint32_t STAGE_LANES[STAGES] = {1, 64, 64, 64, 64, 64, 64, 64, 64, 64, 64, 64, 64, 64, 64, 64, 160, 1, 64, 1, 64, 64, 64, 64};

struct Push { uint32_t frame, inter, q, kbps, wave, gop, pos, fps; };

[[noreturn]] void fail(const std::string& what) { throw std::runtime_error(what); }
void check(VkResult r, const char* what) {
    if (r != VK_SUCCESS) fail(std::string(what) + " failed (VkResult " + std::to_string(r) + ")");
}

struct Options {
    std::string input, output, recon, trace, cache, assetDir;
    bool autoFast = false, decode = false;
    uint32_t w = 0, h = 0, frames = 0, device = 0, q = 110, kbps = 0, gop = 120, fps = 60, tools = 191;
    uint32_t tileCols = 0, tileRows = 0, keyBudgetPct = 100;
    bool scalar = false, validate = false, profile = false, lowLatency = false, quiet = false;
};

struct Buffer {
    VkBuffer buffer = VK_NULL_HANDLE;
    VkDeviceMemory memory = VK_NULL_HANDLE;
    VkDeviceSize size = 0;
    void* map = nullptr;
    bool coherent = true;
};

struct Slot {
    VkCommandBuffer cmd = VK_NULL_HANDLE;
    VkFence fence = VK_NULL_HANDLE;
    VkQueryPool stamps = VK_NULL_HANDLE;
    VkDescriptorSet set = VK_NULL_HANDLE;
    Buffer staging, input, transport, recon;
    std::vector<uint32_t> stampStage;
    std::chrono::steady_clock::time_point started;
};

uint32_t validationMessages = 0;
VKAPI_ATTR VkBool32 VKAPI_CALL onMessage(VkDebugUtilsMessageSeverityFlagBitsEXT severity,
        VkDebugUtilsMessageTypeFlagsEXT, const VkDebugUtilsMessengerCallbackDataEXT* data, void*) {
    if (severity >= VK_DEBUG_UTILS_MESSAGE_SEVERITY_WARNING_BIT_EXT) {
        validationMessages++;
        std::fprintf(stderr, "validation: %s\n", data->pMessage);
    }
    return VK_FALSE;
}

std::vector<char> readFile(const std::string& path) {
    std::ifstream f(path, std::ios::binary | std::ios::ate);
    if (!f) return {};
    std::vector<char> data(static_cast<size_t>(f.tellg()));
    f.seekg(0);
    f.read(data.data(), static_cast<std::streamsize>(data.size()));
    return data;
}

std::string executableFolder() {
    char path[4096] = {};
#ifdef _WIN32
    HMODULE module = nullptr;
    GetModuleHandleExA(GET_MODULE_HANDLE_EX_FLAG_FROM_ADDRESS | GET_MODULE_HANDLE_EX_FLAG_UNCHANGED_REFCOUNT,
                       reinterpret_cast<LPCSTR>(&executableFolder), &module);
    const DWORD n = GetModuleFileNameA(module, path, sizeof path - 1);
    const size_t len = n;
#else
    Dl_info info{};
    if (dladdr(reinterpret_cast<void*>(&executableFolder), &info) && info.dli_fname) {
        const std::string file = info.dli_fname;
        if (file.find('/') != std::string::npos) return file.substr(0, file.find_last_of('/'));
    }
    const ssize_t n = readlink("/proc/self/exe", path, sizeof path - 1);
    const size_t len = n > 0 ? static_cast<size_t>(n) : 0;
#endif
    const std::string s(path, len);
    const size_t cut = s.find_last_of("/\\");
    return cut == std::string::npos ? "." : s.substr(0, cut);
}

// Compiled shader and tables: $SOLO_DIR, the program's folder, then ./build.
std::vector<char> asset(const std::string& name, const std::string& dir) {
    if (!dir.empty()) return readFile(dir + "/" + name);
    std::vector<std::string> places;
    if (const char* env = std::getenv("SOLO_DIR")) places.emplace_back(env);
    places.push_back(executableFolder());
    places.emplace_back("build");
    for (const std::string& place : places) {
        std::vector<char> data = readFile(place + "/" + name);
        if (!data.empty()) return data;
    }
    fail(name + " not found; run tools/solo_av2_tables.py or set SOLO_DIR");
}

uint32_t ceilLog2(uint32_t v) { uint32_t n = 0; while ((1u << n) < v) n++; return n; }

// Uniform tile spacing exactly as the decoder derives it from the coded log2.
uint32_t uniformTiles(uint32_t log2n, uint32_t size, uint32_t* start) {
    const uint32_t full = std::max(1u, (size + 7) >> 6), all = 1 + ((size - 1) >> 6), tile = full >> log2n;
    int extra = static_cast<int>(full - (tile << log2n));
    if (tile == 0) extra += static_cast<int>(all - full);
    uint32_t n = 0;
    for (uint32_t sb = 0; sb < all && n < (1u << log2n); n++, extra--) {
        start[n] = sb;
        sb += tile + (extra > 0 ? 1 : 0);
    }
    start[n] = all;
    return n;
}

class Encoder {
public:
    explicit Encoder(const Options& o) : opt(o) {}
    ~Encoder() { destroy(); }
    Encoder(const Encoder&) = delete;
    Encoder& operator=(const Encoder&) = delete;

    void open();
    void setRate(uint32_t kbps) { opt.kbps = kbps; }
    void forceKey(uint32_t frame) { gopStart = frame; }
    // Decode uses the same command pool and mapped buffers, with a separate fence per slot.
    Push decodeParams{};
    size_t packetBytes = 0;
    bool download = true;
    uint32_t* tileOffsets(uint32_t frame) { return static_cast<uint32_t*>(slots[frame % SLOTS].staging.map) + 8192; }
    size_t packetCapacity() const { return size_t(cells) * 512 + 4096; }
    uint32_t gopStart = 0;
    // The mapped picture area for the next frame.
    uint8_t* picture(uint32_t frame) { return static_cast<uint8_t*>(slots[frame % SLOTS].staging.map) + IN_PICTURE * 4; }
    void submit(uint32_t frame);
    // Waits for a frame and returns its temporal unit.
    const uint8_t* finish(uint32_t frame, size_t& bytes);
    const uint8_t* reconstruction(uint32_t frame) const { return static_cast<const uint8_t*>(slots[frame % SLOTS].recon.map); }
    void cropReconstruction(uint32_t frame, std::vector<uint8_t>& out) const;
    uint32_t lastQuantizer = 0;
    bool lastKey = false;
    double lastMilliseconds = 0;
    std::vector<double> stageTotals = std::vector<double>(STAGES + 1, 0.0);
    uint32_t profiled = 0;
    std::string deviceName;
    size_t pictureBytes() const { return size_t(opt.w) * opt.h * 3 / 2; }
    uint32_t tileColumns() const { return cols; }
    uint32_t tileRows() const { return rows; }

private:
    Options opt;
    uint32_t cols = 1, rows = 1, unitsHigh = 1, waves = 1;
    uint32_t pw = 0, ph = 0, cells = 0, frameWords = 0, lumaWords = 0, tiles = 1;
    uint64_t arenaWords = 0, framesAt = 0, levelsAt = 0, blocksAt = 0;
    VkInstance instance = VK_NULL_HANDLE;
    VkDebugUtilsMessengerEXT messenger = VK_NULL_HANDLE;
    VkPhysicalDevice physical = VK_NULL_HANDLE;
    VkPipelineCache cache = VK_NULL_HANDLE;
    VkDevice device = VK_NULL_HANDLE;
    VkQueue queue = VK_NULL_HANDLE;
    uint32_t family = 0;
    double stampPeriod = 0;
    VkPhysicalDeviceMemoryProperties memory{};
    VkCommandPool pool = VK_NULL_HANDLE;
    VkDescriptorPool sets = VK_NULL_HANDLE;
    VkDescriptorSetLayout setLayout = VK_NULL_HANDLE;
    VkPipelineLayout layout = VK_NULL_HANDLE;
    VkShaderModule module = VK_NULL_HANDLE;
    VkPipeline pipelines[STAGES] = {};
    Buffer arena;
    Slot slots[SLOTS];
#ifdef _WIN32
    HANDLE decodeTimer = nullptr;
#endif
    std::vector<uint32_t> tables;

    void plan();
    void createDevice();
    void createPipelines();
    Buffer createBuffer(VkDeviceSize size, VkBufferUsageFlags usage, int kind);
    void destroyBuffer(Buffer& b);
    void record(Slot& s, uint32_t frame);
    void destroy();
};

void Encoder::plan() {
    pw = (opt.w + 63) & ~63u;
    ph = (opt.h + 63) & ~63u;
    cells = pw * ph / 64;
    lumaWords = pw * ph / 4;
    frameWords = lumaWords * 3 / 2;
    const uint32_t sbw = pw / 64, sbh = ph / 64;
    tables.assign(IN_PICTURE, 0);
    const std::vector<char> blob = asset("av2_tables.bin", opt.assetDir);
    if (blob.size() < 16 || blob.size() > IN_TILES * 4) fail("av2_tables.bin has an unexpected size");
    std::memcpy(tables.data(), blob.data(), blob.size());
    if (tables[0] != 0x32564153u) fail("av2_tables.bin is not an AV2 table file");
    // Tiles are the unit of parallel entropy coding; about 16 superblocks each
    // unless requested otherwise.
    uint32_t wantCols = opt.tileCols, wantRows = opt.tileRows;
    if (!wantCols) wantCols = opt.tools & 64 ? (sbw >= 24 ? 16 : 8) : sbw >= 16 ? 4 : sbw >= 10 ? 2 : 1;
    if (!wantRows) wantRows = (opt.tools & 64) || sbh >= 16 ? 8 : sbh >= 8 ? 4 : sbh >= 4 ? 2 : 1;
    const uint32_t maxC = ceilLog2(std::min(sbw, 64u)), maxR = ceilLog2(std::min(sbh, 64u));
    const uint32_t lc = std::min({ceilLog2(wantCols), maxC, 4u}), lr = std::min({ceilLog2(wantRows), maxR, 3u});
    cols = uniformTiles(lc, opt.w, &tables[IN_TILES]);
    rows = uniformTiles(lr, opt.h, &tables[IN_TILES + 32]);
    tiles = cols * rows;
    tables[IN_TILES + 64] = lc;
    tables[IN_TILES + 65] = lr;
    tables[IN_TILES + 66] = ceilLog2(cols);
    tables[IN_TILES + 67] = ceilLog2(rows);
    tables[IN_TILES + 68] = maxC;
    tables[IN_TILES + 69] = maxR;
    uint32_t tw = 0, th = 0;
    for (uint32_t k = 0; k < cols; k++) tw = std::max(tw, tables[IN_TILES + k + 1] - tables[IN_TILES + k]);
    for (uint32_t k = 0; k < rows; k++) th = std::max(th, tables[IN_TILES + 33 + k] - tables[IN_TILES + 32 + k]);
    unitsHigh = std::min(th * 4, (opt.h + 15) / 16);
    waves = std::min(tw * 4, (opt.w + 15) / 16) + 2 * (unitsHigh - 1);
    // Mirrors src/solo_av2_layout.glsl.
    const uint64_t c = cells, cdf = tables[1];
    framesAt = 64 + 512 + 4 * 256 + 256;
    const uint64_t pyramid = framesAt + 6ull * frameWords;
    const uint64_t blk = pyramid + 2ull * (lumaWords / 16 + lumaWords / 64);
    const uint64_t me = blk + 5 * c, levels = me + 3 * c, counts = levels + 4ull * frameWords / 2;
    const uint64_t tokens = counts + 4 * c, stream = tokens + (72 + 264 + 72 + 72) * c;
    levelsAt = levels;
    blocksAt = blk;
    arenaWords = opt.decode ? counts + 2ull * tiles * cdf : stream + 64 * c + 2ull * tiles * cdf + c / 64 + 480 * c + 16;
}

Buffer Encoder::createBuffer(VkDeviceSize size, VkBufferUsageFlags usage, int kind) {
    // kind: 0 device local, 1 upload, 2 readback
    Buffer b;
    b.size = size;
    VkBufferCreateInfo info{VK_STRUCTURE_TYPE_BUFFER_CREATE_INFO, nullptr, 0, size, usage, VK_SHARING_MODE_EXCLUSIVE, 0, nullptr};
    check(vkCreateBuffer(device, &info, nullptr, &b.buffer), "vkCreateBuffer");
    VkMemoryRequirements need;
    vkGetBufferMemoryRequirements(device, b.buffer, &need);
    const VkMemoryPropertyFlags visible = VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT;
    const VkMemoryPropertyFlags coherent = VK_MEMORY_PROPERTY_HOST_COHERENT_BIT;
    const VkMemoryPropertyFlags cached = VK_MEMORY_PROPERTY_HOST_CACHED_BIT;
    std::vector<VkMemoryPropertyFlags> wishes;
    if (kind == 0) wishes = {VK_MEMORY_PROPERTY_DEVICE_LOCAL_BIT, 0};
    else if (kind == 1) wishes = {visible | coherent};
    else wishes = {visible | cached | coherent, visible | cached, visible | coherent};
    for (const VkMemoryPropertyFlags wish : wishes)
        for (uint32_t i = 0; i < memory.memoryTypeCount; i++) {
            const VkMemoryPropertyFlags flags = memory.memoryTypes[i].propertyFlags;
            if (!(need.memoryTypeBits >> i & 1) || (flags & wish) != wish) continue;
            VkMemoryAllocateInfo alloc{VK_STRUCTURE_TYPE_MEMORY_ALLOCATE_INFO, nullptr, need.size, i};
            if (vkAllocateMemory(device, &alloc, nullptr, &b.memory) != VK_SUCCESS) continue;
            check(vkBindBufferMemory(device, b.buffer, b.memory, 0), "vkBindBufferMemory");
            b.coherent = (flags & coherent) != 0;
            if (kind) check(vkMapMemory(device, b.memory, 0, VK_WHOLE_SIZE, 0, &b.map), "vkMapMemory");
            return b;
        }
    vkDestroyBuffer(device, b.buffer, nullptr);
    fail("out of device memory (" + std::to_string(size >> 20) + " MiB)");
}

void Encoder::destroyBuffer(Buffer& b) {
    if (b.buffer) vkDestroyBuffer(device, b.buffer, nullptr);
    if (b.memory) vkFreeMemory(device, b.memory, nullptr);
    b = Buffer{};
}

void Encoder::createDevice() {
    VkApplicationInfo app{VK_STRUCTURE_TYPE_APPLICATION_INFO, nullptr, "solo_av2", 1, "solo", 1, VK_API_VERSION_1_1};
    VkDebugUtilsMessengerCreateInfoEXT debug{VK_STRUCTURE_TYPE_DEBUG_UTILS_MESSENGER_CREATE_INFO_EXT, nullptr, 0,
        VK_DEBUG_UTILS_MESSAGE_SEVERITY_WARNING_BIT_EXT | VK_DEBUG_UTILS_MESSAGE_SEVERITY_ERROR_BIT_EXT,
        VK_DEBUG_UTILS_MESSAGE_TYPE_GENERAL_BIT_EXT | VK_DEBUG_UTILS_MESSAGE_TYPE_VALIDATION_BIT_EXT |
            VK_DEBUG_UTILS_MESSAGE_TYPE_PERFORMANCE_BIT_EXT, onMessage, nullptr};
    const VkValidationFeatureEnableEXT extra[] = {VK_VALIDATION_FEATURE_ENABLE_SYNCHRONIZATION_VALIDATION_EXT};
    VkValidationFeaturesEXT features{VK_STRUCTURE_TYPE_VALIDATION_FEATURES_EXT, &debug, 1, extra, 0, nullptr};
    const char* layers[] = {"VK_LAYER_KHRONOS_validation"};
    const char* extensions[] = {VK_EXT_DEBUG_UTILS_EXTENSION_NAME};
    VkInstanceCreateInfo info{VK_STRUCTURE_TYPE_INSTANCE_CREATE_INFO, nullptr, 0, &app, 0, nullptr, 0, nullptr};
    if (opt.validate) {
        info.pNext = &features;
        info.enabledLayerCount = 1;
        info.ppEnabledLayerNames = layers;
        info.enabledExtensionCount = 1;
        info.ppEnabledExtensionNames = extensions;
    }
    check(vkCreateInstance(&info, nullptr, &instance), "vkCreateInstance");
    if (opt.validate) {
        const auto create = reinterpret_cast<PFN_vkCreateDebugUtilsMessengerEXT>(
            vkGetInstanceProcAddr(instance, "vkCreateDebugUtilsMessengerEXT"));
        if (create) check(create(instance, &debug, nullptr, &messenger), "vkCreateDebugUtilsMessengerEXT");
    }
    uint32_t n = 0;
    check(vkEnumeratePhysicalDevices(instance, &n, nullptr), "vkEnumeratePhysicalDevices");
    std::vector<VkPhysicalDevice> devices(n);
    check(vkEnumeratePhysicalDevices(instance, &n, devices.data()), "vkEnumeratePhysicalDevices");
    if (opt.device >= n) fail("GPU index " + std::to_string(opt.device) + " not found (" + std::to_string(n) + " devices)");
    physical = devices[opt.device];
    VkPhysicalDeviceProperties props;
    vkGetPhysicalDeviceProperties(physical, &props);
    if (props.apiVersion < VK_API_VERSION_1_1) fail("the GPU does not support Vulkan 1.1");
    if (props.limits.maxComputeWorkGroupInvocations < STAGE_LANES[RANGE] ||
        props.limits.maxComputeWorkGroupSize[0] < STAGE_LANES[RANGE]) fail("range coding needs 160 lanes per workgroup");
    if (props.limits.maxComputeSharedMemorySize < 32768) fail("the GPU has less than 32 KiB of shared memory");
    if (opt.autoFast && props.deviceType == VK_PHYSICAL_DEVICE_TYPE_INTEGRATED_GPU)
        opt.tools = 197; // Both fast masks use the same tile plan.
    deviceName = props.deviceName;
    stampPeriod = props.limits.timestampPeriod;
    vkGetPhysicalDeviceMemoryProperties(physical, &memory);
    if (arenaWords * 4 > props.limits.maxStorageBufferRange) fail("the picture is too large for this GPU");
    vkGetPhysicalDeviceQueueFamilyProperties(physical, &n, nullptr);
    std::vector<VkQueueFamilyProperties> families(n);
    vkGetPhysicalDeviceQueueFamilyProperties(physical, &n, families.data());
    family = n;
    for (uint32_t i = 0; i < n && family == n; i++)
        if ((families[i].queueFlags & VK_QUEUE_COMPUTE_BIT) && families[i].timestampValidBits) family = i;
    if (family == n) fail("no compute queue");
    const float priority = 1.0f;
    VkDeviceQueueCreateInfo q{VK_STRUCTURE_TYPE_DEVICE_QUEUE_CREATE_INFO, nullptr, 0, family, 1, &priority};
    VkPhysicalDeviceFeatures enabled{};
    VkDeviceCreateInfo dev{VK_STRUCTURE_TYPE_DEVICE_CREATE_INFO, nullptr, 0, 1, &q, 0, nullptr, 0, nullptr, &enabled};
    check(vkCreateDevice(physical, &dev, nullptr, &device), "vkCreateDevice");
    vkGetDeviceQueue(device, family, 0, &queue);
}

void Encoder::createPipelines() {
    VkDescriptorSetLayoutBinding bindings[3];
    for (uint32_t i = 0; i < 3; i++)
        bindings[i] = {i, VK_DESCRIPTOR_TYPE_STORAGE_BUFFER, 1, VK_SHADER_STAGE_COMPUTE_BIT, nullptr};
    VkDescriptorSetLayoutCreateInfo sl{VK_STRUCTURE_TYPE_DESCRIPTOR_SET_LAYOUT_CREATE_INFO, nullptr, 0, 3, bindings};
    check(vkCreateDescriptorSetLayout(device, &sl, nullptr, &setLayout), "vkCreateDescriptorSetLayout");
    VkPushConstantRange range{VK_SHADER_STAGE_COMPUTE_BIT, 0, sizeof(Push)};
    VkPipelineLayoutCreateInfo pl{VK_STRUCTURE_TYPE_PIPELINE_LAYOUT_CREATE_INFO, nullptr, 0, 1, &setLayout, 1, &range};
    check(vkCreatePipelineLayout(device, &pl, nullptr, &layout), "vkCreatePipelineLayout");
    const std::vector<char> code = asset(opt.decode ? "solo_av2_dec.spv" : "solo_av2.spv", opt.assetDir);
    if (code.empty() || code.size() % 4) fail("invalid solo_av2.spv");
    std::vector<uint32_t> words(code.size() / 4);
    std::memcpy(words.data(), code.data(), words.size() * 4);
    VkShaderModuleCreateInfo sm{VK_STRUCTURE_TYPE_SHADER_MODULE_CREATE_INFO, nullptr, 0, words.size() * 4, words.data()};
    check(vkCreateShaderModule(device, &sm, nullptr, &module), "vkCreateShaderModule");
    VkSpecializationMapEntry entries[8];
    for (uint32_t i = 0; i < 8; i++) entries[i] = {i, i * 4, 4};
    uint32_t values[STAGES][8];
    VkSpecializationInfo spec[STAGES];
    std::vector<VkComputePipelineCreateInfo> infos;
    for (uint32_t s = 0; s < STAGES; s++) {
        const uint32_t v[8] = {s, opt.w, opt.h, cols, rows, opt.decode && s == RANGE ? 32u : STAGE_LANES[s], opt.tools, s == RANGE && opt.scalar ? 1u : 0u};
        std::memcpy(values[s], v, sizeof v);
        spec[s] = {8, entries, sizeof v, values[s]};
        VkPipelineShaderStageCreateInfo stage{VK_STRUCTURE_TYPE_PIPELINE_SHADER_STAGE_CREATE_INFO, nullptr, 0,
            VK_SHADER_STAGE_COMPUTE_BIT, module, "main", &spec[s]};
        infos.push_back({VK_STRUCTURE_TYPE_COMPUTE_PIPELINE_CREATE_INFO, nullptr, 0, stage, layout, VK_NULL_HANDLE, -1});
    }
    // Optional per-device cache for repeated verification runs. The driver
    // keys entries by module and specialization (including geometry and mode).
    if (!opt.cache.empty()) {
        VkPhysicalDeviceProperties props;
        vkGetPhysicalDeviceProperties(physical, &props);
        auto data = readFile(opt.cache);
        VkPipelineCacheCreateInfo ci{VK_STRUCTURE_TYPE_PIPELINE_CACHE_CREATE_INFO, nullptr, 0, 0, nullptr};
        uint32_t header[4] = {};
        if (data.size() >= sizeof header + VK_UUID_SIZE) {
            std::memcpy(header, data.data(), sizeof header);
            if (header[0] == 32 && header[1] == VK_PIPELINE_CACHE_HEADER_VERSION_ONE &&
                header[2] == props.vendorID && header[3] == props.deviceID &&
                !std::memcmp(data.data() + sizeof header, props.pipelineCacheUUID, VK_UUID_SIZE)) {
                ci.initialDataSize = data.size();
                ci.pInitialData = data.data();
            }
        }
        check(vkCreatePipelineCache(device, &ci, nullptr, &cache), "vkCreatePipelineCache");
    }
    // Drivers compile one pipeline per core; the calls are independent.
    std::atomic<uint32_t> next{0};
    std::atomic<int> result{VK_SUCCESS};
    const auto work = [&] {
        for (uint32_t i; (i = next++) < STAGES;) {
            if (opt.decode && i != BEGIN && i != RANGE && i != COEFS && i != INTER &&
                i != INTRA && i != DEBLOCK && i != CDEF && i != INGEST && i != CC_APPLY) continue;
            if (i >= CC_STATS && !(opt.tools & 8192)) continue;
            const VkResult r = vkCreateComputePipelines(device, cache, 1, &infos[i], nullptr, &pipelines[i]);
            if (r != VK_SUCCESS) result = r;
        }
    };
    std::vector<std::thread> workers;
    const uint32_t threads = std::min(8u, std::max(1u, std::thread::hardware_concurrency()));
    for (uint32_t i = 1; i < threads; i++) workers.emplace_back(work);
    work();
    for (std::thread& t : workers) t.join();
    check(VkResult(result.load()), "vkCreateComputePipelines");
    if (cache) {
        size_t n = 0;
        check(vkGetPipelineCacheData(device, cache, &n, nullptr), "vkGetPipelineCacheData");
        std::vector<char> data(n);
        check(vkGetPipelineCacheData(device, cache, &n, data.data()), "vkGetPipelineCacheData");
        std::ofstream f(opt.cache, std::ios::binary);
        if (!f.write(data.data(), static_cast<std::streamsize>(n))) fail("cannot write pipeline cache");
    }
}

void Encoder::open() {
    if (opt.w < 16 || opt.h < 16 || opt.w > 8192 || opt.h > 8192 || (opt.w | opt.h) & 1)
        fail("the picture must be 16x16 to 8192x8192 with even sides");
    plan();
    createDevice();
    createPipelines();
#ifdef _WIN32
    // A high-resolution waitable timer avoids spinning inside a driver wait
    // without changing the system-wide timer period. Older systems fall back.
    if (opt.decode)
        decodeTimer = CreateWaitableTimerExW(nullptr, nullptr, 2 /* high resolution */, TIMER_ALL_ACCESS);
#endif
    const VkBufferUsageFlags storage = VK_BUFFER_USAGE_STORAGE_BUFFER_BIT;
    arena = createBuffer(arenaWords * 4, storage | VK_BUFFER_USAGE_INDIRECT_BUFFER_BIT | VK_BUFFER_USAGE_TRANSFER_SRC_BIT |
        VK_BUFFER_USAGE_TRANSFER_DST_BIT, 0);
    VkCommandPoolCreateInfo cp{VK_STRUCTURE_TYPE_COMMAND_POOL_CREATE_INFO, nullptr,
        VK_COMMAND_POOL_CREATE_RESET_COMMAND_BUFFER_BIT, family};
    check(vkCreateCommandPool(device, &cp, nullptr, &pool), "vkCreateCommandPool");
    VkDescriptorPoolSize ps{VK_DESCRIPTOR_TYPE_STORAGE_BUFFER, 3 * SLOTS};
    VkDescriptorPoolCreateInfo dp{VK_STRUCTURE_TYPE_DESCRIPTOR_POOL_CREATE_INFO, nullptr, 0, SLOTS, 1, &ps};
    check(vkCreateDescriptorPool(device, &dp, nullptr, &sets), "vkCreateDescriptorPool");
    const VkDeviceSize inputBytes = (IN_PICTURE * 4 + (opt.decode ? packetCapacity() : pictureBytes()) + 7) & ~VkDeviceSize(3);
    for (Slot& s : slots) {
        s.staging = createBuffer(inputBytes, VK_BUFFER_USAGE_TRANSFER_SRC_BIT, 1);
        s.input = createBuffer(inputBytes, storage | VK_BUFFER_USAGE_TRANSFER_DST_BIT, 0);
        s.transport = createBuffer(opt.decode ? 512 : H_STREAM * 4 + VkDeviceSize(cells) * 256 + 4096, storage, 2);
        if (!opt.recon.empty()) s.recon = createBuffer(VkDeviceSize(frameWords) * 4, VK_BUFFER_USAGE_TRANSFER_DST_BIT, 2);
        std::memcpy(s.staging.map, tables.data(), tables.size() * 4);
        VkCommandBufferAllocateInfo ca{VK_STRUCTURE_TYPE_COMMAND_BUFFER_ALLOCATE_INFO, nullptr, pool, VK_COMMAND_BUFFER_LEVEL_PRIMARY, 1};
        check(vkAllocateCommandBuffers(device, &ca, &s.cmd), "vkAllocateCommandBuffers");
        VkFenceCreateInfo fi{VK_STRUCTURE_TYPE_FENCE_CREATE_INFO, nullptr, 0};
        check(vkCreateFence(device, &fi, nullptr, &s.fence), "vkCreateFence");
        VkQueryPoolCreateInfo qp{VK_STRUCTURE_TYPE_QUERY_POOL_CREATE_INFO, nullptr, 0, VK_QUERY_TYPE_TIMESTAMP, MAX_STAMPS, 0};
        check(vkCreateQueryPool(device, &qp, nullptr, &s.stamps), "vkCreateQueryPool");
        VkDescriptorSetAllocateInfo da{VK_STRUCTURE_TYPE_DESCRIPTOR_SET_ALLOCATE_INFO, nullptr, sets, 1, &setLayout};
        check(vkAllocateDescriptorSets(device, &da, &s.set), "vkAllocateDescriptorSets");
        const VkDescriptorBufferInfo buffers[3] = {
            {s.transport.buffer, 0, VK_WHOLE_SIZE}, {arena.buffer, 0, VK_WHOLE_SIZE}, {s.input.buffer, 0, VK_WHOLE_SIZE}};
        VkWriteDescriptorSet writes[3];
        for (uint32_t i = 0; i < 3; i++)
            writes[i] = {VK_STRUCTURE_TYPE_WRITE_DESCRIPTOR_SET, nullptr, s.set, i, 0, 1, VK_DESCRIPTOR_TYPE_STORAGE_BUFFER,
                nullptr, &buffers[i], nullptr};
        vkUpdateDescriptorSets(device, 3, writes, 0, nullptr);
    }
}

void Encoder::record(Slot& s, uint32_t frame) {
    const uint32_t pos = (frame - gopStart) % opt.gop;
    const bool inter = pos != 0;
    // Limit the initial size estimate and burst allowance of scheduled keys.
    // Redistribute the saved rate across the remaining positions of this GOP.
    // The GPU still selects Q, detects scene cuts and accounts for actual bytes.
    uint32_t kbps = opt.kbps;
    if (opt.keyBudgetPct < 100 && opt.gop > 1 && kbps) {
        const uint32_t keyRate = std::max(1u, kbps * opt.keyBudgetPct / 100u);
        const uint32_t saved = kbps - keyRate, count = opt.gop - 1;
        kbps = !inter ? keyRate : kbps + saved / count + uint32_t(pos <= saved % count);
    }
    Push push{frame, inter ? 1u : 0u, opt.q, kbps, 0, opt.gop, pos, opt.fps};
    VkCommandBufferBeginInfo bi{VK_STRUCTURE_TYPE_COMMAND_BUFFER_BEGIN_INFO, nullptr, VK_COMMAND_BUFFER_USAGE_ONE_TIME_SUBMIT_BIT, nullptr};
    check(vkBeginCommandBuffer(s.cmd, &bi), "vkBeginCommandBuffer");
    s.stampStage.clear();
    if (opt.profile) vkCmdResetQueryPool(s.cmd, s.stamps, 0, MAX_STAMPS);
    const auto barrier = [&](VkPipelineStageFlags from, VkAccessFlags src, VkPipelineStageFlags to, VkAccessFlags dst) {
        VkMemoryBarrier b{VK_STRUCTURE_TYPE_MEMORY_BARRIER, nullptr, src, dst};
        vkCmdPipelineBarrier(s.cmd, from, to, 0, 1, &b, 0, nullptr, 0, nullptr);
    };
    const auto stamp = [&](uint32_t stage) {
        if (!opt.profile || s.stampStage.size() >= MAX_STAMPS) return;
        vkCmdWriteTimestamp(s.cmd, VK_PIPELINE_STAGE_BOTTOM_OF_PIPE_BIT, s.stamps, static_cast<uint32_t>(s.stampStage.size()));
        s.stampStage.push_back(stage);
    };
    const VkPipelineStageFlags CS = VK_PIPELINE_STAGE_COMPUTE_SHADER_BIT, TR = VK_PIPELINE_STAGE_TRANSFER_BIT;
    const VkAccessFlags RW = VK_ACCESS_SHADER_READ_BIT | VK_ACCESS_SHADER_WRITE_BIT;
    // A retired slot owns its input buffers. Upload ahead of the arena
    // dependency, allowing a transfer while the previous frame computes.
    if (!opt.decode) {
        const VkBufferCopy copy{0, 0, s.staging.size};
        vkCmdCopyBuffer(s.cmd, s.staging.buffer, s.input.buffer, 1, &copy);
    }
    // The previous frame may still be running: the arena is shared.
    barrier(CS | TR, VK_ACCESS_SHADER_WRITE_BIT | VK_ACCESS_TRANSFER_WRITE_BIT, CS | TR,
        RW | VK_ACCESS_TRANSFER_READ_BIT | VK_ACCESS_TRANSFER_WRITE_BIT);
    stamp(STAGES);
    if (frame == 0) vkCmdFillBuffer(s.cmd, arena.buffer, 0, VK_WHOLE_SIZE, 0);
    if (opt.decode && frame != 0) {
        // Clear untransmitted coefficients and metadata, including the padding
        // cells that the parallel reconstruction kernels can visit.
        vkCmdFillBuffer(s.cmd, arena.buffer, blocksAt * 4, (levelsAt - blocksAt + 2ull * frameWords) * 4, 0);
    }
    if (opt.decode && frame >= SLOTS) {
        // The immutable tables and geometry already reside in this slot.
        const VkBufferCopy copies[] = {
            {8192 * 4, 8192 * 4, (tiles + 1) * 8},
            {IN_PICTURE * 4, IN_PICTURE * 4, (packetBytes + 3) & ~size_t(3)}
        };
        vkCmdCopyBuffer(s.cmd, s.staging.buffer, s.input.buffer, 2, copies);
    } else if (opt.decode) {
        const VkBufferCopy copy{0, 0, IN_PICTURE * 4 + ((packetBytes + 3) & ~size_t(3))};
        vkCmdCopyBuffer(s.cmd, s.staging.buffer, s.input.buffer, 1, &copy);
    }
    barrier(TR, VK_ACCESS_TRANSFER_WRITE_BIT, CS, RW);
    stamp(STAGES);
    vkCmdBindDescriptorSets(s.cmd, VK_PIPELINE_BIND_POINT_COMPUTE, layout, 0, 1, &s.set, 0, nullptr);
    const auto run = [&](uint32_t stage, uint32_t x, uint32_t y = 1, uint32_t wave = 0, bool sync = true) {
        push.wave = wave;
        vkCmdBindPipeline(s.cmd, VK_PIPELINE_BIND_POINT_COMPUTE, pipelines[stage]);
        vkCmdPushConstants(s.cmd, layout, VK_SHADER_STAGE_COMPUTE_BIT, 0, sizeof push, &push);
        vkCmdDispatch(s.cmd, x, y, 1);
        if (sync) barrier(CS, VK_ACCESS_SHADER_WRITE_BIT, CS, RW);
    };
    // Spreads a linear range of invocations over two dimensions if needed.
    const auto runLinear = [&](uint32_t stage, uint64_t items, uint32_t wave = 0, bool sync = true) {
        const uint64_t groups = (items + STAGE_LANES[stage] - 1) / STAGE_LANES[stage];
        const uint32_t y = static_cast<uint32_t>((groups + 32767) / 32768);
        run(stage, static_cast<uint32_t>((groups + y - 1) / y), y, wave, sync);
    };
    const uint32_t x32 = pw / 32, y32 = ph / 32, x16 = pw / 16, y16 = ph / 16;
    if (opt.decode) {
        push = decodeParams;
        run(BEGIN, 1);
        run(RANGE, tiles); stamp(RANGE);
        run(COEFS, pw / 8, ph / 8); stamp(COEFS);
        if (push.inter) { run(INTER, x32, y32); stamp(INTER); }
        for (uint32_t w = 0; w < waves; w++) run(INTRA, std::min(unitsHigh, w / 2 + 1), tiles, w);
        stamp(INTRA);
        if (opt.tools & 1) {
            runLinear(DEBLOCK, frameWords / 4);
            runLinear(DEBLOCK, frameWords / 4, 1); stamp(DEBLOCK);
        }
        if ((opt.tools & 3) != 1) { run(CDEF, pw / 64, ph / 64); stamp(CDEF); }
        if (opt.tools & 8192) { run(CC_APPLY, pw / 64, ph / 64); stamp(CC_APPLY); }
        if ((opt.tools & 16) && !(push.pos & 15)) runLinear(INGEST, frameWords, 1);
        barrier(CS, VK_ACCESS_SHADER_WRITE_BIT, VK_PIPELINE_STAGE_HOST_BIT | TR,
                VK_ACCESS_HOST_READ_BIT | VK_ACCESS_TRANSFER_READ_BIT);
    } else {
        run(BEGIN, 1);
        stamp(BEGIN);
        runLinear(INGEST, frameWords);
        stamp(INGEST);
        runLinear(PYRAMID, lumaWords / 16, 0);
        runLinear(PYRAMID, lumaWords / 64, 1);
        stamp(PYRAMID);
        if (inter) {
            run(COARSE, x32, y32); stamp(COARSE);
            run(MIDDLE, x16, y16); stamp(MIDDLE);
        }
        run(RATE, 1, 1, 0); stamp(RATE);
        if (inter) {
            if (opt.tools & 128) {
                run(INTEGER, x16 / 2, y16, 0);
                run(INTEGER, x16 / 2, y16, 1);
            } else run(INTEGER, x16, y16);
            stamp(INTEGER);
            run(PARTITION, x32, y32); stamp(PARTITION);
            run(SUBPEL, x32, y32); stamp(SUBPEL);
            run(INTER, x32, y32); stamp(INTER);
            run(SKIPMERGE, pw / 64, ph / 64); stamp(SKIPMERGE);
        }
        // A P frame may turn into a key frame at a scene cut; its passes return at
        // once in whichever half does not apply.
        if (!inter || (opt.tools & 12)) {
            for (uint32_t w = 0; w < waves; w++) run(INTRA, std::min(unitsHigh, w / 2 + 1), tiles, w);
            stamp(INTRA);
        }
        // After reconstruction, syntax and filters have disjoint outputs.
        // Keep timestamps serial for attribution, otherwise share barriers.
        if (opt.tools & 1) {
            runLinear(DEBLOCK, uint64_t(frameWords) / 4, 0, opt.profile || !inter);
            stamp(DEBLOCK);
        }
        if (inter) { runLinear(MVPRED, cells); stamp(MVPRED); }
        if (opt.tools & 1) {
            runLinear(DEBLOCK, uint64_t(frameWords) / 4, 1, opt.profile || (opt.tools & 8192));
            stamp(DEBLOCK);
        }
        if (opt.tools & 8192) {
            if ((opt.tools & 3) != 1) { run(CDEF, pw / 64, ph / 64); stamp(CDEF); }
            run(CC_STATS, pw / 64, ph / 64); stamp(CC_STATS);
            run(CC_FIT, 16); stamp(CC_FIT);
            run(CC_APPLY, pw / 64, ph / 64); stamp(CC_APPLY);
        }
        runLinear(MODES, cells, 0, opt.profile);
        stamp(MODES);
        runLinear(COEFS, uint64_t(cells) * 3);
        stamp(COEFS);
        run(COMPACT, pw / 64, ph / 64); stamp(COMPACT);
        if (!(opt.tools & 8192) && (opt.tools & 3) != 1) { run(CDEF, pw / 64, ph / 64, 0, opt.profile); stamp(CDEF); }
        run(RANGE, tiles);
        stamp(RANGE);
        if (opt.tools & 16) {
            // Copy the filtered anchor on the GPU, including unplanned scene cuts.
            runLinear(INGEST, frameWords, 1);
            stamp(INGEST);
        }
        run(HEADER, 1);
        barrier(CS, VK_ACCESS_SHADER_WRITE_BIT, VK_PIPELINE_STAGE_DRAW_INDIRECT_BIT, VK_ACCESS_INDIRECT_COMMAND_READ_BIT);
        stamp(HEADER);
        vkCmdBindPipeline(s.cmd, VK_PIPELINE_BIND_POINT_COMPUTE, pipelines[PACK]);
        vkCmdDispatchIndirect(s.cmd, arena.buffer, 16 * 4);
        barrier(CS, VK_ACCESS_SHADER_WRITE_BIT, CS, RW);
        stamp(PACK);
        run(RATE, 1, 1, 1, false);
        barrier(CS, VK_ACCESS_SHADER_WRITE_BIT, VK_PIPELINE_STAGE_HOST_BIT | TR, VK_ACCESS_HOST_READ_BIT | VK_ACCESS_TRANSFER_READ_BIT);
        stamp(RATE);
    }
    if (s.recon.buffer && download) {
        const VkBufferCopy rc{(framesAt + (3ull + (frame & 1)) * frameWords) * 4, 0, VkDeviceSize(frameWords) * 4};
        vkCmdCopyBuffer(s.cmd, arena.buffer, s.recon.buffer, 1, &rc);
        barrier(TR, VK_ACCESS_TRANSFER_WRITE_BIT, VK_PIPELINE_STAGE_HOST_BIT, VK_ACCESS_HOST_READ_BIT);
    }
    check(vkEndCommandBuffer(s.cmd), "vkEndCommandBuffer");
}

void Encoder::submit(uint32_t frame) {
    Slot& s = slots[frame % SLOTS];
    record(s, frame);
    s.started = std::chrono::steady_clock::now();
    VkSubmitInfo si{VK_STRUCTURE_TYPE_SUBMIT_INFO, nullptr, 0, nullptr, nullptr, 1, &s.cmd, 0, nullptr};
    check(vkQueueSubmit(queue, 1, &si, s.fence), "vkQueueSubmit");
}

const uint8_t* Encoder::finish(uint32_t frame, size_t& bytes) {
    Slot& s = slots[frame % SLOTS];
#ifdef _WIN32
    if (decodeTimer) {
        LARGE_INTEGER delay;
        // The queue normally has a second submission to cover this wait.
        // Reduce kernel wakeups while the serial tile pass is still busy.
        delay.QuadPart = -10000; // relative 1 ms
        for (int i = 0; i < 200 && vkGetFenceStatus(device, s.fence) == VK_NOT_READY; ++i) {
            if (!SetWaitableTimer(decodeTimer, &delay, 0, nullptr, nullptr, FALSE) ||
                WaitForSingleObject(decodeTimer, 100) != WAIT_OBJECT_0) break;
        }
    }
#endif
    check(vkWaitForFences(device, 1, &s.fence, VK_TRUE, 20000000000ull), "vkWaitForFences");
    check(vkResetFences(device, 1, &s.fence), "vkResetFences");
    lastMilliseconds = std::chrono::duration<double, std::milli>(std::chrono::steady_clock::now() - s.started).count();
    for (const Buffer* b : {&s.transport, &s.recon})
        if (b->memory && !b->coherent && (download || b != &s.recon)) {
            VkMappedMemoryRange r{VK_STRUCTURE_TYPE_MAPPED_MEMORY_RANGE, nullptr, b->memory, 0, VK_WHOLE_SIZE};
            check(vkInvalidateMappedMemoryRanges(device, 1, &r), "vkInvalidateMappedMemoryRanges");
        }
    if (opt.profile && !s.stampStage.empty()) {
        std::vector<uint64_t> t(s.stampStage.size());
        check(vkGetQueryPoolResults(device, s.stamps, 0, static_cast<uint32_t>(t.size()), t.size() * 8, t.data(), 8,
            VK_QUERY_RESULT_64_BIT | VK_QUERY_RESULT_WAIT_BIT), "vkGetQueryPoolResults");
        for (size_t i = 1; i < t.size(); i++) stageTotals[s.stampStage[i]] += double(t[i] - t[i - 1]) * stampPeriod * 1e-6;
        profiled++;
    }
    const uint32_t* host = static_cast<const uint32_t*>(s.transport.map);
    if (opt.decode) {
        for (uint32_t i = 0; i < tiles; i++)
            if (host[i]) fail("tile " + std::to_string(i) + " syntax error " + std::to_string(host[i]));
        bytes = pictureBytes();
        return reconstruction(frame);
    }
    bytes = host[0];
    lastQuantizer = host[1];
    lastKey = host[2] != 0;
    if (!bytes || bytes > s.transport.size - H_STREAM * 4) fail("frame " + std::to_string(frame) + " has an invalid size");
    return reinterpret_cast<const uint8_t*>(host + H_STREAM);
}

[[maybe_unused]] void Encoder::cropReconstruction(uint32_t frame, std::vector<uint8_t>& out) const {
    out.resize(pictureBytes());
    const uint8_t* from = reconstruction(frame);
    uint8_t* to = out.data();
    for (uint32_t plane = 0; plane < 3; plane++) {
        const uint32_t w = plane ? opt.w / 2 : opt.w, h = plane ? opt.h / 2 : opt.h, stride = plane ? pw / 2 : pw;
        for (uint32_t y = 0; y < h; y++, to += w) std::memcpy(to, from + size_t(y) * stride, w);
        from += plane ? lumaWords : size_t(lumaWords) * 4;
    }
}

void Encoder::destroy() {
#ifdef _WIN32
    if (decodeTimer) CloseHandle(decodeTimer);
#endif
    if (device) {
        vkDeviceWaitIdle(device);
        for (Slot& s : slots) {
            for (Buffer* b : {&s.staging, &s.input, &s.transport, &s.recon}) destroyBuffer(*b);
            if (s.fence) vkDestroyFence(device, s.fence, nullptr);
            if (s.stamps) vkDestroyQueryPool(device, s.stamps, nullptr);
        }
        destroyBuffer(arena);
        for (VkPipeline p : pipelines) if (p) vkDestroyPipeline(device, p, nullptr);
        if (cache) vkDestroyPipelineCache(device, cache, nullptr);
        if (module) vkDestroyShaderModule(device, module, nullptr);
        if (layout) vkDestroyPipelineLayout(device, layout, nullptr);
        if (setLayout) vkDestroyDescriptorSetLayout(device, setLayout, nullptr);
        if (sets) vkDestroyDescriptorPool(device, sets, nullptr);
        if (pool) vkDestroyCommandPool(device, pool, nullptr);
        vkDestroyDevice(device, nullptr);
    }
    if (messenger) {
        const auto kill = reinterpret_cast<PFN_vkDestroyDebugUtilsMessengerEXT>(
            vkGetInstanceProcAddr(instance, "vkDestroyDebugUtilsMessengerEXT"));
        if (kill) kill(instance, messenger, nullptr);
    }
    if (instance) vkDestroyInstance(instance, nullptr);
    device = VK_NULL_HANDLE;
    instance = VK_NULL_HANDLE;
}

}  // namespace
