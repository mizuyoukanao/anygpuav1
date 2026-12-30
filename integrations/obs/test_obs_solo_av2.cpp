// Standalone ABI test harness for anygpuav2_solo OBS plugin.
// Provides minimal libobs stubs so the exact OBS plugin code path (obs_module_load,
// get_defaults, get_properties, create, get_extra_data, update, encode, destroy)
// is exercised end-to-end without requiring an interactive OBS Studio GUI.
#include <obs-module.h>
#include <util/pipe.h>
#include <cstdarg>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <map>
#include <string>
#include <vector>

struct obs_data {
    std::map<std::string, long long> ints;
    std::map<std::string, std::string> strs;
};
struct obs_property {
    std::string name;
    bool visible = true;
};
struct obs_properties {
    std::vector<obs_property *> items;
    ~obs_properties() {
        for (auto *p : items) delete p;
    }
};
struct video_output {
    video_output_info info{};
};
struct obs_encoder {
    uint32_t w = 1920, h = 1080;
    video_output *video = nullptr;
    std::string last_error;
    void *instance = nullptr;
};

struct obs_output {
    obs_data settings;
    obs_encoder_t *encoder;
    bool active = false;
};
static obs_output_info writer{};
static obs_encoder_info g_registered{};
static bool g_has_registered = false;

extern "C" {
obs_encoder_t *obs_output_get_audio_encoder(const obs_output_t *, size_t) { return nullptr; }
void obs_output_set_audio_encoder(obs_output_t *, obs_encoder_t *, size_t) { std::abort(); }
bool obs_encoder_get_extra_data(const obs_encoder_t *e, uint8_t **p, size_t *n) {
    return g_registered.get_extra_data(e->instance, p, n);
}
audio_t *obs_encoder_audio(const obs_encoder_t *) { std::abort(); }
uint32_t obs_encoder_get_sample_rate(const obs_encoder_t *) { std::abort(); }
size_t obs_encoder_get_frame_size(const obs_encoder_t *) { std::abort(); }
size_t audio_output_get_channels(const audio_t *) { std::abort(); }
int audio_output_open(audio_t **, audio_output_info *) { std::abort(); }
void audio_output_close(audio_t *) { std::abort(); }
obs_encoder_t *obs_audio_encoder_create(const char *, const char *, obs_data_t *, size_t, obs_data_t *) { std::abort(); }
void obs_encoder_set_audio(obs_encoder_t *, audio_t *) { std::abort(); }
void obs_encoder_release(obs_encoder_t *) { std::abort(); }
const char *obs_get_module_binary_path(obs_module_t *) { std::abort(); }
os_process_args_t *os_process_args_create(const char *) { std::abort(); }
void os_process_args_add_arg(os_process_args_t *, const char *) { std::abort(); }
void os_process_args_destroy(os_process_args_t *) { std::abort(); }
os_process_pipe_t *os_process_pipe_create2(const os_process_args_t *, const char *) { std::abort(); }
size_t os_process_pipe_read_err(os_process_pipe_t *, uint8_t *, size_t) { std::abort(); }
int os_process_pipe_destroy(os_process_pipe_t *) { std::abort(); }
void obs_register_output_s(const obs_output_info *info, size_t) { writer = *info; }
obs_encoder_t *obs_output_get_video_encoder(const obs_output_t *o) { return o->encoder; }
const char *obs_encoder_get_codec(const obs_encoder_t *) { return g_registered.codec; }
bool obs_output_can_begin_data_capture(const obs_output_t *o, uint32_t) { return !o->active; }
bool obs_output_initialize_encoders(obs_output_t *, uint32_t) { return true; }
bool obs_output_begin_data_capture(obs_output_t *o, uint32_t) { return o->active = true; }
void obs_output_end_data_capture(obs_output_t *o) { o->active = false; }
void obs_output_signal_stop(obs_output_t *, int) { std::abort(); }
void obs_output_set_last_error(obs_output_t *, const char *msg) { std::fprintf(stderr, "%s\\n", msg); }
obs_data_t *obs_output_get_settings(const obs_output_t *o) { return const_cast<obs_data_t *>(&o->settings); }
void obs_data_release(obs_data_t *) {}

void blog(int, const char *fmt, ...) {
    va_list ap;
    va_start(ap, fmt);
    std::vfprintf(stderr, fmt, ap);
    std::fprintf(stderr, "\n");
    va_end(ap);
}
void obs_register_encoder_s(const struct obs_encoder_info *info, size_t) {
    if (info->type != OBS_ENCODER_VIDEO) return;
    g_registered = *info;
    g_has_registered = true;
}
void obs_data_set_default_int(obs_data_t *d, const char *n, long long v) {
    if (!d->ints.count(n)) d->ints[n] = v;
}
void obs_data_set_default_string(obs_data_t *d, const char *n, const char *v) {
    if (!d->strs.count(n)) d->strs[n] = v ? v : "";
}
long long obs_data_get_int(obs_data_t *d, const char *n) {
    auto it = d->ints.find(n);
    return it != d->ints.end() ? it->second : 0;
}
const char *obs_data_get_string(obs_data_t *d, const char *n) {
    auto it = d->strs.find(n);
    return it != d->strs.end() ? it->second.c_str() : "";
}
obs_properties_t *obs_properties_create(void) { return new obs_properties(); }
void obs_properties_destroy(obs_properties_t *p) { delete p; }
obs_property_t *obs_properties_add_list(obs_properties_t *p, const char *n, const char *, enum obs_combo_type, enum obs_combo_format) {
    auto *prop = new obs_property{n, true};
    p->items.push_back(prop);
    return prop;
}
obs_property_t *obs_properties_add_int(obs_properties_t *p, const char *n, const char *, int, int, int) {
    auto *prop = new obs_property{n, true};
    p->items.push_back(prop);
    return prop;
}
obs_property_t *obs_properties_get(obs_properties_t *p, const char *n) {
    for (auto *x : p->items)
        if (x->name == n) return x;
    return nullptr;
}
size_t obs_property_list_add_int(obs_property_t *, const char *, long long) { return 0; }
size_t obs_property_list_add_string(obs_property_t *, const char *, const char *) { return 0; }
void obs_property_set_modified_callback(obs_property_t *, obs_property_modified_t) {}
void obs_property_set_visible(obs_property_t *p, bool v) { if (p) p->visible = v; }
video_t *obs_encoder_video(const obs_encoder_t *e) { return e->video; }
const struct video_output_info *video_output_get_info(const video_t *v) { return &v->info; }
uint32_t obs_encoder_get_width(const obs_encoder_t *e) { return e->w; }
uint32_t obs_encoder_get_height(const obs_encoder_t *e) { return e->h; }
void obs_encoder_set_last_error(obs_encoder_t *e, const char *m) { e->last_error = m ? m : ""; }
}

