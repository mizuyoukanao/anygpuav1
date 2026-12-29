// Vulkan-only AV1 test encoder. The host moves YUV, submits the same
// compute graph for each frame and wraps the returned OBUs in IVF.
#include <vulkan/vulkan.h>
#include "../src/solo_accel.h"
#include "../src/solo_format.h"
#include <cstdlib>
#include <stdexcept>
#ifdef _WIN32
#ifndef NOMINMAX
#define NOMINMAX
#endif
#include <windows.h>
#include <io.h>
#include <fcntl.h>
double cpuMs(){
    FILETIME a,b,k,u;
    if(!GetProcessTimes(GetCurrentProcess(),&a,&b,&k,&u))throw std::runtime_error("GetProcessTimes");
    return ((double(k.dwHighDateTime)+u.dwHighDateTime)*4294967296.0+k.dwLowDateTime+double(u.dwLowDateTime))*0.0001;
}
#else
#include <time.h>
double cpuMs(){
    timespec ts{};
    if(clock_gettime(CLOCK_PROCESS_CPUTIME_ID,&ts))throw std::runtime_error("clock_gettime");
    return ts.tv_sec*1000.0+ts.tv_nsec/1e6;
}
#endif
#include <condition_variable>
#include <exception>
#include <functional>
#include <mutex>
#include <thread>
#include <string>
#include <vector>
#include <cstdio>
#include <cstdint>
#include <stdexcept>
#include <cstring>
#include <algorithm>
#include <chrono>
#include <fstream>
#include <memory>
#include <iostream>
#include <sstream>
#include <filesystem>
using U=uint32_t;
using Clock=std::chrono::steady_clock;
void check(VkResult v){if(v!=VK_SUCCESS)throw std::runtime_error("Vulkan error "+std::to_string(int(v)));}
void need(bool ok,const char *msg){if(!ok)throw std::runtime_error(msg);}
namespace fs=std::filesystem;
// Tile grid in superblocks. Legacy: min(8, SBs) per axis. Flag bit 28
// picks the AV1 Level 5.0 grid (<= 8 columns, <= 64 tiles) with the most
// tiles (the range stage runs one workgroup per tile), then the smallest
// worst-case tile, the shortest keyframe wavefront, the smallest
// tile-size spread and squarer counts. The device
// lists bound the wavefront to 48 diagonals of at most 768 jobs.
static void tileGrid(U cols,U rows,U height,bool balanced,U& tc,U& tr){
    tc=std::min(cols,8u);tr=std::min(rows,8u);
    if(!balanced)return;
    U best[5]={~0u,~0u,~0u,~0u,~0u};
    for(U c=1;c<=std::min(cols,8u);c++)for(U r=1;r<=std::min(64/c,rows);r++){
        U w=(cols+c-1)/c,h=(rows+r-1)/r,diag=(height%16?8:4)*w+4*h-1;
        if(diag>48 || c*r*4*h>768)continue;
        U key[5]={64-c*r,w*h,diag,w*h-(cols/c)*(rows/r),c>r?c-r:r-c};
        if(std::lexicographical_compare(key,key+5,best,best+5)){std::copy(key,key+5,best);tc=c;tr=r;}
    }
}
struct FileCloser{void operator()(FILE* f)const{if(f)std::fclose(f);}};
static fs::path assetRoot(bool v2){
    // Select a complete shader/table pair from the same installation.
    if(const char* root=std::getenv("SOLO_DIR");root && *root)return root;
    if(fs::exists(v2?"build/solo_v2.spv":"build/solo.spv") &&
       fs::exists(v2?"build/av1_tables_v2.bin":"build/av1_tables.bin"))return ".";
#ifdef _WIN32
    char path[32768];
    DWORD len=GetModuleFileNameA(nullptr,path,sizeof path);
    if(len && len<sizeof path)return fs::path(std::string(path,len)).parent_path().parent_path();
#elif defined(__linux__)
    std::error_code error;
    auto exe=fs::read_symlink("/proc/self/exe",error);
    if(!error)return exe.parent_path().parent_path();
#endif
    return ".";
}
std::vector<U> readWords(const fs::path& path){
    std::ifstream f(path,std::ios::binary|std::ios::ate);
    if(!f)throw std::runtime_error("cannot read "+path.string()+" (check SOLO_DIR)");
    auto size=f.tellg();need(size>0 && size%4==0,"input binary");
    std::vector<U> v(size_t(size)/4);
    f.seekg(0);need(bool(f.read(reinterpret_cast<char*>(v.data()),size)),"short binary");
    return v;
}
struct Solo{
    VkInstance instance{};VkPhysicalDevice gpu{};VkDevice dev{};VkQueue queue{};
    // 0 transport, 1 scratch, 2 input; 3 and 4 repeat 0 and 2 for a second
    // frame in flight.
    VkBuffer buf[5]{};VkDeviceMemory mem[5]{};
    // A frame may be submitted while its predecessor is still running. Only
    // the GPU sees shared state, and barriers order it across submissions.
    struct Slot{
        VkBuffer transport{},source{};U *host=nullptr;VkCommandPool pool{};VkCommandBuffer cmd{};
        VkFence fence{};VkDescriptorSet set{};U frame=0,count=0,jobs=0,queueLimit=0;bool detail=false;
    } slots[2];
    U depth=1;
    SoloFormat fmt;
    bool p010=false;
    // Optional input upload buffer (write-combined system memory or
    // host-visible VRAM); output readback stays in HOST_CACHED buf[0].
    VkBuffer bufIn{};VkDeviceMemory memIn{};U *inHost=nullptr;bool inBound=false;
    const char *inputMode="cached";
    SoloAccel accel;bool useDot=false;
    U rangeCoop=0,subgroupSize=0;
    VkDescriptorPool dp{};VkDescriptorSetLayout dl{};
    VkPipelineLayout pl{};VkPipeline pipes[23]{};VkShaderModule module{};
    VkQueryPool queries{};
    double tickMs=0,stageMs[10]{},filterMs[3]{},partMs[5]{};
    // SOLO_PROFILE=2 also isolates the passes inside "dct" with barriers.
    bool detail=false;
    uint64_t mask=0;
    // The shader sees the low word as push and specialization constants and the
    // high word (Phase 11 onwards) only as a specialization constant.
    U lanes=1,flags=0,flagsHigh=0,kbps=0,txRatio=6;
    // Reference-plane parity: the plane holding LAST before the next frame.
    // It flips after every frame that refreshes LAST, but not after a hidden
    // alt-ref frame (which only refreshes GOLDEN).
    U surfaceBit=1;
    uint64_t flagMask()const{return uint64_t(flagsHigh)<<32|flags;}
    bool directInput=false;
    // Match the 512 tile regions, two I420 references and control
    // lists in solo.comp. Offsets and lengths below are uint32 words.
    static constexpr U CTRL=46080*512+2*(1920*1088*3/8),STAT=817000;
    static_assert(CTRL+64+3*512 <= (96u<<18));
    U *host=nullptr;
    static constexpr U SRC=32768,OBU=840000,RECON=1500000;
    ~Solo(){
        if(dev){
            vkDeviceWaitIdle(dev);
            vkDestroyQueryPool(dev,queries,nullptr);
            if(host)vkUnmapMemory(dev,mem[0]);
            if(slots[1].host)vkUnmapMemory(dev,mem[3]);
            if(inHost)vkUnmapMemory(dev,memIn);
            vkDestroyBuffer(dev,bufIn,nullptr);vkFreeMemory(dev,memIn,nullptr);
            for(auto& s:slots){vkDestroyCommandPool(dev,s.pool,nullptr);vkDestroyFence(dev,s.fence,nullptr);}
            for(auto pipe:pipes)vkDestroyPipeline(dev,pipe,nullptr);
            vkDestroyPipelineCache(dev,cache,nullptr);
            vkDestroyShaderModule(dev,module,nullptr);
            vkDestroyPipelineLayout(dev,pl,nullptr);vkDestroyDescriptorPool(dev,dp,nullptr);
            vkDestroyDescriptorSetLayout(dev,dl,nullptr);
            for(int i=0;i<5;i++){vkDestroyBuffer(dev,buf[i],nullptr);vkFreeMemory(dev,mem[i],nullptr);}
            vkDestroyDevice(dev,nullptr);
        }
        if(instance)vkDestroyInstance(instance,nullptr);
    }
    // A cache is optional. Reject stale driver UUIDs, truncated files and
    // corrupt payloads before passing any bytes to the driver.
    static uint64_t fingerprint(const void *data,size_t size){
        auto bytes=static_cast<const unsigned char*>(data);
        uint64_t h=14695981039346656037ULL;
        for(size_t i=0;i<size;i++)h=(h^bytes[i])*1099511628211ULL;
        return h;
    }
    VkPipelineCache cache{};
    fs::path assetDir;
    std::string cachePath;
    uint64_t loadedHash=0;
    void openCache(const VkPhysicalDeviceProperties& props,const std::vector<U>& shader){
        char name[160];
        std::snprintf(name,sizeof name,"solo-%04x-%04x-%016llx-%llu.cache",props.vendorID,props.deviceID,
                      static_cast<unsigned long long>(fingerprint(shader.data(),shader.size()*4)^(fmt.extended()?fmt.spec():0u)),
                      static_cast<unsigned long long>(flagMask()));
        cachePath=(assetDir/name).string();
        std::ifstream f(cachePath,std::ios::binary|std::ios::ate);
        auto size=f.tellg();
        std::vector<char> data;
        VkPipelineCacheCreateInfo info{};info.sType=VK_STRUCTURE_TYPE_PIPELINE_CACHE_CREATE_INFO;
        if(size>=40 && size<=64*1024*1024){
            data.resize(size_t(size)-8);
            uint64_t hash;
            f.seekg(0);
            if(f.read(reinterpret_cast<char*>(&hash),8) && f.read(data.data(),data.size()) &&
               fingerprint(data.data(),data.size())==hash){
                U header[4];std::memcpy(header,data.data(),16);
                if(header[0]==32 && header[1]==VK_PIPELINE_CACHE_HEADER_VERSION_ONE &&
                   header[2]==props.vendorID && header[3]==props.deviceID &&
                   !std::memcmp(data.data()+16,props.pipelineCacheUUID,VK_UUID_SIZE)){
                    loadedHash=hash;info.initialDataSize=data.size();info.pInitialData=data.data();
                }
            }
        }
        if(vkCreatePipelineCache(dev,&info,nullptr,&cache)!=VK_SUCCESS){
            info.initialDataSize=0;info.pInitialData=nullptr;
            check(vkCreatePipelineCache(dev,&info,nullptr,&cache));
        }
    }
    void saveCache(){
        size_t size=0;
        if(vkGetPipelineCacheData(dev,cache,&size,nullptr)!=VK_SUCCESS || !size || size>(64u<<20))return;
        std::vector<char> data(size);
        if(vkGetPipelineCacheData(dev,cache,&size,data.data())!=VK_SUCCESS)return;
        auto hash=fingerprint(data.data(),size);
        if(hash==loadedHash)return;
        std::ofstream f(cachePath,std::ios::binary);
        f.write(reinterpret_cast<const char*>(&hash),8).write(data.data(),size);
    }
    void start(U index){
        VkApplicationInfo app{};app.sType=VK_STRUCTURE_TYPE_APPLICATION_INFO;app.apiVersion=SoloAccel::apiVersion();
        VkInstanceCreateInfo ci{};ci.sType=VK_STRUCTURE_TYPE_INSTANCE_CREATE_INFO;ci.pApplicationInfo=&app;
        check(vkCreateInstance(&ci,nullptr,&instance));
        U count=0;check(vkEnumeratePhysicalDevices(instance,&count,nullptr));need(index<count,"adapter");
        std::vector<VkPhysicalDevice> g(count);check(vkEnumeratePhysicalDevices(instance,&count,g.data()));
        gpu=g[index];VkPhysicalDeviceProperties props;vkGetPhysicalDeviceProperties(gpu,&props);
        std::fprintf(stderr,"device=%s id=%x:%x\n",props.deviceName,props.vendorID,props.deviceID);
        vkGetPhysicalDeviceQueueFamilyProperties(gpu,&count,nullptr);
        std::vector<VkQueueFamilyProperties> list(count);vkGetPhysicalDeviceQueueFamilyProperties(gpu,&count,list.data());
        // The graphics family schedules the frame chain slightly faster than
        // the dedicated compute family (bit-exact, about +1.7% on NAVI24),
        // so it is the default; SOLO_QUEUE=compute forces the async family.
        std::string queueMode=std::getenv("SOLO_QUEUE")?std::getenv("SOLO_QUEUE"):"auto";
        need(queueMode=="auto" || queueMode=="compute" || queueMode=="graphics","SOLO_QUEUE must be auto, compute or graphics");
        const bool profiling=std::getenv("SOLO_PROFILE")!=nullptr;
        auto usable=[&](U f){return (list[f].queueFlags&VK_QUEUE_COMPUTE_BIT) && (!profiling || list[f].timestampValidBits>0);};
        U family=count;
        for(int pass=0;pass<3 && family==count;pass++)for(U f=0;f<count;f++){
            bool graphics=list[f].queueFlags&VK_QUEUE_GRAPHICS_BIT;
            bool wanted=pass==2 || (pass==0?(queueMode=="compute"?!graphics:graphics):(queueMode=="compute"?graphics:!graphics));
            if(usable(f) && wanted){family=f;break;}
        }
        need(family<count,"compute queue");
        std::fprintf(stderr,"queue_family=%u queue_type=%s\n",family,(list[family].queueFlags&VK_QUEUE_GRAPHICS_BIT)?"graphics":"compute");
        fmt.set(std::getenv("SOLO_BIT_DEPTH")?U(std::stoul(std::getenv("SOLO_BIT_DEPTH"))):8,
                std::getenv("SOLO_CHROMA")?U(std::stoul(std::getenv("SOLO_CHROMA"))):420);
        if(const char *arg=std::getenv("SOLO_P010")){
            need(!std::strcmp(arg,"0") || !std::strcmp(arg,"1"),"SOLO_P010 must be 0 or 1");
            p010=arg[0]=='1';
            if(p010){
                need(fmt.chroma==420 && (fmt.depth==10 || !std::getenv("SOLO_BIT_DEPTH")),"P010 requires 10-bit 420");
                fmt.depth=10;
            }
        }
        if(fmt.extended()){flags=4061626279u;flagsHigh=1;}
        if(const char *arg=std::getenv("SOLO_FLAGS")){
            const unsigned long long value=std::stoull(arg);
            flags=U(value);flagsHigh=U(value>>32);
        }
        if(const char *arg=std::getenv("SOLO_KBPS"))kbps=std::stoul(arg);
        need(!fmt.extended() || ((flags&3584)==3584 && !(flags&8388608) && !(flagsHigh&8)), "extended formats require a filtered single-reference v2 preset");
        need(!(flags&65536) || (flags&2048),"GOLDEN requires filtered reference output");
        need((!(flags&(1u<<28)) || (flags&1024)) && (!(flags&8388608) || (flags&65536)), "compound requires GOLDEN");
        need(!(flags>>25) || ((flags&(1u<<25)) && (flags&491431)==491431 && !(flags&4194304)), "v2 requires Phase 5 base");
        need(!(flags&(1u<<28)) || (flags&(1u<<25)), "balanced tiles require Jev v2");
        need(!(flags&(1u<<29)) || (flags&(1u<<25)), "Phase 8B requires Jev v2");
        need(!(flags&(1u<<30)) || (flags&(1u<<29)), "Phase 9 requires Phase 8B");
        need(!(flags&(1u<<31)) || (flags&~226492504u)==4061626279u, "Phase 10 requires the exact Phase 9 base");
        need(!flagsHigh || ((flagsHigh&~65534u)==1 && (flags&~226492504u)==4061626279u), "Phase 11 requires the exact Phase 10 base");
        need(!(flags&(1u<<27)) || !(flags&16777216), "choose one TX set");
        if((flags&16777216) && !(flags>>25)){
            if(const char *arg=std::getenv("SOLO_TX_RATIO"))txRatio=std::stoul(arg);
            need(txRatio>=2 && txRatio<=64,"TX energy ratio must be 2..64");
        }
        U jev=(flags>>19)&15;
        need(!jev || ((jev==1 || jev==2 || jev==4 || jev==8) && (flags&523264)==(491431&523264)), "Jev requires Phase 5 base and one mode");
        need( (flags<16384 || (flags&1024)) && (!(flags&256) || (flags&1)) && (!(flags&256) || (flags&128)) && (!(flags&24) || (flags&1)) && kbps<=100000,"unsupported flags or rate");
        lanes=props.vendorID==0x1002 && !(flags&1024)?16:1;
        if(const char* arg=std::getenv("SOLO_LANES"))lanes=std::stoul(arg);
        need(lanes>=1 && lanes<=64,"range lane count");
        VkPhysicalDeviceSubgroupProperties sub{};sub.sType=VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_SUBGROUP_PROPERTIES;
        if(props.apiVersion>=VK_API_VERSION_1_1){
            VkPhysicalDeviceProperties2 p2{};p2.sType=VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_PROPERTIES_2;p2.pNext=&sub;
            vkGetPhysicalDeviceProperties2(gpu,&p2);
        }
        subgroupSize=sub.subgroupSize;
        // The pipelined range stage runs four subgroups: coder, two CDF
        // adapters and the tape fetcher, plus the range follower in Phase 11.
        // Workgroup = that many times the reported size;
        // the shader follows the compiled subgroups and falls back itself.
        const U rangeRoles=(flagsHigh&1)?((flagsHigh&8192u)?7u:5u):4;
        const bool coopOk=(flags&1024) && lanes==1 && subgroupSize>=16 && subgroupSize<=64 &&
            (sub.supportedStages&VK_SHADER_STAGE_COMPUTE_BIT) && (sub.supportedOperations&VK_SUBGROUP_FEATURE_BASIC_BIT) &&
            rangeRoles*subgroupSize<=props.limits.maxComputeWorkGroupSize[0] && rangeRoles*subgroupSize<=props.limits.maxComputeWorkGroupInvocations;
        bool coop=coopOk && props.deviceType!=VK_PHYSICAL_DEVICE_TYPE_INTEGRATED_GPU;
        if(const char* arg=std::getenv("SOLO_RANGE_COOP")){
            need(!std::strcmp(arg,"0") || !std::strcmp(arg,"1"),"SOLO_RANGE_COOP must be 0 or 1");
            coop=arg[0]=='1' && coopOk;
            // A forced request falls back to the single-lane coder; both are bit-exact.
            if(arg[0]=='1' && !coopOk)std::fprintf(stderr,"range_coop unavailable (needs v2, one lane, 16..64-wide subgroups)\n");
        }
        rangeCoop=coop?subgroupSize:0;
        // Speed experiment: narrower role slices let more range workgroups
        // share a CU. Only the lanes per role change; the roles are derived
        // from the local index, no subgroup builtins are involved.
        if(rangeCoop)if(const char* arg=std::getenv("SOLO_COOP_WIDTH")){
            const U width=std::stoul(arg);
            need(width==16 || width==32 || width==64,"SOLO_COOP_WIDTH must be 16, 32 or 64");
            rangeCoop=width;
        }
        float priority=1;
        VkDeviceQueueCreateInfo qi{};qi.sType=VK_STRUCTURE_TYPE_DEVICE_QUEUE_CREATE_INFO;
        qi.queueFamilyIndex=family;qi.queueCount=1;qi.pQueuePriorities=&priority;
        VkDeviceCreateInfo di{};di.sType=VK_STRUCTURE_TYPE_DEVICE_CREATE_INFO;di.queueCreateInfoCount=1;di.pQueueCreateInfos=&qi;
        // Optional speedups. The Vulkan 1.1 shader is the bit-exact fallback.
        accel.probe(instance,gpu,props.apiVersion);
        const int wantDot=SoloAccel::choice("SOLO_DP4A"),wantMatrix=SoloAccel::choice("SOLO_COOPMAT");
        useDot=!fmt.extended() && (flags&1024) && accel.useDot(wantDot);
        if(wantDot==1 && !useDot)std::fprintf(stderr,"SOLO_DP4A=1 unavailable, using the scalar shader\n");
        if(wantMatrix==1)std::fprintf(stderr,"SOLO_COOPMAT=1 ignored: no cooperative-matrix kernel beat the scalar shader\n");
        VkPhysicalDeviceVulkan13Features f13{};f13.sType=VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_VULKAN_1_3_FEATURES;
        // SPIR-V 1.6 declares workgroup sizes with LocalSizeId, which needs maintenance4.
        f13.shaderIntegerDotProduct=useDot;f13.maintenance4=useDot;
        if(accel.vulkan13)di.pNext=&f13;
        check(vkCreateDevice(gpu,&di,nullptr,&dev));vkGetDeviceQueue(dev,family,0,&queue);
        const U scratchMiB=fmt.extended()?328u:(flags&65536)?131u:(flags&1024)?128u:96u;
        need(props.limits.maxStorageBufferRange>=(scratchMiB<<20),"insufficient device buffer range");
        if(const char *arg=std::getenv("SOLO_PROFILE")){
            detail=!std::strcmp(arg,"2");
            U valid=list[family].timestampValidBits;
            need(valid>0,"timestamps unsupported");
            mask=~uint64_t(0)>>(64-valid);
            tickMs=props.limits.timestampPeriod*1e-6;
            VkQueryPoolCreateInfo pool{};pool.sType=VK_STRUCTURE_TYPE_QUERY_POOL_CREATE_INFO;
            pool.queryType=VK_QUERY_TYPE_TIMESTAMP;pool.queryCount=20;
            check(vkCreateQueryPool(dev,&pool,nullptr,&queries));
        }
        VkDescriptorSetLayoutBinding binding[3]{};
        VkDescriptorBufferInfo infos[3]{};
        VkPhysicalDeviceMemoryProperties memory;vkGetPhysicalDeviceMemoryProperties(gpu,&memory);
        std::string mode=std::getenv("SOLO_INPUT_MODE")?std::getenv("SOLO_INPUT_MODE"):"auto";
        need(mode=="auto" || mode=="cached" || mode=="wc" || mode=="rebar","SOLO_INPUT_MODE must be auto, cached, wc or rebar");
        // Measured: fread into HOST_CACHED memory plus a GPU copy beat both
        // write-combined staging and host-visible VRAM on discrete and UMA.
        if(mode=="auto")mode="cached";
        // Two frames in flight hide file reads and submission gaps. Profiling
        // keeps one so that stage times stay separate.
        if((flags&1024) && mode=="cached" && !queries)depth=2;
        if(const char* arg=std::getenv("SOLO_INFLIGHT")){
            need(!std::strcmp(arg,"1") || !std::strcmp(arg,"2"),"SOLO_INFLIGHT must be 1 or 2");
            if(arg[0]=='1')depth=1;
        }
        for(U n=0;n<(depth==2?5u:3u);n++){
            const U i=n<3?n:n==3?0:2;
            VkBufferCreateInfo bi{};bi.sType=VK_STRUCTURE_TYPE_BUFFER_CREATE_INFO;
            bi.size=(i==0?fmt.transportMiB():i==1?scratchMiB:fmt.inputMiB())<<20;
            bi.usage=VK_BUFFER_USAGE_STORAGE_BUFFER_BIT|(i==0?VK_BUFFER_USAGE_TRANSFER_SRC_BIT:
                i==1?VK_BUFFER_USAGE_INDIRECT_BUFFER_BIT:VK_BUFFER_USAGE_TRANSFER_DST_BIT);
            check(vkCreateBuffer(dev,&bi,nullptr,&buf[n]));
            VkMemoryRequirements req;vkGetBufferMemoryRequirements(dev,buf[n],&req);
            VkMemoryAllocateInfo ai{};ai.sType=VK_STRUCTURE_TYPE_MEMORY_ALLOCATE_INFO;ai.allocationSize=req.size;
            U required=i?VK_MEMORY_PROPERTY_DEVICE_LOCAL_BIT:VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT|VK_MEMORY_PROPERTY_HOST_COHERENT_BIT;
            U k=0;while(k<memory.memoryTypeCount && (!(req.memoryTypeBits&(1u<<k)) ||
                (memory.memoryTypes[k].propertyFlags&required)!=required))k++;
            need(k<memory.memoryTypeCount,"memory type");
            if(i==0 && !std::getenv("SOLO_UNCACHED")){
                U wanted=required|VK_MEMORY_PROPERTY_HOST_CACHED_BIT;
                for(U j=0;j<memory.memoryTypeCount;j++)
                    if((req.memoryTypeBits&(1u<<j)) && (memory.memoryTypes[j].propertyFlags&wanted)==wanted){k=j;break;}
            }
            ai.memoryTypeIndex=k;
            check(vkAllocateMemory(dev,&ai,nullptr,&mem[n]));check(vkBindBufferMemory(dev,buf[n],mem[n],0));
            if(n>2)continue;
            infos[i]={buf[i],0,bi.size};binding[i]={i,VK_DESCRIPTOR_TYPE_STORAGE_BUFFER,1,VK_SHADER_STAGE_COMPUTE_BIT,nullptr};
        }
        for(U k=0;k<depth;k++){
            check(vkMapMemory(dev,mem[3*k],0,VK_WHOLE_SIZE,0,reinterpret_cast<void**>(&slots[k].host)));
            slots[k].transport=buf[3*k];slots[k].source=buf[2+2*k];
        }
        host=slots[0].host;
        // On UMA the coherent transport buffer is already readable by
        // compute. Binding 2 aliases only the immutable tables/input range.
        const bool uma=props.deviceType==VK_PHYSICAL_DEVICE_TYPE_INTEGRATED_GPU;
        auto findType=[&](U bits,U required,U avoid)->U{
            for(U j=0;j<memory.memoryTypeCount;j++){
                U f=memory.memoryTypes[j].propertyFlags;
                if((bits&(1u<<j)) && (f&required)==required && !(f&avoid))return j;
            }
            return ~0u;
        };
        directInput=(flags&1024) && uma && mode=="cached" && !std::getenv("SOLO_STAGE_INPUT");
        if(mode!="cached"){
            VkBufferCreateInfo bi{};bi.sType=VK_STRUCTURE_TYPE_BUFFER_CREATE_INFO;bi.size=fmt.inputMiB()<<20;
            bi.usage=VK_BUFFER_USAGE_STORAGE_BUFFER_BIT|VK_BUFFER_USAGE_TRANSFER_SRC_BIT;
            check(vkCreateBuffer(dev,&bi,nullptr,&bufIn));
            VkMemoryRequirements req;vkGetBufferMemoryRequirements(dev,bufIn,&req);
            const U visible=VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT|VK_MEMORY_PROPERTY_HOST_COHERENT_BIT;
            U k=~0u;
            if(mode=="rebar"){
                k=findType(req.memoryTypeBits,visible|VK_MEMORY_PROPERTY_DEVICE_LOCAL_BIT,VK_MEMORY_PROPERTY_HOST_CACHED_BIT);
                if(k==~0u)k=findType(req.memoryTypeBits,visible|VK_MEMORY_PROPERTY_DEVICE_LOCAL_BIT,0);
                if(k==~0u)mode="wc";
            }
            if(mode=="wc"){
                k=findType(req.memoryTypeBits,visible,VK_MEMORY_PROPERTY_HOST_CACHED_BIT|(uma?0:VK_MEMORY_PROPERTY_DEVICE_LOCAL_BIT));
                if(k==~0u)k=findType(req.memoryTypeBits,visible,VK_MEMORY_PROPERTY_HOST_CACHED_BIT);
                if(k==~0u)k=findType(req.memoryTypeBits,visible,0);
            }
            need(k!=~0u,"input memory type");
            VkMemoryAllocateInfo ai{};ai.sType=VK_STRUCTURE_TYPE_MEMORY_ALLOCATE_INFO;ai.allocationSize=req.size;ai.memoryTypeIndex=k;
            if(vkAllocateMemory(dev,&ai,nullptr,&memIn)!=VK_SUCCESS){
                // Small BAR windows can be exhausted; fall back to system memory.
                need(mode=="rebar","input memory");
                mode="wc";
                k=findType(req.memoryTypeBits,visible,VK_MEMORY_PROPERTY_HOST_CACHED_BIT|VK_MEMORY_PROPERTY_DEVICE_LOCAL_BIT);
                need(k!=~0u,"input memory type");
                ai.memoryTypeIndex=k;check(vkAllocateMemory(dev,&ai,nullptr,&memIn));
            }
            check(vkBindBufferMemory(dev,bufIn,memIn,0));
            check(vkMapMemory(dev,memIn,0,VK_WHOLE_SIZE,0,reinterpret_cast<void**>(&inHost)));
            // Host-visible VRAM is read by compute directly; no per-frame copy.
            inBound=mode=="rebar";
            if(inBound)infos[2]={bufIn,0,fmt.inputMiB()<<20};
        }
        inputMode=directInput?"direct":mode=="cached"?"cached":mode=="wc"?"wc":"rebar";
        std::fprintf(stderr,"input_mode=%s\n",inputMode);
        assetDir=assetRoot(flags&1024)/"build";
        auto tbl=readWords(assetDir/(fmt.extended()?"av1_tables_v2_ext.bin":(flags&1024)?"av1_tables_v2.bin":"av1_tables.bin"));need(tbl.size()<SRC,"table overflow");
        for(U k=0;k<depth;k++)std::copy(tbl.begin(),tbl.end(),slots[k].host);
        if(inHost)std::copy(tbl.begin(),tbl.end(),inHost);
        VkDescriptorSetLayoutCreateInfo li{};li.sType=VK_STRUCTURE_TYPE_DESCRIPTOR_SET_LAYOUT_CREATE_INFO;
        li.bindingCount=3;li.pBindings=binding;check(vkCreateDescriptorSetLayout(dev,&li,nullptr,&dl));
        VkDescriptorPoolSize ps{VK_DESCRIPTOR_TYPE_STORAGE_BUFFER,3*depth};
        VkDescriptorPoolCreateInfo pi{};pi.sType=VK_STRUCTURE_TYPE_DESCRIPTOR_POOL_CREATE_INFO;
        pi.maxSets=depth;pi.poolSizeCount=1;pi.pPoolSizes=&ps;check(vkCreateDescriptorPool(dev,&pi,nullptr,&dp));
        VkDescriptorSetAllocateInfo dai{};dai.sType=VK_STRUCTURE_TYPE_DESCRIPTOR_SET_ALLOCATE_INFO;
        dai.descriptorPool=dp;dai.descriptorSetCount=1;dai.pSetLayouts=&dl;
        VkWriteDescriptorSet wr{};wr.sType=VK_STRUCTURE_TYPE_WRITE_DESCRIPTOR_SET;
        wr.descriptorCount=3;wr.descriptorType=VK_DESCRIPTOR_TYPE_STORAGE_BUFFER;wr.pBufferInfo=infos;
        for(U k=0;k<depth;k++){
            check(vkAllocateDescriptorSets(dev,&dai,&slots[k].set));
            infos[0].buffer=slots[k].transport;
            if(!inBound)infos[2]={directInput?slots[k].transport:slots[k].source,0,fmt.inputMiB()<<20};
            wr.dstSet=slots[k].set;
            vkUpdateDescriptorSets(dev,1,&wr,0,nullptr);
        }
        VkPushConstantRange range{VK_SHADER_STAGE_COMPUTE_BIT,0,52};
        VkPipelineLayoutCreateInfo lo{};lo.sType=VK_STRUCTURE_TYPE_PIPELINE_LAYOUT_CREATE_INFO;
        lo.setLayoutCount=1;lo.pSetLayouts=&dl;lo.pushConstantRangeCount=1;lo.pPushConstantRanges=&range;
        check(vkCreatePipelineLayout(dev,&lo,nullptr,&pl));
        if(useDot && !std::filesystem::is_regular_file(assetDir/"solo_v2_dp4a.spv")){
            need(wantDot<1,"solo_v2_dp4a.spv is missing");
            useDot=false;
        }
        std::fprintf(stderr,"dp4a=%d coopmat=0 matrix_shape=%ux%ux%u\n",int(useDot),accel.matrix[0],accel.matrix[1],accel.matrix[2]);
        auto shader=readWords(assetDir/(fmt.extended()?"solo_v2_ext.spv":useDot?"solo_v2_dp4a.spv":(flags&1024)?"solo_v2.spv":"solo.spv"));
        openCache(props,shader);
        VkShaderModuleCreateInfo mi{};mi.sType=VK_STRUCTURE_TYPE_SHADER_MODULE_CREATE_INFO;mi.codeSize=shader.size()*4;mi.pCode=shader.data();
        check(vkCreateShaderModule(dev,&mi,nullptr,&module));
        VkComputePipelineCreateInfo cp{};cp.sType=VK_STRUCTURE_TYPE_COMPUTE_PIPELINE_CREATE_INFO;
        cp.layout=pl;cp.stage.sType=VK_STRUCTURE_TYPE_PIPELINE_SHADER_STAGE_CREATE_INFO;
        cp.stage.stage=VK_SHADER_STAGE_COMPUTE_BIT;cp.stage.module=module;cp.stage.pName="main";
        // Specialize per stage so that the entropy coder's register pressure
        // does not constrain transform and motion workgroups on small GPUs.
        VkSpecializationMapEntry fields[]={{0,0,sizeof(U)},{1,sizeof(U),sizeof(U)},{2,2*sizeof(U),sizeof(U)},{3,3*sizeof(U),sizeof(U)},{4,4*sizeof(U),sizeof(U)},{5,5*sizeof(U),sizeof(U)},{6,6*sizeof(U),sizeof(U)},{7,7*sizeof(U),sizeof(U)},{8,8*sizeof(U),sizeof(U)},{9,9*sizeof(U),sizeof(U)},{10,10*sizeof(U),sizeof(U)},{11,11*sizeof(U),sizeof(U)}};
        // Generator appends the packed bank size for LDS specialization.
        U bankWords=(flags&1024)?tbl.back():0;
        need(!(flags&1024) || (bankWords>0 && bankWords<=2048),"invalid CDF size");
        U cacheLanes=(flags&1024)?(lanes*bankWords*4+2048<=props.limits.maxComputeSharedMemorySize?lanes:0):U(lanes==1);
        if(flags&1024)std::fprintf(stderr,"lanes=%u cacheCDF=%u bank=%u shared=%u subgroup=%u range_coop=%u\n",lanes,cacheLanes,bankWords,props.limits.maxComputeSharedMemorySize,subgroupSize,rangeCoop);
        U rangeGroup=32;
        if(flags&1024)if(const char* arg=std::getenv("SOLO_RANGE_GROUP"))rangeGroup=std::stoul(arg);
        need(rangeGroup==32 || rangeGroup==64,"range group size");
        U txGroup=64;
        if(const char* arg=std::getenv("SOLO_TX_GROUP"))txGroup=std::stoul(arg);
        need(txGroup==32 || txGroup==64,"transform group");
        U values[]={0,flags&512u,cacheLanes,64,flags&65536u,flags&8388608u,(flags&(1u<<27))?2u:U(bool(flags&16777216u)),(flags>>25)&7u,rangeCoop,flags,flagsHigh,fmt.spec()};
        VkSpecializationInfo spec{fmt.extended()?12u:(flags&1024)?11u:3u,fields,fmt.extended()?sizeof values:(flags&1024)?11*sizeof(U):3*sizeof(U),values};
        cp.stage.pSpecializationInfo=&spec;
        for(U i=0;i<((flags&1024)?23u:10u);i++){
            if(i>=10 && i<=12 && !(flags&2048))continue;
            if((i==20 || i==22) && !(flagsHigh&1))continue;
            if(i==21 && !(flags&4194304))continue;
            if(i==15 && !(flags&393216))continue;
            if((i==16 || i==18) && !(flags&262144))continue;
            if((i==17 || i==19) && !(flags&131072))continue;
            values[0]=i;
            values[3]=i==3?(rangeCoop?rangeRoles*rangeCoop:std::max(rangeGroup,lanes)):i==12?(subgroupSize>=64u?64u:32u):(i==0 || i==13 || i==14 || i==18)?txGroup:64u;
            check(vkCreateComputePipelines(dev,cache,1,&cp,nullptr,&pipes[i]));
        }
        saveCache();
        for(U k=0;k<depth;k++){
            Slot& s=slots[k];
            VkCommandPoolCreateInfo poolInfo{};poolInfo.sType=VK_STRUCTURE_TYPE_COMMAND_POOL_CREATE_INFO;
            poolInfo.flags=VK_COMMAND_POOL_CREATE_RESET_COMMAND_BUFFER_BIT;poolInfo.queueFamilyIndex=family;
            check(vkCreateCommandPool(dev,&poolInfo,nullptr,&s.pool));
            VkCommandBufferAllocateInfo ca{};ca.sType=VK_STRUCTURE_TYPE_COMMAND_BUFFER_ALLOCATE_INFO;
            ca.commandPool=s.pool;ca.commandBufferCount=1;check(vkAllocateCommandBuffers(dev,&ca,&s.cmd));
            VkFenceCreateInfo fi{};fi.sType=VK_STRUCTURE_TYPE_FENCE_CREATE_INFO;check(vkCreateFence(dev,&fi,nullptr,&s.fence));
            VkCommandBufferBeginInfo begin{};begin.sType=VK_STRUCTURE_TYPE_COMMAND_BUFFER_BEGIN_INFO;
            check(vkBeginCommandBuffer(s.cmd,&begin));
            VkBufferCopy upload{0,0,tbl.size()*4};
            if(!directInput && !inBound)vkCmdCopyBuffer(s.cmd,s.transport,s.source,1,&upload);
            VkMemoryBarrier barrier{};barrier.sType=VK_STRUCTURE_TYPE_MEMORY_BARRIER;
            barrier.srcAccessMask=VK_ACCESS_TRANSFER_WRITE_BIT;barrier.dstAccessMask=VK_ACCESS_SHADER_READ_BIT;
            vkCmdPipelineBarrier(s.cmd,VK_PIPELINE_STAGE_TRANSFER_BIT,VK_PIPELINE_STAGE_COMPUTE_SHADER_BIT,
                                 0,1,&barrier,0,nullptr,0,nullptr);
            submit(s);wait(s);
        }
    }
    U *input(U k)const{return inHost?inHost:slots[k].host;}
    void submit(Slot& s){
        check(vkEndCommandBuffer(s.cmd));check(vkResetFences(dev,1,&s.fence));
        VkSubmitInfo sub{};sub.sType=VK_STRUCTURE_TYPE_SUBMIT_INFO;sub.commandBufferCount=1;sub.pCommandBuffers=&s.cmd;
        check(vkQueueSubmit(queue,1,&sub,s.fence));
    }
    void wait(Slot& s){check(vkWaitForFences(dev,1,&s.fence,VK_TRUE,10000000000ULL));}
    void send(U slot,U w,U height,U frame,U q,U limit,U trace,U gop,U zone,bool hidden=false,U parity=0){
        if(height&7){
            fmt.pad(reinterpret_cast<uint8_t*>(input(slot)+fmt.source()),w,height);
            limit|=(8-(height&7))<<8;
            height=(height+7)&~7u;
        }
        Slot& s=slots[slot];
        const VkCommandBuffer cmd=s.cmd;
        const bool v2=(flags&1024)!=0;
        U cols=w/64,rows=(height+63)/64,blocks=cols*rows;
        U tc,tr;tileGrid(cols,rows,height,flags&(1u<<28),tc,tr);
        if(const char* arg=std::getenv("SOLO_TILES")){
            U c=0,r=0;
            need(std::sscanf(arg,"%u,%u",&c,&r)==2 && c>=1 && c<=cols && r>=1 && r<=rows && c*r<=64,
                "SOLO_TILES must be c,r with c<=cols r<=rows c*r<=64");
            tc=c;tr=r;
        }
        const U tw=(cols+tc-1)/tc,th=(rows+tr-1)/tr;
        U count=v2?tc*tr:blocks;
        need(cols/tc<256 && rows/tr<256,"frame too large for the tile grid");
        constexpr U ctrlV2=34816*64;
        const bool wide=flags&131072,split=(flags&262144) && frame%gop!=0;
        U jobs=w/16*(height/16)+w/8*((height/8)%2);
        U syntaxJobs=split?w/8*(height/8):jobs;
        check(vkResetCommandBuffer(cmd,0));VkCommandBufferBeginInfo bi{};bi.sType=VK_STRUCTURE_TYPE_COMMAND_BUFFER_BEGIN_INFO;
        check(vkBeginCommandBuffer(cmd,&bi));
        vkCmdBindDescriptorSets(cmd,VK_PIPELINE_BIND_POINT_COMPUTE,pl,0,1,&s.set,0,nullptr);
        if(queries){
            vkCmdResetQueryPool(cmd,queries,0,20);
            vkCmdWriteTimestamp(cmd,VK_PIPELINE_STAGE_BOTTOM_OF_PIPE_BIT,queries,0);
        }
        VkBufferCopy upload{4*fmt.source(),4*fmt.source(),fmt.bytes(w,height)};
        if(!directInput && !inBound)vkCmdCopyBuffer(cmd,inHost?bufIn:s.transport,s.source,1,&upload);
        for(U stage=0;stage<10;stage++){
            constexpr U order[]={7,6,8,9,0,1,2,3,4,5};U i=order[stage];
            VkMemoryBarrier b{};b.sType=VK_STRUCTURE_TYPE_MEMORY_BARRIER;
            const bool intraP=v2 && (flags&4096) && frame%gop!=0 && i==0;
            const bool indirect=intraP || (!v2 && (i==8 || (i==9 && (flags&256))) && (flags&32));
            // Setup also reads rate-control state written by the preceding frame.
            b.srcAccessMask=VK_ACCESS_SHADER_WRITE_BIT|(stage?0:VK_ACCESS_TRANSFER_WRITE_BIT);
            b.dstAccessMask=VK_ACCESS_SHADER_READ_BIT|VK_ACCESS_SHADER_WRITE_BIT|
                (indirect?VK_ACCESS_INDIRECT_COMMAND_READ_BIT:0);
            vkCmdPipelineBarrier(cmd,VK_PIPELINE_STAGE_COMPUTE_SHADER_BIT|(stage?0:VK_PIPELINE_STAGE_TRANSFER_BIT),
                VK_PIPELINE_STAGE_COMPUTE_SHADER_BIT|(indirect?VK_PIPELINE_STAGE_DRAW_INDIRECT_BIT:0),
                0,1,&b,0,nullptr,0,nullptr);
            vkCmdBindPipeline(cmd,VK_PIPELINE_BIND_POINT_COMPUTE,pipes[i]);
            // v2 packs the tile grid into spare bits (see tileGrid() in
            // solo_v2.comp): a 14th push word cost ~1.5% per kernel on the iGPU.
            U args[]={w,height,frame,count,i,q,limit,trace,gop,v2?lanes|((surfaceBit&1u)<<7)|(tc<<8)|(tr<<16)|(hidden?1u<<15:0u)|((parity&1u)<<20):lanes,
                      v2?zone|((cols/tc)<<8)|((rows/tr)<<16):zone,flags,kbps};
            if((flags&16777216) && !(flags>>25))args[11]|=txRatio<<25;
            if(!v2)vkCmdPushConstants(cmd,pl,VK_SHADER_STAGE_COMPUTE_BIT,0,sizeof args,args);
            if(v2){
                // Extra barriers stay within the existing ten timestamp intervals.
                // Keyframe DC needs reconstructed left/top, in tile-local diagonals.
                bool key=frame%gop==0;
                U diagonals=(height%16?8:4)*tw+th*4-1;
                // Phase 11 codes the intra blocks of a tile in one group.
                const bool tileIntra=i==0 && !key && (flagsHigh&1);
                U passes=tileIntra?2:i==0 && key?diagonals:intraP?1+diagonals:i==1?2:1;
                for(U pass=0;pass<passes;pass++){
                    if(pass){b.dstAccessMask=VK_ACCESS_SHADER_READ_BIT|VK_ACCESS_SHADER_WRITE_BIT;vkCmdPipelineBarrier(cmd,VK_PIPELINE_STAGE_COMPUTE_SHADER_BIT,
                        VK_PIPELINE_STAGE_COMPUTE_SHADER_BIT,0,1,&b,0,nullptr,0,nullptr);}
                    args[4]=pass;
                    vkCmdPushConstants(cmd,pl,VK_SHADER_STAGE_COMPUTE_BIT,0,sizeof args,args);
                    U groups[]={key?count*th*4:jobs,pass?(syntaxJobs+63)/64:blocks,
                                (syntaxJobs+63)/64,(count+lanes-1)/lanes,1,count,
                                key?((flags&(32768|1u<<26))?blocks:1u):w/32*((height+31)/32),key?1u:(w*height/32+63)/64,jobs,1};
                    const bool parts=queries && detail && i==0 && !key;
                    auto mark=[&](U k){
                        if(!parts)return;
                        vkCmdPipelineBarrier(cmd,VK_PIPELINE_STAGE_COMPUTE_SHADER_BIT,VK_PIPELINE_STAGE_COMPUTE_SHADER_BIT,0,1,&b,0,nullptr,0,nullptr);
                        vkCmdWriteTimestamp(cmd,VK_PIPELINE_STAGE_BOTTOM_OF_PIPE_BIT,queries,14+k);
                    };
                    if(!pass)mark(0);
                    auto publish=[&](){
                        b.dstAccessMask=VK_ACCESS_SHADER_READ_BIT|VK_ACCESS_SHADER_WRITE_BIT|VK_ACCESS_INDIRECT_COMMAND_READ_BIT;
                        vkCmdPipelineBarrier(cmd,VK_PIPELINE_STAGE_COMPUTE_SHADER_BIT,
                            VK_PIPELINE_STAGE_COMPUTE_SHADER_BIT|VK_PIPELINE_STAGE_DRAW_INDIRECT_BIT,0,1,&b,0,nullptr,0,nullptr);
                    };
                    if(i==0 && !pass && (wide || (flags&262144))){
                        if(!key && (flagsHigh&1) && height>=16){
                            // Motion field: each colour of the checkerboard twice, up to 720
                            // rows once, then the filter and intra decision. See solo_v2_motion.glsl.
                            vkCmdBindPipeline(cmd,VK_PIPELINE_BIND_POINT_COMPUTE,pipes[20]);
                            for(const U step:{4u,6u,0u,2u,1u}){
                                if((height<=720 || (flagsHigh&16384u)!=0) && (step&5)==0)continue;
                                args[4]=step;
                                vkCmdPushConstants(cmd,pl,VK_SHADER_STAGE_COMPUTE_BIT,0,sizeof args,args);
                                vkCmdDispatch(cmd,step==1?w/16*(height/16):(w/32*(height/16)+1)/2,1,1);
                                publish();
                            }
                            args[4]=0;
                            vkCmdPushConstants(cmd,pl,VK_SHADER_STAGE_COMPUTE_BIT,0,sizeof args,args);
                        }
                        vkCmdBindPipeline(cmd,VK_PIPELINE_BIND_POINT_COMPUTE,pipes[15]);
                        vkCmdDispatch(cmd,w/32*((height+31)/32),1,1);
                        publish();
                        mark(1);
                        bool teacher=split && (flags&4194304);
                        if(teacher){
                            args[4]=1;
                            vkCmdPushConstants(cmd,pl,VK_SHADER_STAGE_COMPUTE_BIT,0,sizeof args,args);
                            vkCmdBindPipeline(cmd,VK_PIPELINE_BIND_POINT_COMPUTE,pipes[13]);
                            if(height>=16)vkCmdDispatch(cmd,w/16*(height/16),1,1);
                            publish();
                            vkCmdBindPipeline(cmd,VK_PIPELINE_BIND_POINT_COMPUTE,pipes[17]);
                            vkCmdDispatchIndirect(cmd,buf[1],4*(ctrlV2+30));
                            publish();
                            args[4]=0;
                            vkCmdPushConstants(cmd,pl,VK_SHADER_STAGE_COMPUTE_BIT,0,sizeof args,args);
                        }
                        if(split){
                            vkCmdBindPipeline(cmd,VK_PIPELINE_BIND_POINT_COMPUTE,pipes[16]);
                            vkCmdDispatchIndirect(cmd,buf[1],4*(ctrlV2+24));
                            publish();
                            mark(2);
                            vkCmdBindPipeline(cmd,VK_PIPELINE_BIND_POINT_COMPUTE,pipes[18]);
                            vkCmdDispatchIndirect(cmd,buf[1],4*(ctrlV2+27));
                        }
                        mark(3);
                        if(teacher){
                            publish();
                            vkCmdBindPipeline(cmd,VK_PIPELINE_BIND_POINT_COMPUTE,pipes[21]);
                            vkCmdDispatch(cmd,(jobs+63)/64,1,1);
                            publish();
                        }else if(!key && wide){
                            vkCmdBindPipeline(cmd,VK_PIPELINE_BIND_POINT_COMPUTE,pipes[17]);
                            vkCmdDispatchIndirect(cmd,buf[1],4*(ctrlV2+30));
                        }
                        mark(4);
                        vkCmdBindPipeline(cmd,VK_PIPELINE_BIND_POINT_COMPUTE,pipes[0]);
                    }
                    if(i==0 && key && wide && pass){
                        vkCmdBindPipeline(cmd,VK_PIPELINE_BIND_POINT_COMPUTE,pipes[19]);
                        vkCmdDispatchIndirect(cmd,buf[1],4*(ctrlV2+30));
                        vkCmdBindPipeline(cmd,VK_PIPELINE_BIND_POINT_COMPUTE,pipes[0]);
                    }
                    if(i==0 && !key && !pass){
                        // Specialize the two inter transform sizes. The key
                        // and intra refresh dispatches retain diagonal order.
                        if(height>=16){
                            vkCmdBindPipeline(cmd,VK_PIPELINE_BIND_POINT_COMPUTE,pipes[13]);
                            vkCmdDispatch(cmd,w/16*(height/16),1,1);
                        }
                        if(height%16){
                            vkCmdBindPipeline(cmd,VK_PIPELINE_BIND_POINT_COMPUTE,pipes[14]);
                            vkCmdDispatch(cmd,w/8,1,1);
                        }
                        mark(5);
                        vkCmdBindPipeline(cmd,VK_PIPELINE_BIND_POINT_COMPUTE,pipes[0]);
                    }else if(tileIntra){
                        vkCmdBindPipeline(cmd,VK_PIPELINE_BIND_POINT_COMPUTE,pipes[22]);
                        vkCmdDispatch(cmd,count,1,1);
                    }else if(intraP && pass){
                        // Mirror LISTS + 48 * 768 in solo_v2.comp.
                        constexpr U cells=32768,plane=1920*1088*3/8;
                        constexpr U meta=34816*64+256+2*plane+2*1920*1088/4+2*1920*1088/16+2048;
                        constexpr U commands=meta+cells*(6+96+752)+8*8704+cells+4096+48*768;
                        static_assert(commands+3*48+2*510<=(128u<<18));
                        vkCmdDispatchIndirect(cmd,buf[1],4*(commands+fmt.commandOffset()+3*(pass-1)));
                    }else vkCmdDispatch(cmd,groups[i],1,1);
                }
                // Phase 11: blocks with many coefficients take a group each.
                auto heavy=[&](){
                    args[4]=1;
                    b.dstAccessMask|=VK_ACCESS_INDIRECT_COMMAND_READ_BIT;
                    vkCmdPipelineBarrier(cmd,VK_PIPELINE_STAGE_COMPUTE_SHADER_BIT,
                        VK_PIPELINE_STAGE_COMPUTE_SHADER_BIT|VK_PIPELINE_STAGE_DRAW_INDIRECT_BIT,0,1,&b,0,nullptr,0,nullptr);
                    b.dstAccessMask&=~VK_ACCESS_INDIRECT_COMMAND_READ_BIT;
                    vkCmdPushConstants(cmd,pl,VK_SHADER_STAGE_COMPUTE_BIT,0,sizeof args,args);
                    vkCmdBindPipeline(cmd,VK_PIPELINE_BIND_POINT_COMPUTE,pipes[2]);
                    vkCmdDispatchIndirect(cmd,buf[1],4*(ctrlV2+52));
                    args[4]=0;
                    vkCmdPushConstants(cmd,pl,VK_SHADER_STAGE_COMPUTE_BIT,0,sizeof args,args);
                };
                if(i==2 && queries && (flagsHigh&1))heavy();
                // After classification, filtering only touches the reference planes.
                // Deblock next to syntax, then run CDEF alongside the serial
                // range lanes: the barrier before the range stage covers both.
                // Profile runs isolate the filters in "reconstruct".
                if((flags&2048) && (queries?i==1:i==2 || i==3)){
                    const U first=queries || i==2?10:12,last=queries || i==3?12:11;
                    for(U filter=first;filter<=last;filter++){
                        if(queries)vkCmdWriteTimestamp(cmd,VK_PIPELINE_STAGE_BOTTOM_OF_PIPE_BIT,queries,filter+1);
                        if(!queries && filter==11 && (flagsHigh&1))heavy();
                        else if(queries || filter==11)vkCmdPipelineBarrier(cmd,VK_PIPELINE_STAGE_COMPUTE_SHADER_BIT,
                            VK_PIPELINE_STAGE_COMPUTE_SHADER_BIT,0,1,&b,0,nullptr,0,nullptr);
                        vkCmdBindPipeline(cmd,VK_PIPELINE_BIND_POINT_COMPUTE,pipes[filter]);
                        if(filter==12)vkCmdDispatch(cmd,(flagsHigh&32768u)?(w/8*(height/8)+3)/4:w/8*(height/8),1,1);
                        else if(filter==10)vkCmdDispatch(cmd,w/16+1,(height+63)/64+1,3);
                        else vkCmdDispatch(cmd,height/16+1,w/64,3);
                        if(split && filter!=12){
                            b.dstAccessMask|=VK_ACCESS_INDIRECT_COMMAND_READ_BIT;
                            vkCmdPipelineBarrier(cmd,VK_PIPELINE_STAGE_COMPUTE_SHADER_BIT,
                                VK_PIPELINE_STAGE_COMPUTE_SHADER_BIT|VK_PIPELINE_STAGE_DRAW_INDIRECT_BIT,0,1,&b,0,nullptr,0,nullptr);
                            b.dstAccessMask&=~VK_ACCESS_INDIRECT_COMMAND_READ_BIT;
                            args[4]=100;
                            vkCmdPushConstants(cmd,pl,VK_SHADER_STAGE_COMPUTE_BIT,0,sizeof args,args);
                            vkCmdDispatchIndirect(cmd,buf[1],4*(ctrlV2+27));
                            args[4]=0;
                            vkCmdPushConstants(cmd,pl,VK_SHADER_STAGE_COMPUTE_BIT,0,sizeof args,args);
                        }
                    }
                }
            }else if(indirect)vkCmdDispatchIndirect(cmd,buf[1],4*CTRL);
            else vkCmdDispatch(cmd,i==7?1:i==0?count*64:i==1?count*8:i==3?(count+lanes-1)/lanes:i==4?1:count,1,1);
            if(queries)vkCmdWriteTimestamp(cmd,VK_PIPELINE_STAGE_BOTTOM_OF_PIPE_BIT,queries,stage+1);
        }
        VkMemoryBarrier b{};b.sType=VK_STRUCTURE_TYPE_MEMORY_BARRIER;
        b.srcAccessMask=VK_ACCESS_SHADER_WRITE_BIT;b.dstAccessMask=VK_ACCESS_HOST_READ_BIT;
        vkCmdPipelineBarrier(cmd,VK_PIPELINE_STAGE_COMPUTE_SHADER_BIT,VK_PIPELINE_STAGE_HOST_BIT,0,1,&b,0,nullptr,0,nullptr);
        submit(s);
        if(v2 && !hidden)surfaceBit^=1;
        s.frame=frame;s.count=count;s.jobs=jobs;s.detail=detail && v2 && split && wide;
        s.queueLimit=((flags>>19)&15)?w/16*(height/16):(flags&262144)?w/32*((height+31)/32):count;
    }
    U finish(U slot){
        Slot& s=slots[slot];
        const bool v2=(flags&1024)!=0;
        const U *out=s.host,frame=s.frame,count=s.count,jobs=s.jobs;
        wait(s);
        if(queries){
            uint64_t times[14];
            check(vkGetQueryPoolResults(dev,queries,0,v2 && (flags&2048)?14:11,sizeof times,times,8,VK_QUERY_RESULT_64_BIT|VK_QUERY_RESULT_WAIT_BIT));
            if(v2 && (flags&2048))for(U j=0;j<3;j++)
                filterMs[j]=tickMs*((times[j==2?6:12+j]-times[11+j])&mask);
            for(U i=0;i<10;i++)stageMs[i]=tickMs*((times[i+1]-times[i])&mask);
            if(s.detail){
                uint64_t marks[6];
                check(vkGetQueryPoolResults(dev,queries,14,6,sizeof marks,marks,8,VK_QUERY_RESULT_64_BIT|VK_QUERY_RESULT_WAIT_BIT));
                for(U i=0;i<5;i++)partMs[i]=tickMs*((marks[i+1]-marks[i])&mask);
            }
        }
        if(out[OBU+1])std::fprintf(stderr,"frame %u GPU status %u\n",frame,out[OBU+1]);
        need(out[OBU+1]==0 && out[OBU+2]==frame && out[OBU+3]==count &&
             out[OBU]>0 && out[OBU]<(RECON-OBU-4)*4,"GPU output error");
        need(out[STAT+1]<=s.queueLimit && out[STAT+1]==out[STAT+3],"GPU queue count");
        if((flags>>19)&15)need(out[STAT+13]==out[STAT+14] && out[STAT+13]<=jobs,"refine count");
        return out[OBU];
    }
};
// Runs feed(0..limit-1) on its own thread, at most two frames ahead of the
// ones released, and hands any exception to the waiting thread. limit==0
// runs until feed() returns false (input exhausted).
class Feeder{
    std::mutex lock;std::condition_variable change;
    U sent=0,released=0;bool stop=false,ended=false;std::exception_ptr error;std::thread worker;
public:
    Feeder(bool enable,U limit,std::function<bool(U)> feed){
        if(!enable)return;
        worker=std::thread([this,limit,feed]{
            try{
                for(U i=0;limit==0 || i<limit;i++){
                    {
                        std::unique_lock<std::mutex> hold(lock);
                        change.wait(hold,[&]{return stop || i<released+2;});
                        if(stop)return;
                    }
                    if(!feed(i)){
                        {std::lock_guard<std::mutex> hold(lock);ended=true;}
                        change.notify_all();
                        return;
                    }
                    {std::lock_guard<std::mutex> hold(lock);sent=i+1;}
                    change.notify_all();
                }
                {std::lock_guard<std::mutex> hold(lock);ended=true;}
                change.notify_all();
            }catch(...){
                {std::lock_guard<std::mutex> hold(lock);error=std::current_exception();}
                change.notify_all();
            }
        });
    }
    ~Feeder(){
        {std::lock_guard<std::mutex> hold(lock);stop=true;}
        change.notify_all();
        if(worker.joinable())worker.join();
    }
    bool await(U i){
        std::unique_lock<std::mutex> hold(lock);
        change.wait(hold,[&]{return sent>i || error || ended;});
        if(sent<=i && error)std::rethrow_exception(error);
        return sent>i;
    }
    void release(){
        {std::lock_guard<std::mutex> hold(lock);released++;}
        change.notify_all();
    }
};
static void runEncode(int argc,char **argv,Solo& gpu){
        need(argc>=9 && argc<=13,"solo input.yuv output.ivf width height frames device qindex trace-prefix [scan-limit [trace [gop [deadzone64]]]]");
        U limit=argc>=10?std::stoul(argv[9]):64,trace=argc>=11?std::stoul(argv[10]):0;
        U gop=argc>=12?std::stoul(argv[11]):120;
        U zone=argc>=13?std::stoul(argv[12]):48;
        need(zone>=32 && zone<=128,"deadzone 32..128");
        need(gop>0,"invalid GOP");
        need(limit>=1 && limit<=64 && trace<=1,"scan or trace");
        U w=std::stoul(argv[3]),h=std::stoul(argv[4]),n=std::stoul(argv[5]),q=std::stoul(argv[7]);
        need(w && w<=1920 && !(w%64) && h>=8 && h<=1088 && !(h%2) && n<=1000000 && q && q<256,"geometry/quantizer");
        const auto begin=Clock::now();
        if(!gpu.dev)gpu.start(std::stoul(argv[6]));
        const size_t frameBytes=gpu.fmt.bytes(w,h);
        bool pipeIn=std::string(argv[1])=="-",pipeOut=std::string(argv[2])=="-";
#ifdef _WIN32
        if(pipeIn)need(_setmode(_fileno(stdin),_O_BINARY)!=-1,"binary stdin");
        if(pipeOut)need(_setmode(_fileno(stdout),_O_BINARY)!=-1,"binary stdout");
#endif
        if(!pipeIn && n)need(std::filesystem::file_size(argv[1])>=frameBytes*n,"short YUV");
        if(!pipeIn && !n)n=U(std::filesystem::file_size(argv[1])/frameBytes);
        std::unique_ptr<FILE,FileCloser> file(pipeIn?nullptr:std::fopen(argv[1],"rb"));
        FILE* input=pipeIn?stdin:file.get();
        need(input && !std::setvbuf(input,nullptr,_IONBF,0),"input open");
        std::string prefix=argv[8];
        std::ofstream local,timing(prefix+".csv"),recon;
        if(!pipeOut)local.open(argv[2],std::ios::binary);
        std::ostream &output=pipeOut?std::cout:local;
        if(trace)recon.open(prefix+".blocks",std::ios::binary);
        need(output && timing && recon,"open output");
        if(const char* test=std::getenv("SOLO_QUEUE_TEST")){
            U mode=std::stoul(test);
            need(trace && (gpu.flags&3145728) && mode<=4 && h%16==0,"queue test requires aligned trace");
            trace|=mode<<1;
        }
        // Optional cold-start warmup: complete keyframe-led sequences on a
        // zero frame with identical settings. Frame 0 resets rate control
        // and every reference, so the real sequence is unchanged.
        U warmup=0;
        if(const char* arg=std::getenv("SOLO_WARMUP"))warmup=std::stoul(arg);
        need(warmup<=1000,"SOLO_WARMUP 0..1000");
        if(warmup){
            for(U k=0;k<gpu.depth;k++)std::memset(gpu.input(k)+gpu.fmt.source(),0,frameBytes);
            for(U i=0;i<warmup;i++){gpu.send(i%gpu.depth,w,h,i,q,limit,0,gop,zone,false,i&1);gpu.finish(i%gpu.depth);}
            std::fprintf(stderr,"warmup=%u\n",warmup);
        }
        U rate=60,scale=1;
        if(const char* fps=std::getenv("SOLO_FPS")){
            U r=0,s=0;
            need(std::sscanf(fps,"%u/%u",&r,&s)==2 && r && s && r<=1000000 && s<=1000000,"SOLO_FPS must be num/den");
            rate=r;scale=s;
        }
        U header[]={0x46494b44u,32u<<16,0x31305641u,w|(h<<16),rate,scale,n,0};
        output.write((char*)header,sizeof header);
        if(pipeOut)output.flush();
        timing<<"frame,bytes,ms";
        if(gpu.queries)timing<<",setup,search,refine,fraction,dct,reconstruct,syntax,range,header,pack,read_ms,submit_wait_ms,write_ms";
        if(gpu.queries && (gpu.flags&1024))timing<<",dlf_v,dlf_h,cdef";
        timing<<",q,queued,votes,executed,skip16,skip32,skip64,cdf,fractional,deadzone,coded32,splits,wide,split8_leaves,refine_queued,refine_executed,me_votes,merge_votes,split_votes,guard_overrides,rule_heavy16,ai_votes,split_queued,split_executed,split_accepted,wide_selected,wide_coded,intra_flips,compound16,compound32,compound_fractional,adst_dct,dct_adst,adst_adst,adst8,adst16,flags,kbps";
        if(gpu.detail)timing<<",route,split_me,split_tx,wide_tx,inter_tx";
        timing<<"\n";
        std::ofstream route,heads;
        if(trace && (gpu.flags>>25))heads.open(prefix+".heads",std::ios::binary);
        need(!(gpu.flags&4194304) || trace,"teacher requires trace");
        if(trace && (((gpu.flags>>19)&15) || (!(gpu.flags&1024) && (gpu.flags&24))))route.open(prefix+".route",std::ios::binary);
        double cpuStart=cpuMs();
        auto start=Clock::now();
        // Traces share debug records between frames, so they run one at a time.
        const U depth=trace?1:gpu.depth;
        struct Stamp{Clock::time_point begin,sent;} stamps[2];
        std::vector<uint16_t> semiplanar(gpu.p010?frameBytes/2:0);
        // Hidden alt-ref frames (high word bit 3): within each GOP, every
        // frame at offset 16, 32, ... is coded once as a hidden frame (which
        // refreshes GOLDEN only) right before the frames it predicts, and
        // shown at its display time by a frame-header-only OBU.
        const bool arf=(gpu.flagsHigh&8u)!=0;
        struct Op{U frame,kind,parity;}; // 0 shown, 1 hidden alt-ref, 2 show_existing
        std::vector<Op> ops;
        U coded=0;
        auto pushOp=[&](U frame,U kind){ops.push_back({frame,kind,kind==2?0u:(coded++&1u)});};
        need(n || !arf,"alt-ref needs a known frame count");
        if(arf){
            for(U base=0;base<n;base+=gop){
                U len=std::min(gop,n-base),last=0;
                pushOp(base,0);
                for(U t=16;t<len;t+=16){
                    pushOp(base+t,1);
                    for(U f=last+1;f<t;f++)pushOp(base+f,0);
                    pushOp(base+t,2);
                    last=t;
                }
                for(U f=last+1;f<len;f++)pushOp(base+f,0);
            }
        }else if(n)for(U i=0;i<n;i++)pushOp(i,0);
        auto readFrame=[&](void *dst)->bool{
            if(gpu.p010){
                need(std::fread(semiplanar.data(),1,frameBytes,input)==frameBytes,"P010 input read");
                auto *planes=reinterpret_cast<uint16_t*>(dst);
                const U area=w*h;
                for(U j=0;j<area;j++)planes[j]=semiplanar[j]>>6;
                for(U j=0;j<area/4;j++){
                    planes[area+j]=semiplanar[area+2*j]>>6;
                    planes[area+area/4+j]=semiplanar[area+2*j+1]>>6;
                }
                return true;
            }
            size_t got=std::fread(dst,1,frameBytes,input);
            if(got==frameBytes)return true;
            if(!n && got==0)return false;
            need(false,"input read");
            return false;
        };
        std::vector<uint8_t> chunk;
        U chunkBase=~0u;
        gpu.surfaceBit=1;
        auto feed=[&](U i)->bool{
            const Op op=ops.empty()?Op{i,0,i&1u}:ops[i]; // empty: read until EOF
            if(op.kind==2)return true; // show_existing has no GPU work
            const U k=i%depth;
            stamps[k].begin=Clock::now();
            auto *dst=gpu.input(k)+gpu.fmt.source();
            if(arf){
                const U frame=op.frame,base=(frame/gop)*gop;
                if(base!=chunkBase){
                    const U len=std::min(gop,n-base);
                    chunk.resize(size_t(len)*frameBytes);
                    for(U j=0;j<len;j++)need(readFrame(chunk.data()+size_t(j)*frameBytes),"input read");
                    chunkBase=base;
                }
                std::memcpy(dst,chunk.data()+size_t(frame-base)*frameBytes,frameBytes);
            }else if(!readFrame(dst))return false;
            stamps[k].sent=Clock::now();
            gpu.send(k,w,h,op.frame,q,limit,trace,gop,zone,op.kind==1,op.parity);
            return true;
        };
        // The per-frame timing/counter row. A show_existing op has no shader
        // work: its row carries the packet size and zeros everywhere else.
        auto timingRow=[&](U frame,U bytes,double ms,const U *host,double qd,double sw,double wr,bool show){
            auto z=[&](U k){return host?host[Solo::STAT+k]:0u;};
            timing<<frame<<","<<bytes<<","<<ms;
            if(gpu.queries){
                for(U j=0;j<10;j++)timing<<","<<(show?0.0:gpu.stageMs[j]);
                timing<<","<<(show?0.0:qd)<<","<<(show?0.0:sw)<<","<<(show?0.0:wr);
                if(gpu.flags&1024)for(U j=0;j<3;j++)timing<<","<<(show?0.0:gpu.filterMs[j]);
            }
            for(U k=0;k<10;k++)timing<<","<<z(k);
            for(U k=10;k<13;k++)timing<<","<<((gpu.flags&393216)?z(k):0);
            timing<<","<<((gpu.flags&262144)?4*z(11):0);
            auto stat=[&](U k){return (gpu.flags&393216)?z(k):0u;};
            for(U k=13;k<=19;k++)timing<<","<<stat(k);
            timing<<","<<stat(15)+stat(16)+stat(17)<<","<<stat(1)<<","<<stat(3)<<","<<stat(11)<<","<<stat(12)<<","<<stat(10);
            timing<<","<<z(28);
            for(U k=20;k<28;k++)timing<<","<<((gpu.flags&1024)?z(k):0u);
            timing<<","<<gpu.flagMask()<<","<<gpu.kbps;
            if(gpu.detail)for(U j=0;j<5;j++)timing<<","<<(show?0.0:gpu.partMs[j]);
            timing<<"\n";
        };
        // With two slots, a feeder reads and submits the next frame while this
        // thread waits for the current one and writes it out immediately.
        Feeder feeder(depth==2,U(ops.size()),feed);
        std::vector<char> pendingRecon;
        static const unsigned char showExisting[5]={0x12,0x00,0x1a,0x01,0x98};
        U framesOut=0;
        for(U k=0;;k++){
            if(!ops.empty()){ if(k>=ops.size())break; }
            else if(k>=1000000u)break;
            const Op op=ops.empty()?Op{k,0,k&1u}:ops[k];
            const U slot=k%depth;
            if(op.kind==2){
                // show_existing_frame=1, frame_to_show_map_idx=1 (GOLDEN slot).
                auto t=Clock::now();
                U fh[]={5,op.frame,0};
                output.write((char*)fh,12);output.write((char*)showExisting,5);
                if(pipeOut)output.flush();
                if(trace){
                    recon.seekp(std::streamoff(op.frame)*std::streamoff(frameBytes));
                    recon.write(pendingRecon.data(),frameBytes);
                }
                need(output && recon,"frame write");
                double ms=std::chrono::duration<double,std::milli>(Clock::now()-t).count();
                timingRow(op.frame,5,ms,nullptr,0,0,0,true);
                if(depth==2)feeder.release();
                continue;
            }
            if(depth==2){ if(!feeder.await(k))break; }
            else if(!feed(k))break;
            U bytes=gpu.finish(slot);
            const auto t=stamps[slot].begin,queued=stamps[slot].sent;
            auto done=Clock::now();
            const U *host=gpu.slots[slot].host;
            U fh[]={bytes,op.frame,0};
            output.write((char*)fh,12);output.write((char*)(host+Solo::OBU+4),bytes);
            if(pipeOut)output.flush();
            if(trace){
                auto data=reinterpret_cast<const char*>(host+gpu.fmt.recon());
                const U y=w*(gpu.fmt.depth==10?2u:1u),full=(h+7)&~7u;
                const U c=(U(frameBytes)-y*h)/2,cp=(gpu.fmt.bytes(w,full)-y*full)/2;
                if(op.kind==1){
                    pendingRecon.resize(frameBytes);
                    std::memcpy(pendingRecon.data(),data,y*h);
                    std::memcpy(pendingRecon.data()+y*h,data+y*full,c);
                    std::memcpy(pendingRecon.data()+y*h+c,data+y*full+cp,c);
                }else{
                    recon.seekp(std::streamoff(op.frame)*std::streamoff(frameBytes));
                    recon.write(data,y*h);
                    recon.write(data+y*full,c);
                    recon.write(data+y*full+cp,c);
                }
            }
            need(output && recon,"frame write");
            timingRow(op.frame,bytes,std::chrono::duration<double,std::milli>(Clock::now()-t).count(),host,
                std::chrono::duration<double,std::milli>(queued-t).count(),
                std::chrono::duration<double,std::milli>(done-queued).count(),
                std::chrono::duration<double,std::milli>(Clock::now()-done).count(),false);
            if(trace && (gpu.flags>>25)){
                const U sb=w/64*((h+63)/64);
                need(bool(heads.write((char*)(host+2630000),sb*10*4)),"AQ trace");
                need(bool(heads.write((char*)(host+2635120),sb*16*14*4)),"TX trace");
            }
            if(trace && ((gpu.flags>>19)&15) && op.frame%gop)
                need(bool(route.write((char*)(host+2300000),w/16*(h/16)*40*4)),"Jev trace write");
            if(trace && !(gpu.flags&1024) && (gpu.flags&24) && op.frame%gop)need(bool(route.write((char*)(host+Solo::STAT+64),w/64*((h+63)/64)*24)),"route write");
            framesOut++;
            if(depth==2)feeder.release();
        }
        output.flush();
        if(!n && !pipeOut){
            U patched[]={0x46494b44u,32u<<16,0x31305641u,w|(h<<16),rate,scale,framesOut,0};
            local.seekp(0);
            local.write((char*)patched,sizeof patched);
            local.seekp(0,std::ios::end);
        }
        if(trace)recon.flush();timing.flush();need(output && timing && recon,"flush");
        auto end=Clock::now();
        U total=n?n:framesOut;
        std::fprintf(stderr,"frames=%u init_ms=%.3f fps=%.3f total_fps=%.3f cpu_ms=%.3f\n",total,
            std::chrono::duration<double,std::milli>(start-begin).count(),
            total/std::chrono::duration<double>(end-start).count(),total/std::chrono::duration<double>(end-begin).count(),cpuMs()-cpuStart);
}
// Batch verification reuses Vulkan pipelines. Each line starts a new
// independent keyframe sequence with the same flags and device.
int main(int argc,char **argv){
    try{
        Solo gpu;
        if(argc==3 && std::string(argv[1])=="--batch"){
            std::ifstream manifest(argv[2]);
            need(bool(manifest),"manifest");
            std::string line,device;
            while(std::getline(manifest,line)){
                std::istringstream in(line);
                std::vector<std::string> fields{argv[0]};
                std::string token;
                while(in>>token)fields.push_back(token);
                need(fields.size()==14,"batch fields");
                if(device.empty())device=fields[6];
                need(device==fields[6],"batch device");
                U kbps=std::stoul(fields.back());fields.pop_back();
                need(kbps<=100000,"batch rate");
                if(!gpu.dev)gpu.start(std::stoul(device));
                gpu.kbps=kbps;
                std::vector<char*> args;
                for(auto& field:fields)args.push_back(field.data());
                runEncode(int(args.size()),args.data(),gpu);
            }
        }else runEncode(argc,argv,gpu);
    }catch(const std::exception &e){std::fprintf(stderr,"%s\n",e.what());return 1;}
    return 0;
}
