#pragma once

#include <algorithm>
#include <cmath>
#include <cstdint>
#include <cstdio>
#include <cstring>
#include <stdexcept>
#include <vector>

namespace av2_mkv {

// EBML sizes reserve the all-ones value for unknown lengths. Only metadata
// is buffered here. SimpleBlock payloads go straight to the recording.
struct Bytes : std::vector<uint8_t> {
    void big(uint64_t value, unsigned width) {
        while (width) push_back(uint8_t(value >> (8 * --width)));
    }
    static unsigned widthOf(uint64_t value) {
        unsigned width = 1;
        while (value >>= 8) ++width;
        return width;
    }
    void id(uint32_t tag) { big(tag, widthOf(tag)); }
    void length(uint64_t n) {
        unsigned width = 1;
        while (n >= (uint64_t(1) << (7 * width)) - 1) {
            if (++width > 8) throw std::runtime_error("EBML element too large");
        }
        big(n | (uint64_t(1) << (7 * width)), width);
    }
    void stream(uint32_t tag) {
        id(tag);
        big(0x01ffffffffffffffULL, 8);
    }
    void reserveVoid(size_t total) {
        id(0xec);
        length(total - 2); // both placeholders fit in a one-byte size
        resize(size() + total - 2);
    }
    void blob(uint32_t tag, const uint8_t *p, size_t n) {
        id(tag);
        length(n);
        insert(end(), p, p + n);
    }
    void text(uint32_t tag, const char *s) {
        blob(tag, reinterpret_cast<const uint8_t *>(s), std::strlen(s));
    }
    void master(uint32_t tag, const Bytes &v) { blob(tag, v.data(), v.size()); }
    void number(uint32_t tag, uint64_t n, unsigned width = 0) {
        if (!width) width = widthOf(n);
        id(tag);
        length(width);
        big(n, width);
    }
    void real(uint32_t tag, double value) {
        uint64_t bits;
        std::memcpy(&bits, &value, sizeof(bits));
        number(tag, bits, 8);
    }
};

class Muxer {
    FILE *file;
    Bytes tracks, cues, block;
    int64_t segment = 0, durationPos = 0;
    int64_t origin = 0, cluster = -1;
    double duration = 0;
    double frameMs[8]{};

