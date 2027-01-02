#include "solo_av2_dec_api.h"
#include "solo_av2_host.hpp"
#include <memory>

namespace {
struct Bits {
    const uint8_t* data;
    size_t size, pos = 0;
    uint32_t get(unsigned n = 1) {
        if (pos + n > size * 8) fail("truncated header");
        uint32_t v = 0;
        for (unsigned i = 0; i < n; ++i, ++pos)
            v = (v << 1) | ((data[pos / 8] >> (7 - pos % 8)) & 1);
        return v;
    }
    void expect(unsigned n, unsigned v) {
        if (get(n) != v) fail("unsupported AV2 syntax at header bit " + std::to_string(pos - n));
    }
    void align() { expect(unsigned((8 - pos % 8) % 8), 0); }
    unsigned spacing(unsigned pixels) {
        unsigned n = 0, maxLog = ceilLog2(std::min(64u, (pixels + 63) / 64));
        while (n < maxLog && get()) ++n;
        return n;
    }
};

struct Sequence {
    unsigned w = 0, h = 0, golden = 0, cdef = 0, cfl = 0, ccso = 0;
    void parse(Bits b) {
        // Fixed fields correspond to sequenceHeader() in solo_av2_header.glsl.
        b.expect(27, 0b100000011111010100000000001);
        unsigned wb = b.get(4) + 1, hb = b.get(4) + 1;
        w = b.get(wb) + 1; h = b.get(hb) + 1;
        if (w < 16 || h < 16 || w > 8192 || h > 8192 || ((w | h) & 1)) fail("unsupported geometry");
        b.expect(13, 0); cfl = b.get(); b.expect(10, 0); b.expect(6, 29);
        golden = b.get(); b.expect(1, 1); b.expect(4, golden);
        b.expect(3, 0); b.expect(2, 2); // MAX_DRL - 1
        b.expect(26, 0); b.expect(1, 1); b.expect(8, 0);
        for (int i = 0; i < 3; i++) b.expect(6, 46);
        b.expect(1, 0); cdef = b.get(); b.expect(2, 0); ccso = b.get();
        if (ccso) b.expect(1, 1);
        b.expect(8, 65); b.align();
        if (b.pos / 8 != b.size) fail("extended sequence");
    }
};
}

struct SoloAV2Decoder {
    Sequence seq;
    std::unique_ptr<Encoder> vk;
    unsigned gpu, frame = 0, distance = 0, donor = 0, tools = 0, cols = 0, rows = 0, w = 0, h = 0;
    unsigned done = 0;
    bool keys[SLOTS]{};
    bool validate;
    char error[256]{};
    SoloAV2Decoder(unsigned index, bool checkLayers) : gpu(index), validate(checkLayers) {}