int main(int argc, char **argv) {
    if (argc < 6) {
        std::fprintf(stderr, "usage: test_obs_solo_av2 input.yuv output.obu width height frames [device] [kbps]\n");
        return 2;
    }
    const char *in_path = argv[1];
    const char *out_path = argv[2];
    uint32_t w = std::strtoul(argv[3], nullptr, 10);
    uint32_t h = std::strtoul(argv[4], nullptr, 10);
    uint32_t n = std::strtoul(argv[5], nullptr, 10);
    long long dev = argc >= 7 ? std::strtoll(argv[6], nullptr, 10) : 0;
    long long kbps = argc >= 8 ? std::strtoll(argv[7], nullptr, 10) : 8000;

    if (!obs_module_load() || !g_has_registered) {
        std::fprintf(stderr, "obs_module_load failed\n");
        return 1;
    }
    std::printf("OBS plugin loaded: id='%s' codec='%s' name='%s' caps=0x%x\n",
                g_registered.id, g_registered.codec, g_registered.get_name(nullptr), g_registered.caps);

    obs_data settings{};
    g_registered.get_defaults(&settings);
    settings.ints["gpu"] = dev;
    settings.ints["bitrate"] = kbps;

    obs_properties_t *props = g_registered.get_properties(nullptr);
    std::printf("OBS properties count: %zu\n", props->items.size());
    obs_properties_destroy(props);

    video_output vo{};
    vo.info.width = w;
    vo.info.height = h;
    vo.info.fps_num = argc >= 9 ? std::strtoul(argv[8], nullptr, 10) : 60;
    vo.info.fps_den = argc >= 10 ? std::strtoul(argv[9], nullptr, 10) : 1;
    vo.info.format = VIDEO_FORMAT_I420;
    vo.info.colorspace = VIDEO_CS_709;
    vo.info.range = VIDEO_RANGE_PARTIAL;

    obs_encoder enc_ctx{};
    enc_ctx.w = w;
    enc_ctx.h = h;
    enc_ctx.video = &vo;

    void *inst = g_registered.create(&settings, &enc_ctx);
    enc_ctx.instance = inst;
    if (!inst) {
        std::fprintf(stderr, "create failed: %s\n", enc_ctx.last_error.c_str());
        return 1;
    }

    uint8_t *extra = nullptr;
    size_t extra_len = 0;
    if (!g_registered.get_extra_data(inst, &extra, &extra_len) || extra_len < 4 || extra[0] || extra[1] || extra[3] != 4) {
        std::fprintf(stderr, "invalid get_extra_data: %zu\n", extra_len);
        g_registered.destroy(inst);
        return 1;
    }
    std::printf("OBS get_extra_data OK: %zu bytes (0x%02x)\n", extra_len, extra[0]);

    FILE *fin = std::fopen(in_path, "rb");
    obs_output output{};
    output.encoder = &enc_ctx;
    output.settings.strs["path"] = out_path;
    if (!fin || !writer.id || std::strcmp(writer.id, "anygpuav2_file_output")) return 1;
    if (writer.flags != (OBS_OUTPUT_AV | OBS_OUTPUT_ENCODED | OBS_OUTPUT_MULTI_TRACK) ||
        std::strcmp(writer.encoded_audio_codecs, "aac") || std::strcmp(writer.encoded_video_codecs, "av2")) return 1;
    void *file = writer.create(&output.settings, &output);
    if (!file || !writer.start(file) || !output.active) return 1;

    const size_t y_bytes = size_t(w) * h;
    const size_t c_bytes = y_bytes / 4;
    const size_t frame_bytes = y_bytes + 2 * c_bytes;
    std::vector<uint8_t> raw(frame_bytes);

    for (uint32_t i = 0; i < n; i++) {
        if (std::fread(raw.data(), 1, frame_bytes, fin) != frame_bytes) {
            std::fprintf(stderr, "short read %u\n", i);
            return 1;
        }
        encoder_frame ef{};
        ef.data[0] = raw.data();
        ef.data[1] = raw.data() + y_bytes;
        ef.data[2] = raw.data() + y_bytes + c_bytes;
        ef.linesize[0] = w;
        ef.linesize[1] = w / 2;
        ef.linesize[2] = w / 2;
        ef.pts = (int64_t(i) + 1234567) * vo.info.fps_den;
        encoder_packet pkt{};
        bool received = false;
        if (!g_registered.encode(inst, &ef, &pkt, &received) || !received || pkt.size == 0) {
            std::fprintf(stderr, "encode failed at %u\n", i);
            return 1;
        }
        if (!i && (pkt.size < extra_len || memcmp(extra+2, pkt.data+2, extra_len-2))) return 1;
        writer.encoded_packet(file, &pkt);
    }
    std::fclose(fin);
    writer.stop(file, 0);
    if (output.active) return 1;
    writer.destroy(file);

    // Test dynamic bitrate update
    settings.ints["bitrate"] = 4000;
    settings.ints["keyframe_request"] = 1;
    if (!g_registered.update(inst, &settings)) {
        std::fprintf(stderr, "update failed\n");
        return 1;
    }

    encoder_frame probe{};
    probe.data[0] = raw.data();
    probe.data[1] = raw.data() + y_bytes;
    probe.data[2] = raw.data() + y_bytes + c_bytes;
    probe.linesize[0] = w;
    probe.linesize[1] = probe.linesize[2] = w/2;
    probe.pts = n;
    encoder_packet forced{};
    bool received = false;
    if (!g_registered.encode(inst, &probe, &forced, &received) || !received || !forced.keyframe) return 1;
    g_registered.destroy(inst);
    obs_module_unload();
    std::printf("OBS Solo plugin test PASS (%u frames)\n", n);
    return 0;
}
