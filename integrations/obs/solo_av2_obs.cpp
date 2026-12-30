// OBS Studio 30-33+ Pure-Vulkan-Compute Solo AV2 Encoder Plugin (Windows x64 & Linux x86-64).
// Video encoding uses Vulkan. MP4 stream copy runs only after recording.
#include <obs-module.h>
#include "solo_av2_api.h"

#include "av2_mkv_muxer.hpp"
#include <util/pipe.h>
#include <atomic>
#include <cctype>
#include <chrono>
#include <memory>
#include <thread>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <vector>
#include <mutex>
#include <filesystem>
#include <new>

OBS_DECLARE_MODULE()

MODULE_EXPORT const char *obs_module_description(void) {
    return "AnyGPU Solo AV2 pure Vulkan Compute encoder";
}

namespace {

struct SoloObsInstance {
    obs_encoder_t *obs = nullptr;
    SoloAv2Encoder   *enc = nullptr;
    video_format   fmt = VIDEO_FORMAT_I420;
    uint32_t       fps_num = 60;
    uint32_t       fps_den = 1;
    bool           cbr = true;
    long long      request = 0;
    bool           force = false;
    std::vector<uint8_t> header;
    std::vector<uint8_t> pkt_buf;

    ~SoloObsInstance() {
        solo_av2_destroy(enc);
    }
};

const char *solo_obs_get_name(void *) {
    return "AnyGPU Solo AV2 (Vulkan Compute)";
}

void solo_obs_get_defaults(obs_data_t *s) {
    obs_data_set_default_int(s, "gpu", 0);
    obs_data_set_default_string(s, "preset", "quality");
    obs_data_set_default_string(s, "rate_control", "CBR");
    obs_data_set_default_int(s, "bitrate", 8000);
    obs_data_set_default_int(s, "qindex", 110);
    obs_data_set_default_int(s, "keyint_sec", 2);
    obs_data_set_default_int(s, "keyframe_request", 0);
}

bool solo_obs_rc_modified(obs_properties_t *props, obs_property_t *, obs_data_t *s) {
    const char *rc = obs_data_get_string(s, "rate_control");
    bool is_cqp = (rc && std::strcmp(rc, "CQP") == 0);
    obs_property_t *p_br = obs_properties_get(props, "bitrate");
    obs_property_t *p_qi = obs_properties_get(props, "qindex");
    if (p_br) obs_property_set_visible(p_br, !is_cqp);
    if (p_qi) obs_property_set_visible(p_qi, is_cqp);
    return true;
}

obs_properties_t *solo_obs_get_properties(void *) {
    obs_properties_t *p = obs_properties_create();

    obs_properties_add_int(p, "gpu", "Vulkan GPU index", 0, 64, 1);

    obs_property_t *preset = obs_properties_add_list(
        p, "preset", "Preset", OBS_COMBO_TYPE_LIST, OBS_COMBO_FORMAT_STRING);
    obs_property_list_add_string(preset, "Quality", "quality");
    obs_property_list_add_string(preset, "Quality 16x8", "balanced");
    obs_property_list_add_string(preset, "Fast", "fast");

    obs_property_t *rc = obs_properties_add_list(
        p, "rate_control", "Rate Control", OBS_COMBO_TYPE_LIST, OBS_COMBO_FORMAT_STRING);
    obs_property_list_add_string(rc, "CBR (Constant Bitrate)", "CBR");
    obs_property_list_add_string(rc, "CQP (Fixed Quantizer)", "CQP");
    obs_property_set_modified_callback(rc, solo_obs_rc_modified);

    obs_properties_add_int(p, "bitrate", "Bitrate (kbps)", 500, 100000, 250);
    obs_properties_add_int(p, "qindex", "Fixed Quantizer (qindex, lower = higher quality)", 1, 255, 1);
    obs_properties_add_int(p, "keyint_sec", "Keyframe Interval (seconds, 0 = auto 2s)", 0, 10, 1);
    return p;
}

void solo_obs_get_video_info(void *, struct video_scale_info *info) {
    if (!info)
        return;
    if (info->format != VIDEO_FORMAT_NV12 && info->format != VIDEO_FORMAT_I420)
        info->format = VIDEO_FORMAT_I420;
    info->colorspace = VIDEO_CS_709;
    info->range = VIDEO_RANGE_PARTIAL;
}

void *solo_obs_create(obs_data_t *s, obs_encoder_t *e) {
    video_t *video = obs_encoder_video(e);
    const struct video_output_info *voi = video ? video_output_get_info(video) : nullptr;
    uint32_t w = obs_encoder_get_width(e);
    uint32_t h = obs_encoder_get_height(e);
    uint32_t fps_num = (voi && voi->fps_num) ? voi->fps_num : 60u;
    uint32_t fps_den = (voi && voi->fps_den) ? voi->fps_den : 1u;

    SoloAv2Config cfg;
    solo_av2_config_default(&cfg);
    cfg.device_index = static_cast<uint32_t>(obs_data_get_int(s, "gpu"));
    cfg.width = w;
    cfg.height = h;
    cfg.fps_num = fps_num;
    cfg.fps_den = fps_den;

    const char *preset_str = obs_data_get_string(s, "preset");
    cfg.preset = preset_str;

    const char *rc = obs_data_get_string(s, "rate_control");
    bool cbr = !(rc && std::strcmp(rc, "CQP") == 0);
    if (cbr) {
        long long br = obs_data_get_int(s, "bitrate");
        if (br < 100) br = 100;
        if (br > 100000) br = 100000;
        cfg.kbps = static_cast<uint32_t>(br);
        cfg.qindex = 110;
    } else {
        long long qi = obs_data_get_int(s, "qindex");
        if (qi < 1) qi = 1;
        if (qi > 255) qi = 255;
        cfg.kbps = 0;
        cfg.qindex = static_cast<uint32_t>(qi);
    }

    long long keyint_sec = obs_data_get_int(s, "keyint_sec");
    if (keyint_sec <= 0) keyint_sec = 2;
    uint32_t gop = static_cast<uint32_t>((double(keyint_sec) * double(fps_num) / double(fps_den)) + 0.5);
    cfg.gop = gop ? gop : 120u;

    char err[256]{};
    SoloAv2Encoder *enc = solo_av2_create(&cfg, err, sizeof(err));
    if (!enc) {
        obs_encoder_set_last_error(e, err);
        blog(LOG_ERROR, "[anygpuav2_solo] init failed: %s", err);
        return nullptr;
    }

    auto *inst = new SoloObsInstance();
    inst->obs = e;
    inst->enc = enc;
    inst->fmt = (voi && voi->format == VIDEO_FORMAT_NV12) ? VIDEO_FORMAT_NV12 : VIDEO_FORMAT_I420;
    inst->fps_num = fps_num;
    inst->fps_den = fps_den;
    inst->cbr = cbr;

    const uint8_t *sh = nullptr;
    size_t sh_len = 0;
    if (solo_av2_get_extradata(enc, &sh, &sh_len) && sh && sh_len)
        inst->header.assign(sh, sh + sh_len);

    inst->request = obs_data_get_int(s, "keyframe_request");
    blog(LOG_INFO, "[anygpuav2_solo] %ux%u %u/%u fps, preset=%s", w, h, fps_num, fps_den, cfg.preset);
    return inst;
}

void solo_obs_destroy(void *data) {
    delete static_cast<SoloObsInstance *>(data);
}

bool solo_obs_update(void *data, obs_data_t *s) {
    auto *inst = static_cast<SoloObsInstance *>(data);
    if (!inst || !inst->enc) return false;
    const long long request = obs_data_get_int(s, "keyframe_request");
    if (request != inst->request) {
        inst->request = request;
        inst->force = true;
    }
    if (!inst->cbr)
        return true;
    long long br = obs_data_get_int(s, "bitrate");
    if (br < 100) br = 100;
    if (br > 100000) br = 100000;
    if (solo_av2_update_bitrate(inst->enc, static_cast<uint32_t>(br)) != 0)
        return false;
    blog(LOG_INFO, "[anygpuav2_solo] dynamic bitrate updated to %lld kbps", br);
    return true;
}

bool solo_obs_get_extra_data(void *data, uint8_t **extra_data, size_t *size) {
    auto *inst = static_cast<SoloObsInstance *>(data);
    if (!inst || inst->header.empty())
        return false;
    *extra_data = inst->header.data();
    *size = inst->header.size();
    return true;
}

bool solo_obs_encode(void *data, struct encoder_frame *f, struct encoder_packet *out, bool *received) {
    *received = false;
    if (!f)
        return true; // Zero-latency encoder: no buffered frames to flush.
    auto *inst = static_cast<SoloObsInstance *>(data);
    if (!inst || !inst->enc)
        return false;

    SoloAv2Packet pkt{};
    char err[256]{};
    int rc = -1;
    if (inst->fmt == VIDEO_FORMAT_NV12) {
        rc = solo_av2_encode_nv12(inst->enc,
                              f->data[0], static_cast<int>(f->linesize[0]),
                              f->data[1], static_cast<int>(f->linesize[1]),
                              inst->force, &pkt, err, sizeof(err));
    } else {
        rc = solo_av2_encode_i420(inst->enc,
                              f->data[0], static_cast<int>(f->linesize[0]),
                              f->data[1], static_cast<int>(f->linesize[1]),
                              f->data[2], static_cast<int>(f->linesize[2]),
                              inst->force, &pkt, err, sizeof(err));
    }
    if (rc != 0) {
        blog(LOG_ERROR, "[anygpuav2_solo] encode failed: %s", err);
        return false;
    }

    inst->force = false;
    inst->pkt_buf.assign(pkt.data, pkt.data + pkt.size);
    out->data = inst->pkt_buf.data();
    out->size = inst->pkt_buf.size();
    out->keyframe = (pkt.is_keyframe != 0);
    out->type = OBS_ENCODER_VIDEO;
    out->pts = f->pts;
    out->dts = f->pts;
    out->timebase_num = static_cast<int32_t>(inst->fps_den);
    out->timebase_den = static_cast<int32_t>(inst->fps_num);
    out->priority = out->keyframe ? 3 : 2;
    *received = true;
    return true;
}

namespace fs = std::filesystem;

// A/V outputs in libobs 33 require an audio encoder even when the caller
// requests only video (the capture flags argument is ignored). For legacy
// callers without audio, supply timing ticks from a private silent mix.
// No capture device, AAC encoder or dummy track in the file is involved.
constexpr const char *clockId = "anygpuav2_video_clock";
void registerClock() {
    obs_encoder_info info{};
    info.id = clockId;
    info.type = OBS_ENCODER_AUDIO;
    info.codec = "anygpuav2_clock";
    info.caps = OBS_ENCODER_CAP_INTERNAL;
    info.get_name = [](void *) { return "AnyGPU AV2 internal video clock"; };
    info.create = [](obs_data_t *, obs_encoder_t *e) -> void * { return e; };
    info.destroy = [](void *) {};
    info.get_frame_size = [](void *) -> size_t { return AUDIO_OUTPUT_FRAMES; };
    info.encode = [](void *, encoder_frame *frame, encoder_packet *pkt, bool *received) {
        *received = frame != nullptr;
        if (frame) {
            pkt->type = OBS_ENCODER_AUDIO;
            pkt->data = frame->data[0];
            pkt->size = 1;
            pkt->pts = pkt->dts = frame->pts;
        }
        return true;
    };
    obs_register_encoder(&info);
}

fs::path ffmpegPath() {
#ifdef _WIN32
    constexpr const char *name = "ffmpeg.exe";
    if (const auto *env = _wgetenv(L"SOLO_AV2_FFMPEG"); env && *env) return fs::absolute(env);
#else
    constexpr const char *name = "ffmpeg";
    if (const auto *env = std::getenv("SOLO_AV2_FFMPEG"); env && *env) return fs::absolute(env);
#endif
    const auto dir = fs::u8path(obs_get_module_binary_path(obs_current_module())).parent_path();
    auto exe = dir / "anygpuav2_ffmpeg" / name;
    if (!fs::is_regular_file(exe) && dir.filename() == "obs-solo-av2")
        exe = dir.parent_path() / "av2-player" / name;
    return exe;
}

void remux(const fs::path &source, const fs::path &dest) {
    const auto exe = ffmpegPath();
    if (!fs::is_regular_file(exe))
        throw std::runtime_error("AV2 FFmpeg missing. Check anygpuav2_ffmpeg or SOLO_AV2_FFMPEG");
    auto input = source.u8string(), output = dest.u8string();
    blog(LOG_INFO, "[anygpuav2_solo] Remuxing %s with %s", input.c_str(), exe.u8string().c_str());
    auto *args = os_process_args_create(exe.u8string().c_str());
    for (const char *arg : {"-nostdin", "-v", "error", "-xerror", "-n", "-i", input.c_str(),
                            "-map", "0", "-c", "copy", "-movflags", "+faststart", "-f", "mp4", output.c_str()})
        os_process_args_add_arg(args, arg);
    auto *pipe = os_process_pipe_create2(args, "r");
    os_process_args_destroy(args);
    if (!pipe) throw std::runtime_error("Cannot start AV2 FFmpeg");
    uint8_t buf[1024];
    while (size_t n = os_process_pipe_read_err(pipe, buf, sizeof(buf) - 1)) {
        buf[n] = 0;
        blog(LOG_ERROR, "[anygpuav2_solo] FFmpeg: %s", reinterpret_cast<char *>(buf));
    }
    if (os_process_pipe_destroy(pipe) != 0 || !fs::is_regular_file(dest) || !fs::file_size(dest))
        throw std::runtime_error("AV2 MP4 remux failed");
    std::error_code ec;
    if (!fs::remove(source, ec))
        blog(LOG_WARNING, "[anygpuav2_solo] Could not remove intermediate %s", input.c_str());
}

struct FileOutput {
    obs_output_t *output;
    std::mutex lock;
    FILE *file = nullptr;
    std::unique_ptr<av2_mkv::Muxer> mux;
    fs::path path, recording;
    std::string format;
    unsigned tracks[MAX_OUTPUT_AUDIO_ENCODERS]{};
    audio_t *clockAudio = nullptr;
    obs_encoder_t *clockEncoder = nullptr;
    std::atomic<unsigned> ticks{0};