    ~SoloAV2Decoder() {
        if (vk && vk->profiled)
            for (unsigned i = 0; i <= STAGES; ++i)
                if (vk->stageTotals[i] > 0)
                    std::fprintf(stderr, "  %-10s %8.4f ms\n", i < STAGES ? STAGE_NAMES[i] : "upload",
                                 vk->stageTotals[i] / vk->profiled);
    }
    int submit(const uint8_t* data, size_t size, bool download) {
        if (frame - done == SLOTS) return 1;
        if (!data || !size || size > (256u << 20)) fail("invalid packet size");
        size_t at = 0;
        bool sequence = false, inter = false;
        for (;;) {
            uint64_t len = 0;
            for (unsigned sh = 0;; sh += 7) {
                if (at >= size || sh >= 35) fail("invalid OBU length");
                const uint8_t v = data[at++];
                len |= uint64_t(v & 127) << sh;
                if (!(v & 128)) break;
            }
            if (!len || len > size - at) fail("incomplete OBU");
            const auto type = data[at++];
            --len;
            if (type == 8 && !len) continue;
            if (type == 4 && !sequence) {
                if (done != frame) return 1;
                seq.parse({data + at, size_t(len)});
                sequence = true;
                at += size_t(len);
                continue;
            }
            inter = type == 28;
            if ((!inter && type != 16) || at + len != size || sequence == inter || (inter && !vk))
                fail("expected a Solo closed key or inter frame");
            break;
        }
        Bits b{data + at, size - at};
        distance = inter ? distance + 1 : 0;
        b.expect(inter ? 6 : 5, inter ? 62 : 30);
        b.expect(8, distance & 255);
        if (inter) {
            b.expect(5, 16);
            if (seq.golden) {
                const bool two = (distance & 15) != 1;
                b.expect(2, (distance & 15) ? 2 : 3);
                b.expect(4, two ? 10 : 9); b.expect(1, distance != 1);
                if (two) b.expect(1, 0);
            } else b.expect(1, 1);
        }
        b.expect(inter ? 7 : 3, inter ? 33 : 1);
        unsigned lc = b.spacing(seq.w), lr = b.spacing(seq.h);
        if (lc > 4 || lr > 3) fail("unsupported tile grid");
        uint32_t starts[17];
        unsigned nx = uniformTiles(lc, seq.w, starts), ny = uniformTiles(lr, seq.h, starts);
        unsigned tiles = nx * ny;
        unsigned next = tiles > 1 ? b.get(ceilLog2(nx) + ceilLog2(ny)) : 0;
        if (next >= tiles) fail("invalid CDF donor");
        if (tiles > 1) b.expect(2, 3);
        unsigned q = b.get(8);
        if (!q) fail("lossless");
        b.expect(3, 0);
        unsigned mask = seq.golden * 16 + seq.cdef * 2 + seq.cfl * 256 + seq.ccso * 8192;
        if (b.get()) { b.expect(7, 112); ++mask; }
        else b.expect(1, 0);
        unsigned filters = 0;
        if (seq.cdef) {
            b.expect(1, 1); filters = (3 + b.get(2)) << 12;
            b.expect(4, 0); filters |= b.get(6);
            b.expect(1, 0); filters |= b.get(6) << 6;
        }
        unsigned lut[2]{};
        if (seq.ccso && b.get()) {
            b.expect(1, 0);
            for (unsigned uv = 0; uv < 2; ++uv) {
                if (!b.get()) continue;
                filters |= 1u << (17 + uv);
                if (inter) b.expect(2, 0);
                b.expect(6, 35); // BO only, scale 0, log2(bands) = 3
                for (unsigned k = 0; k < 8; ++k) {
                    unsigned idx = 0;
                    while (idx < 7 && b.get()) ++idx;
                    lut[uv] |= idx << (4 * k);
                }
            }
        }
        b.expect(1, 0);
        if (inter) {
            if (b.get()) {
                if (!seq.golden || (distance & 15) == 1) fail("compound requires two references");
                filters |= 1u << 16;
            }
            b.expect(1, 0);
        }
        b.expect(2, 2);
        if (tiles > 1) b.expect(1, 0);
        b.align();
        at += b.pos / 8;
        if (!vk || mask != tools || cols != lc || rows != lr || seq.w != w || seq.h != h) {
            if (inter) fail("configuration changed inside GOP");
            Options opt;
            opt.w = w = seq.w; opt.h = h = seq.h; opt.tools = tools = mask;
            opt.tileCols = 1u << (cols = lc); opt.tileRows = 1u << (rows = lr);
            opt.profile = std::getenv("SOLO_AV2_DEC_PROFILE") != nullptr;
            opt.device = gpu; opt.validate = validate; opt.decode = true; opt.recon = "I420";
            if (const char* cache = std::getenv("SOLO_AV2_DEC_CACHE")) opt.cache = cache;
            vk = std::make_unique<Encoder>(opt);
            vk->open(); frame = done = 0;
        }
        if (size > vk->packetCapacity()) fail("oversized packet");
        // Header bytes have already been parsed. Stage just the tile payloads
        // and their size prefixes, with offsets local to that transfer.
        const size_t payload = at;
        uint32_t* offsets = vk->tileOffsets(frame);
        for (unsigned i = 0; i < tiles; ++i) {
            size_t len = size - at;
            if (i + 1 < tiles) {
                if (len < 5) fail("truncated tile length");
                uint32_t minusOne;
                std::memcpy(&minusOne, data + at, 4); at += 4;
                len = size_t(minusOne) + 1;
            }
            if (!len || len > size - at) fail("invalid tile length");
            offsets[i*2] = uint32_t(at - payload); at += len; offsets[i*2+1] = uint32_t(at - payload);
        }
        offsets[tiles * 2] = lut[0]; offsets[tiles * 2 + 1] = lut[1];
        vk->packetBytes = size - payload;
        std::memcpy(vk->picture(frame), data + payload, vk->packetBytes);
        vk->decodeParams = {frame, unsigned(inter), q, donor, 0, next, distance, filters};
        vk->download = download;
        keys[frame % SLOTS] = !inter;
        vk->submit(frame++);
        donor = next;
        return 0;
    }
    int receive(SoloAV2Image* out) {
        if (frame == done) return 1;
        size_t bytes;
        const bool key = keys[done % SLOTS];
        const uint8_t* y = vk->finish(done++, bytes);
        unsigned stride = (w + 63) & ~63u, area = stride * ((h + 63) & ~63u);
        if (out) *out = {{y, y + area, y + area + area / 4}, {int(stride), int(stride / 2), int(stride / 2)},
               int(w), int(h), key};
        return 0;
    }
};

SoloAV2Decoder* solo_av2_dec_create(unsigned gpu, int validate) {
    return new(std::nothrow) SoloAV2Decoder(gpu, validate != 0);
}
void solo_av2_dec_destroy(SoloAV2Decoder* d) { delete d; }
const char* solo_av2_dec_error(const SoloAV2Decoder* d) { return d ? d->error : "null decoder"; }
template<class F>
static int guarded(SoloAV2Decoder* d, F call) {
    if (!d || d->error[0]) return -1;
    try {
        return call();
    } catch (const std::exception& e) {
        std::snprintf(d->error, sizeof d->error, "%s", e.what());
        return -1;
    }
}
int solo_av2_dec_frame(SoloAV2Decoder* d, const uint8_t* data, size_t size, SoloAV2Image* out) {
    return guarded(d, [&] {
        if (d->done != d->frame) fail("pending asynchronous frames");
        d->submit(data, size, out != nullptr);
        return d->receive(out);
    });
}
int solo_av2_dec_submit(SoloAV2Decoder* d, const uint8_t* data, size_t size) {
    return guarded(d, [&] { return d->submit(data, size, true); });
}
int solo_av2_dec_receive(SoloAV2Decoder* d, SoloAV2Image* out) {
    return guarded(d, [&] { return d->receive(out); });
}
