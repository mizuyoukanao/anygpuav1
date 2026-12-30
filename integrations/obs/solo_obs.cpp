// OBS Studio 30-33+ Pure-Vulkan-Compute Solo AV1 Encoder Plugin (Windows x64 & Linux x86-64).
// Zero CPU codec, zero NVENC/AMF/QSV/FFmpeg/SVT-AV1 dependency.
#include <obs-module.h>
#include "solo_api.h"

#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <vector>

OBS_DECLARE_MODULE()

MODULE_EXPORT const char *obs_module_description(void) {
    return "AnyGPU Solo AV1 pure Vulkan Compute encoder";
}

namespace {

struct SoloObsInstance {
    obs_encoder_t *obs = nullptr;
    SoloEncoder   *enc = nullptr;
    video_format   fmt = VIDEO_FORMAT_I420;
    uint32_t       fps_num = 60;
    uint32_t       fps_den = 1;
    bool           cbr = true;
    std::vector<uint8_t> header;
    std::vector<uint8_t> pkt_buf;

    ~SoloObsInstance() {
        solo_destroy(enc);
    }
};

const char *solo_obs_get_name(void *) {
    return "AnyGPU Solo AV1 (Vulkan Compute)";
}

void solo_obs_get_defaults(obs_data_t *s) {
    obs_data_set_default_int(s, "gpu", 0);
    obs_data_set_default_string(s, "preset", "quality");
    obs_data_set_default_string(s, "rate_control", "CBR");
    obs_data_set_default_int(s, "bitrate", 8000);
    obs_data_set_default_int(s, "qindex", 140);
    obs_data_set_default_int(s, "keyint_sec", 2);
    obs_data_set_default_int(s, "warmup", 8);
    obs_data_set_default_string(s, "queue_mode", "auto");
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

    obs_property_t *gpu_list = obs_properties_add_list(
        p, "gpu", "Vulkan GPU", OBS_COMBO_TYPE_LIST, OBS_COMBO_FORMAT_INT);
    SoloDeviceInfo devs[16]{};
    uint32_t count = solo_list_devices(devs, 16);
    if (count == 0) {
        obs_property_list_add_int(gpu_list, "Default GPU (0)", 0);
    } else {
        for (uint32_t i = 0; i < count && i < 16; i++) {
            char label[320];
            std::snprintf(label, sizeof(label), "[%u] %s", devs[i].index, devs[i].name);
            obs_property_list_add_int(gpu_list, label, static_cast<long long>(devs[i].index));
        }
    }

    obs_property_t *preset = obs_properties_add_list(
        p, "preset", "Preset", OBS_COMBO_TYPE_LIST, OBS_COMBO_FORMAT_STRING);
    obs_property_list_add_string(preset, "Quality (Phase 11 - Recommended)", "quality");
    obs_property_list_add_string(preset, "Phase 10", "10");
    obs_property_list_add_string(preset, "Phase 9", "9");
    obs_property_list_add_string(preset, "High (Phase 8B)", "8b");
    obs_property_list_add_string(preset, "Balanced (Phase 8A - Faster / iGPU)", "balanced");
    obs_property_list_add_string(preset, "Fast (Phase 7B)", "fast");
    obs_property_list_add_string(preset, "Legacy Rule v2 (Phase 5)", "rule");

    obs_property_t *rc = obs_properties_add_list(
        p, "rate_control", "Rate Control", OBS_COMBO_TYPE_LIST, OBS_COMBO_FORMAT_STRING);
    obs_property_list_add_string(rc, "CBR (Constant Bitrate)", "CBR");
    obs_property_list_add_string(rc, "CQP (Fixed Quantizer)", "CQP");
    obs_property_set_modified_callback(rc, solo_obs_rc_modified);

    obs_properties_add_int(p, "bitrate", "Bitrate (kbps)", 500, 100000, 250);
    obs_properties_add_int(p, "qindex", "Fixed Quantizer (qindex, lower = higher quality)", 20, 255, 1);
    obs_properties_add_int(p, "keyint_sec", "Keyframe Interval (seconds, 0 = auto 2s)", 0, 10, 1);
    obs_properties_add_int(p, "warmup", "Cold-Start Warmup Frames", 0, 32, 1);

    obs_property_t *qm = obs_properties_add_list(
        p, "queue_mode", "Vulkan Queue Preference", OBS_COMBO_TYPE_LIST, OBS_COMBO_FORMAT_STRING);
    obs_property_list_add_string(qm, "Auto (Prefer Async Compute)", "auto");
    obs_property_list_add_string(qm, "Async Compute", "compute");
    obs_property_list_add_string(qm, "Graphics+Compute", "graphics");

    return p;
}

video_format solo_format(video_format fmt) {
    switch (fmt) {
    case VIDEO_FORMAT_NV12:
    case VIDEO_FORMAT_P010:
    case VIDEO_FORMAT_I422:
    case VIDEO_FORMAT_I444: return fmt;
    default: return VIDEO_FORMAT_I420;
    }
}

void solo_obs_get_video_info(void *data, struct video_scale_info *info) {
    if (!info)
        return;
    info->format = data ? static_cast<SoloObsInstance *>(data)->fmt : solo_format(info->format);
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

    if (w < 64 || w > 1920 || (w % 64) != 0 || h < 8 || h > 1088 || (h % 2) != 0) {
        char msg[256];
        std::snprintf(msg, sizeof(msg),
                      "AnyGPU Solo AV1 requires width 64..1920 (multiple of 64) and height 8..1088 (even); got %ux%u",
                      w, h);
        obs_encoder_set_last_error(e, msg);
        blog(LOG_ERROR, "[anygpuav1_solo] %s", msg);
        return nullptr;
    }

    SoloConfig cfg;
    solo_config_default(&cfg);
    cfg.device_index = static_cast<uint32_t>(obs_data_get_int(s, "gpu"));
    const video_format format = solo_format(voi ? voi->format : VIDEO_FORMAT_I420);
    cfg.bit_depth = format == VIDEO_FORMAT_P010 ? 10 : 8;
    cfg.chroma_format = format == VIDEO_FORMAT_I444 ? 444 : format == VIDEO_FORMAT_I422 ? 422 : 420;
    cfg.width = w;
    cfg.height = h;
    cfg.fps_num = fps_num;
    cfg.fps_den = fps_den;

    const char *preset_str = obs_data_get_string(s, "preset");
    uint64_t pflags = solo_preset_flags(preset_str);
    cfg.flags = pflags ? pflags : SOLO_FLAGS_QUALITY;

    const char *rc = obs_data_get_string(s, "rate_control");
    bool cbr = !(rc && std::strcmp(rc, "CQP") == 0);
    if (cbr) {
        long long br = obs_data_get_int(s, "bitrate");
        if (br < 100) br = 100;
        if (br > 100000) br = 100000;
        cfg.kbps = static_cast<uint32_t>(br);
        cfg.qindex = 160;
    } else {
        long long qi = obs_data_get_int(s, "qindex");
        if (qi < 20) qi = 20;
        if (qi > 255) qi = 255;
        cfg.kbps = 0;
        cfg.qindex = static_cast<uint32_t>(qi);
    }

    long long keyint_sec = obs_data_get_int(s, "keyint_sec");
    if (keyint_sec <= 0) keyint_sec = 2;
    uint32_t gop = static_cast<uint32_t>((double(keyint_sec) * double(fps_num) / double(fps_den)) + 0.5);
    cfg.gop = gop ? gop : 120u;

    long long warmup = obs_data_get_int(s, "warmup");
    if (warmup < 0) warmup = 0;
    if (warmup > 1000) warmup = 1000;
    cfg.warmup = static_cast<uint32_t>(warmup);

    const char *qm = obs_data_get_string(s, "queue_mode");
    if (qm && std::strcmp(qm, "compute") == 0) cfg.queue_mode = SOLO_QUEUE_COMPUTE;
    else if (qm && std::strcmp(qm, "graphics") == 0) cfg.queue_mode = SOLO_QUEUE_GRAPHICS;
    else cfg.queue_mode = SOLO_QUEUE_AUTO;

    char err[256]{};
    SoloEncoder *enc = solo_create(&cfg, err, sizeof(err));
    if (!enc) {
        obs_encoder_set_last_error(e, err);
        blog(LOG_ERROR, "[anygpuav1_solo] init failed: %s", err);
        return nullptr;
    }

    auto *inst = new SoloObsInstance();
    inst->obs = e;
    inst->enc = enc;
    inst->fmt = format;
    inst->fps_num = fps_num;
    inst->fps_den = fps_den;
    inst->cbr = cbr;

    const uint8_t *sh = nullptr;
    size_t sh_len = 0;
    if (solo_get_sequence_header(enc, &sh, &sh_len) && sh && sh_len)
        inst->header.assign(sh, sh + sh_len);

    char dname[256]{};
    solo_get_device_name(enc, dname, sizeof(dname));
    blog(LOG_INFO,
         "[anygpuav1_solo] created: %ux%u @ %u/%u fps, dev='%s', mode=%s, %s, preset=%s, rc=%s, kbps=%u, gop=%u, hdr=%uB",
         w, h, fps_num, fps_den, dname, solo_get_input_mode(enc), solo_get_acceleration(enc),
         preset_str ? preset_str : "quality", cbr ? "CBR" : "CQP", cfg.kbps, cfg.gop,
         static_cast<unsigned>(inst->header.size()));
    return inst;
}

void solo_obs_destroy(void *data) {
    delete static_cast<SoloObsInstance *>(data);
}

bool solo_obs_update(void *data, obs_data_t *s) {
    auto *inst = static_cast<SoloObsInstance *>(data);
    if (!inst || !inst->enc || !inst->cbr)
        return true;
    long long br = obs_data_get_int(s, "bitrate");
    if (br < 100) br = 100;
    if (br > 100000) br = 100000;
    if (solo_set_bitrate(inst->enc, static_cast<uint32_t>(br)) != 0)
        return false;
    blog(LOG_INFO, "[anygpuav1_solo] dynamic bitrate updated to %lld kbps", br);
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

    SoloPacket pkt{};
    char err[256]{};
    int rc = -1;
    if (inst->fmt == VIDEO_FORMAT_NV12 || inst->fmt == VIDEO_FORMAT_P010) {
        rc = (inst->fmt == VIDEO_FORMAT_P010 ? solo_encode_p010 : solo_encode_nv12)(inst->enc,
                              f->data[0], static_cast<int>(f->linesize[0]),
                              f->data[1], static_cast<int>(f->linesize[1]),
                              0, &pkt, err, sizeof(err));
    } else {
        rc = solo_encode_planar(inst->enc,
                              f->data[0], static_cast<int>(f->linesize[0]),
                              f->data[1], static_cast<int>(f->linesize[1]),
                              f->data[2], static_cast<int>(f->linesize[2]),
                              0, &pkt, err, sizeof(err));
    }
    if (rc != 0) {
        blog(LOG_ERROR, "[anygpuav1_solo] encode failed: %s", err);
        return false;
    }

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

} // namespace

bool obs_module_load(void) {
    obs_encoder_info info{};
    info.id = "anygpuav1_solo";
    info.type = OBS_ENCODER_VIDEO;
    info.codec = "av1";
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
    return true;
}

void obs_module_unload(void) {}