    explicit FileOutput(obs_output_t *o) : output(o) {}
    ~FileOutput() {
        close();
        if (clockEncoder) obs_encoder_release(clockEncoder);
        if (clockAudio) audio_output_close(clockAudio);
    }
    bool close() {
        mux.reset();
        FILE *f = file;
        file = nullptr;
        return !f || std::fclose(f) == 0;
    }
    void error(const char *msg) const {
        blog(LOG_ERROR, "[anygpuav2_solo] %s (%s)", msg, recording.u8string().c_str());
        obs_output_set_last_error(output, msg);
    }
    void attachClock() {
        if (!clockAudio) {
            audio_output_info ai{};
            ai.name = "AV2 video clock";
            ai.samples_per_sec = 48000;
            ai.speakers = SPEAKERS_MONO;
            ai.format = AUDIO_FORMAT_FLOAT_PLANAR;
            ai.input_param = this;
            ai.input_callback = [](void *data, uint64_t start, uint64_t, uint64_t *ts,
                                   uint32_t active, audio_output_data *) {
                *ts = start;
                if (active) ++static_cast<FileOutput *>(data)->ticks;
                return true;
            };
            if (audio_output_open(&clockAudio, &ai) != AUDIO_OUTPUT_SUCCESS)
                throw std::runtime_error("Cannot open video clock");
        }
        if (!clockEncoder) {
            clockEncoder = obs_audio_encoder_create(clockId, "AV2 clock", nullptr, 0, nullptr);
            if (!clockEncoder) throw std::runtime_error("Cannot create video clock");
            obs_encoder_set_audio(clockEncoder, clockAudio);
        }
        ticks = 0;
        obs_output_set_audio_encoder(output, clockEncoder, 0);
    }