    int64_t tell() const {
#ifdef _WIN32
        const auto pos = _ftelli64(file);
#else
        static_assert(sizeof(off_t) >= 8, "64-bit file offsets required");
        const auto pos = ftello(file);
#endif
        if (pos < 0) throw std::runtime_error("Cannot determine recording position");
        return pos;
    }
    void seek(int64_t pos) {
#ifdef _WIN32
        const int rc = _fseeki64(file, pos, SEEK_SET);
#else
        const int rc = fseeko(file, pos, SEEK_SET);
#endif
        if (rc) throw std::runtime_error("Cannot seek in recording");
    }
    void write(const Bytes &v) {
        if (std::fwrite(v.data(), 1, v.size(), file) != v.size())
            throw std::runtime_error("Matroska write failed");
    }
    static Bytes seekHead(uint64_t offset) {
        Bytes entry, index, result;
        entry.number(0x53ab, 0x1c53bb6b); // SeekID = Cues
        entry.number(0x53ac, offset, 8);
        index.master(0x4dbb, entry);
        result.master(0x114d9b74, index);
        return result;
    }
    void track(unsigned num, const Bytes &settings, const uint8_t *extra, size_t size) {
        Bytes t;
        t.number(0xd7, num);
        t.number(0x73c5, num);
        t.number(0x83, num == 1 ? 1 : 2);
        t.number(0x9c, 0); // no lacing
        if (num > 2) t.number(0x88, 0);
        t.text(0x86, num == 1 ? "V_AV2" : "A_AAC");
        t.blob(0x63a2, extra, size);
        t.number(0x23e383, uint64_t(std::llround(frameMs[num] * 1e6)));
        t.master(num == 1 ? 0xe0 : 0xe1, settings);
        tracks.master(0xae, t);
    }

public:
    explicit Muxer(FILE *f) : file(f) {}
    void video(unsigned w, unsigned h, unsigned fpsNum, unsigned fpsDen,
               const uint8_t *extra, size_t size) {
        Bytes v;
        v.number(0xb0, w);
        v.number(0xba, h);
        frameMs[1] = 1000.0 * fpsDen / fpsNum;
        track(1, v, extra, size);
    }
    void audio(unsigned num, unsigned rate, size_t channels, size_t samples,
               const uint8_t *extra, size_t size) {
        Bytes a;
        a.real(0xb5, rate);
        a.number(0x9f, channels);
        frameMs[num] = 1000.0 * double(samples) / rate;
        track(num, a, extra, size);
    }
    void begin() {
        Bytes ebml, header, info, body;
        ebml.number(0x4286, 1);
        ebml.number(0x42f7, 1);
        ebml.number(0x42f2, 4);
        ebml.number(0x42f3, 8);
        ebml.text(0x4282, "matroska");
        ebml.number(0x4287, 4);
        ebml.number(0x4285, 2);
        header.master(0x1a45dfa3, ebml);
        header.stream(0x18538067);
        write(header);
        segment = tell();
        // Valid Void elements until clean close, even if the process exits.
        body.reserveVoid(seekHead(0).size());
        info.number(0x2ad7b1, 1000000);
        info.text(0x4d80, "AnyGPU Solo AV2");
        info.text(0x5741, "OBS Studio");
        info.reserveVoid(11); // Float64 Duration, including the element ID and size
        body.master(0x1549a966, info);
        durationPos = segment + int64_t(body.size()) - 11;
        body.master(0x1654ae6b, tracks);
        write(body);
        if (std::fflush(file)) throw std::runtime_error("Matroska header flush failed");
    }

    void packet(unsigned num, int64_t pts, int32_t den, bool key, const uint8_t *data, size_t size) {
        if (!num || num >= 8 || !frameMs[num] || den <= 0)
            throw std::runtime_error("Invalid Matroska track or timebase");
        // libobs increments PTS by timebase_num. Rescale absolute ticks once,
        // retaining a shared origin (including negative AAC priming timestamps).
        const int64_t ns = (pts / den) * 1000000000 + (pts % den) * 1000000000 / den;
        if (cluster < 0) origin = ns;
        const double ms = double(ns - origin) / 1e6;
        const int64_t ts = std::llround(ms);
        duration = (std::max)(duration, ms + frameMs[num]);
        block.clear();
        if (cluster < 0 || (num == 1 && key) || ts - cluster >= 4000) {
            cluster = (std::max)(int64_t(0), ts);
            if (num == 1 && key) {
                Bytes position, point;
                position.number(0xf7, 1);
                position.number(0xf1, uint64_t(tell() - segment));
                point.number(0xb3, uint64_t(cluster));
                point.master(0xb7, position);
                cues.master(0xbb, point);
            }
            block.stream(0x1f43b675);
            block.number(0xe7, uint64_t(cluster));
        }
        if (ts - cluster < -32768) throw std::runtime_error("Non-monotonic OBS timestamp");
        block.id(0xa3);
        block.length(size + 4);
        block.push_back(uint8_t(0x80 | num));
        block.big(uint16_t(ts - cluster), 2);
        block.push_back(num != 1 || key ? 0x80 : 0);
        write(block);
        if (std::fwrite(data, 1, size, file) != size || std::fflush(file))
            throw std::runtime_error("Matroska packet write failed");
    }

    void finish() {
        if (cues.empty()) throw std::runtime_error("Recording contains no AV2 keyframe");
        Bytes index, time;
        const auto head = seekHead(uint64_t(tell() - segment));
        index.master(0x1c53bb6b, cues);
        write(index);
        time.real(0x4489, duration);
        seek(durationPos);
        write(time);
        seek(segment);
        write(head);
    }
};
} // namespace av2_mkv
