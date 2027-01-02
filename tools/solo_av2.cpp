#include "../src/solo_av2_host.hpp"

namespace {

uint32_t number(const char* text, const char* what, uint32_t lo, uint32_t hi) {
    char* end = nullptr;
    const unsigned long long v = std::strtoull(text, &end, 10);
    if (!*text || *end || v < lo || v > hi)
        fail(std::string(what) + " must be " + std::to_string(lo) + " to " + std::to_string(hi) + ", not \"" + text + "\"");
    return static_cast<uint32_t>(v);
}

void parseTiles(const std::string& text, Options& o) {
    const size_t x = text.find('x');
    if (x == std::string::npos) fail("tiles are given as COLSxROWS");
    o.tileCols = number(text.substr(0, x).c_str(), "tile columns", 1, 16);
    o.tileRows = number(text.substr(x + 1).c_str(), "tile rows", 1, 8);
}

int usage() {
    std::fputs(
        "Solo GPU AV2: 8-bit 4:2:0 AV2 encoder in Vulkan 1.1 compute\n"
        "usage: solo_av2 INPUT OUTPUT WIDTH HEIGHT [FRAMES] [options]\n"
        "  INPUT, OUTPUT      raw I420 and AV2 Section 5 OBU files, or - for pipes\n"
        "  FRAMES             frames to code, 0 = until the end of the input\n"
        "  --gpu N            Vulkan device index (0)\n"
        "  --q N              fixed quantizer index, 1 to 255 (110)\n"
        "  --kbps N           target bit rate instead of a fixed quantizer (SOLO_AV2_KBPS)\n"
        "  --key-budget-pct N scheduled key rate budget in percent (1..100, default 100)\n"
        "  --fps N            frame rate for rate control (60)\n"
        "  --gop N            longest distance between key frames (120)\n"
        "  --tiles CxR        tile columns and rows, powers of two up to 16x8 (SOLO_AV2_TILES)\n"
        "  --tools N          1 deblock, 2 CDEF, 4 scene cut, 8 intra-in-P, 16 anchor,\n"
        "                     32 RDOQ, 64 fast search, 128 MV propagation (191 default),\n"
        "                     256 explicit CfL, 512 inter luma IDTX, 1024 lighter UV RDOQ,\n"
        "                     2048 GOLDEN search, 4096 LAST + GOLDEN, 8192 chroma CCSO,\n"
        "                     16384 squared error for the new reference search\n"
        "  --recon FILE       also write the encoder's reconstruction as I420\n"
        "  --trace FILE       per-frame CSV: frame, type, q, bytes, milliseconds\n"
        "  --low-latency      finish every frame before reading the next\n"
        "  --cache FILE       reuse a local Vulkan pipeline cache between runs\n"
        "  --scalar-range     single-lane reference MSAC\n"
        "  --profile          GPU time per stage\n"
        "  --validate         enable the Khronos validation layer\n"
        "  --quiet            no summary\n", stderr);
    return 2;
}

Options parse(int argc, char** argv) {
    Options o;
    if (const char* v = std::getenv("SOLO_AV2_KBPS")) o.kbps = number(v, "SOLO_AV2_KBPS", 0, 1000000);
    if (const char* v = std::getenv("SOLO_AV2_TILES")) parseTiles(v, o);
    std::vector<std::string> plain;
    for (int i = 1; i < argc; i++) {
        const std::string a = argv[i];
        if (a.size() < 3 || a.compare(0, 2, "--") != 0) { plain.push_back(a); continue; }
        if (a == "--validate") { o.validate = true; continue; }
        if (a == "--scalar-range") { o.scalar = true; continue; }
        if (a == "--profile") { o.profile = true; continue; }
        if (a == "--low-latency") { o.lowLatency = true; continue; }
        if (a == "--quiet") { o.quiet = true; continue; }
        if (++i >= argc) fail(a + " needs a value");
        const char* v = argv[i];
        if (a == "--gpu") o.device = number(v, "--gpu", 0, 63);
        else if (a == "--q") { o.q = number(v, "--q", 1, 255); o.kbps = 0; }
        else if (a == "--key-budget-pct") o.keyBudgetPct = number(v, "--key-budget-pct", 1, 100);
        else if (a == "--kbps") o.kbps = number(v, "--kbps", 0, 1000000);
        else if (a == "--fps") o.fps = number(v, "--fps", 1, 1000);
        else if (a == "--gop") o.gop = number(v, "--gop", 1, 1000000);
        else if (a == "--tools") o.tools = number(v, "--tools", 0, 0x7fffffff);
        else if (a == "--tiles") parseTiles(v, o);
        else if (a == "--recon") o.recon = v;
        else if (a == "--cache") o.cache = v;
        else if (a == "--trace") o.trace = v;
        else fail("unknown option " + a);
    }
    if (plain.size() < 4 || plain.size() > 5) fail("expected INPUT OUTPUT WIDTH HEIGHT [FRAMES]");
    o.input = plain[0];
    o.output = plain[1];
    o.w = number(plain[2].c_str(), "width", 16, 8192);
    o.h = number(plain[3].c_str(), "height", 16, 8192);
    if (plain.size() > 4) o.frames = number(plain[4].c_str(), "frames", 0, 0xffffffffu);
    return o;
}

struct File {
    std::FILE* f = nullptr;
    bool owned = false;
    void open(const std::string& path, bool write) {
        if (path == "-") {
            f = write ? stdout : stdin;
#ifdef _WIN32
            if (_setmode(_fileno(f), _O_BINARY) == -1) fail("cannot switch the pipe to binary mode");
#endif
            return;
        }
        f = std::fopen(path.c_str(), write ? "wb" : "rb");
        if (!f) fail("cannot open " + path);
        owned = true;
    }
    void write(const void* data, size_t bytes) {
        if (f && std::fwrite(data, 1, bytes, f) != bytes) fail("write error");
    }
    ~File() { if (owned) std::fclose(f); }
};

int run(const Options& o) {
    File in, out, recon, trace;
    in.open(o.input, false);
    out.open(o.output, true);
    if (!o.recon.empty()) recon.open(o.recon, true);
    if (!o.trace.empty()) { trace.open(o.trace, true); std::fputs("frame,type,q,bytes,ms\n", trace.f); }
    Encoder enc(o);
    enc.open();
    std::vector<uint8_t> cropped;
    std::vector<double> latency;
    uint64_t total = 0;
    uint32_t sent = 0, done = 0;
    const uint32_t depth = o.lowLatency ? 1 : SLOTS;
    const auto collect = [&] {
        size_t bytes = 0;
        const uint8_t* data = enc.finish(done, bytes);
        out.write(data, bytes);
        if (o.output == "-") std::fflush(out.f);
        if (recon.f) { enc.cropReconstruction(done, cropped); recon.write(cropped.data(), cropped.size()); }
        if (trace.f) std::fprintf(trace.f, "%u,%c,%u,%zu,%.3f\n", done, enc.lastKey ? 'K' : 'P', enc.lastQuantizer, bytes, enc.lastMilliseconds);
        latency.push_back(enc.lastMilliseconds);
        total += bytes;
        done++;
    };
    const auto begin = std::chrono::steady_clock::now();
    while (!o.frames || sent < o.frames) {
        if (sent - done >= depth) collect();
        const size_t got = std::fread(enc.picture(sent), 1, enc.pictureBytes(), in.f);
        if (got != enc.pictureBytes()) {
            if (got) std::fprintf(stderr, "ignoring %zu bytes of an incomplete frame\n", got);
            break;
        }
        enc.submit(sent++);
    }
    while (done < sent) collect();
    const double seconds = std::chrono::duration<double>(std::chrono::steady_clock::now() - begin).count();
    if (!done) fail("no complete frame in the input");
    if (o.frames && done < o.frames) std::fprintf(stderr, "the input ended after %u of %u frames\n", done, o.frames);
    if (!o.quiet) {
        std::sort(latency.begin(), latency.end());
        const auto at = [&](double p) { return latency[std::min(latency.size() - 1, size_t(p * double(latency.size())))]; };
        std::fprintf(stderr, "%s: %ux%u, %ux%u tiles, %u frames, %.2f fps, %.1f kbps, latency p50 %.2f p99 %.2f ms\n",
            enc.deviceName.c_str(), o.w, o.h, enc.tileColumns(), enc.tileRows(), done, done / seconds,
            double(total) * 8 * o.fps / done / 1000, at(0.5), at(0.99));
        if (o.profile && enc.profiled) {
            double sum = 0;
            for (uint32_t s = 0; s <= STAGES; s++) {
                const double ms = enc.stageTotals[s] / enc.profiled;
                if (ms > 0) std::fprintf(stderr, "  %-10s %8.4f ms\n", s < STAGES ? STAGE_NAMES[s] : "upload", ms);
                sum += ms;
            }
            std::fprintf(stderr, "  %-10s %8.4f ms\n", "total", sum);
        }
    }
    return 0;
}

}  // namespace

int main(int argc, char** argv) {
    if (argc < 5) return usage();
    try {
        const int code = run(parse(argc, argv));
        if (validationMessages) {
            std::fprintf(stderr, "%u validation messages\n", validationMessages);
            return 3;
        }
        return code;
    } catch (const std::exception& e) {
        std::fprintf(stderr, "solo_av2: %s\n", e.what());
        return 1;
    }
}