    void open(obs_data_t *settings) {
        const char *name = obs_data_get_string(settings, "path");
        if (!name || !*name) throw std::runtime_error("Choose an AV2 recording path");
        path = fs::absolute(fs::u8path(name));
        format = obs_data_get_string(settings, "format");
        if (format.empty()) format = path.extension().u8string();
        if (!format.empty() && format.front() == '.') format.erase(0, 1);
        for (auto &ch : format) ch = char(std::tolower(static_cast<unsigned char>(ch)));
        if (format != "mkv" && format != "mp4" && format != "obu")
            throw std::runtime_error("Choose MKV, MP4 or OBU for AV2 recording");
        recording = path;
        if (format == "mp4") recording += ".tmp.mkv";
        if (fs::exists(path) || fs::exists(recording))
            throw std::runtime_error("AV2 recording already exists");
        auto *video = obs_output_get_video_encoder(output);
        if (!video || std::strcmp(obs_encoder_get_codec(video), "av2"))
            throw std::runtime_error("AV2 video encoder required");
        if (clockEncoder && obs_output_get_audio_encoder(output, 0) == clockEncoder)
            obs_output_set_audio_encoder(output, nullptr, 0);
        unsigned count = 0;
        for (size_t i = 0; i < MAX_OUTPUT_AUDIO_ENCODERS; ++i) {
            auto *audio = obs_output_get_audio_encoder(output, i);
            if (audio && std::strcmp(obs_encoder_get_codec(audio), "aac"))
                throw std::runtime_error("AV2 recording requires AAC audio");
            tracks[i] = audio ? 2 + count++ : 0;
        }
        if (!count && !obs_output_can_begin_data_capture(output, OBS_OUTPUT_VIDEO)) attachClock();
        if (!obs_output_can_begin_data_capture(output, 0) || !obs_output_initialize_encoders(output, 0))
            throw std::runtime_error("Cannot initialize AV2 recording encoders");
#ifdef _WIN32
        file = _wfopen(recording.c_str(), L"wbx");
#else
        file = std::fopen(recording.c_str(), "wbx");
#endif
        if (!file) throw std::runtime_error("Cannot create AV2 recording");
        if (format == "obu") return;
        mux = std::make_unique<av2_mkv::Muxer>(file);
        const auto *vi = video_output_get_info(obs_encoder_video(video));
        uint8_t *extra = nullptr;
        size_t n = 0;
        if (!vi || !vi->fps_num || !vi->fps_den || !obs_encoder_get_extra_data(video, &extra, &n) ||
            !extra || n < 4 || extra[0] || extra[1])
            throw std::runtime_error("Missing AV2 configuration record");
        mux->video(obs_encoder_get_width(video), obs_encoder_get_height(video),
                   vi->fps_num, vi->fps_den, extra, n);
        for (size_t i = 0; i < MAX_OUTPUT_AUDIO_ENCODERS; ++i) {
            if (!tracks[i]) continue;
            auto *a = obs_output_get_audio_encoder(output, i);
            const auto rate = obs_encoder_get_sample_rate(a);
            const auto channels = audio_output_get_channels(obs_encoder_audio(a));
            const auto samples = obs_encoder_get_frame_size(a);
            if (!rate || !channels || !samples || !obs_encoder_get_extra_data(a, &extra, &n) || !extra || n < 2)
                throw std::runtime_error("Missing AAC AudioSpecificConfig");
            mux->audio(tracks[i], rate, channels, samples, extra, n);
        }
        mux->begin();
    }
};

bool startFile(void *data) {
    auto &s = *static_cast<FileOutput *>(data);
    std::unique_ptr<obs_data_t, decltype(&obs_data_release)> settings(
        obs_output_get_settings(s.output), obs_data_release);
    try {
        s.open(settings.get());
        if (!obs_output_begin_data_capture(s.output, 0)) throw std::runtime_error("Cannot start AV2 capture");
        // libobs discards video received before the first paired audio tick.
        if (s.clockEncoder && obs_output_get_audio_encoder(s.output, 0) == s.clockEncoder)
            for (int i = 0; i < 250 && s.ticks < 2; ++i)
                std::this_thread::sleep_for(std::chrono::milliseconds(1));
        blog(LOG_INFO, "[anygpuav2_solo] Recording %s", s.recording.u8string().c_str());
        return true;
    } catch (const std::exception &e) {
        s.error(e.what());
        if (s.file) {
            s.close();
            std::error_code ec;
            fs::remove(s.recording, ec);
        }
        return false;
    }
}

void stopFile(void *data, uint64_t) {
    auto &s = *static_cast<FileOutput *>(data);
    try {
        bool saved;
        {
            std::lock_guard<std::mutex> guard(s.lock);
            saved = s.file != nullptr;
            if (s.mux) s.mux->finish();
            if (!s.close()) throw std::runtime_error("AV2 recording close failed");
        }
        // Do not hold the libobs packet callback (and the shared audio mix)
        // while FFmpeg copies a potentially large recording.
        if (saved) {
            if (s.format == "mp4") remux(s.recording, s.path);
            blog(LOG_INFO, "[anygpuav2_solo] Saved %s", s.path.u8string().c_str());
        }
    } catch (const std::exception &e) {
        {
            std::lock_guard<std::mutex> guard(s.lock);
            s.close();
        }
        s.error(e.what());
        if (s.format == "mp4")
            blog(LOG_ERROR, "[anygpuav2_solo] Preserved MKV: %s", s.recording.u8string().c_str());
        obs_output_signal_stop(s.output, OBS_OUTPUT_ERROR);
        return;
    }
    obs_output_end_data_capture(s.output);
}

void writeFile(void *data, encoder_packet *pkt) {
    auto &s = *static_cast<FileOutput *>(data);
    {
        std::lock_guard<std::mutex> guard(s.lock);
        if (!s.file) return;
        try {
            if (!pkt || !pkt->data || !pkt->size) throw std::runtime_error("AV2 encoder failed");
            const bool video = pkt->type == OBS_ENCODER_VIDEO;
            if (s.mux) {
                const auto track = video ? 1 : (pkt->track_idx < MAX_OUTPUT_AUDIO_ENCODERS ?
                                                s.tracks[pkt->track_idx] : 0);
                if (track) s.mux->packet(track, pkt->pts, pkt->timebase_den, pkt->keyframe, pkt->data, pkt->size);
            } else if (video && std::fwrite(pkt->data, 1, pkt->size, s.file) != pkt->size) {
                throw std::runtime_error("OBU write failed");
            }
            return;
        } catch (const std::exception &e) {
            s.close();
            s.error(e.what());
        }
    }
    obs_output_signal_stop(s.output, pkt ? OBS_OUTPUT_ERROR : OBS_OUTPUT_ENCODE_ERROR);
}
} // namespace

bool obs_module_load(void) {
    obs_encoder_info info{};
    info.id = "anygpuav2_solo";
    info.type = OBS_ENCODER_VIDEO;
    info.codec = "av2";
    info.get_name = solo_obs_get_name;
    info.create = solo_obs_create;
    info.destroy = solo_obs_destroy;
    info.encode = solo_obs_encode;
    info.get_defaults = solo_obs_get_defaults;
    info.get_properties = solo_obs_get_properties;
    info.update = solo_obs_update;
    info.get_extra_data = solo_obs_get_extra_data;
    info.get_video_info = solo_obs_get_video_info;
    info.caps = OBS_ENCODER_CAP_DYN_BITRATE;
    obs_register_encoder(&info);
    registerClock();
    obs_output_info file{};
    file.id = "anygpuav2_file_output";
    file.flags = OBS_OUTPUT_ENCODED | OBS_OUTPUT_AV | OBS_OUTPUT_MULTI_TRACK;
    file.encoded_audio_codecs = "aac";
    file.encoded_video_codecs = "av2";
    file.get_name = [](void *) { return "AnyGPU AV2 Recording (MKV, MP4, OBU)"; };
    file.create = [](obs_data_t *, obs_output_t *o) -> void * { return new (std::nothrow) FileOutput(o); };
    file.destroy = [](void *s) { delete static_cast<FileOutput *>(s); };
    file.start = startFile;
    file.stop = stopFile;
    file.encoded_packet = writeFile;
    obs_register_output(&file);
    return true;
}

void obs_module_unload(void) {}
