/*
 * AnyGPU Solo AV1 (pure Vulkan Compute) native FFmpeg encoder.
 * Zero CPU codec, zero NVENC/AMF/QSV/SVT-AV1 dependency.
 */

#include <inttypes.h>
#include <string.h>

#include "libavutil/mem.h"
#include "libavutil/opt.h"
#include "libavutil/pixfmt.h"

#include "avcodec.h"
#include "codec_internal.h"
#include "encode.h"

#include "solo_api.h"

typedef struct AnyGpuSoloContext {
    const AVClass *class;
    SoloEncoder   *enc;

    int      gpu;
    char    *preset;
    int      qindex;
    int      warmup;
    char    *queue_mode;
    int64_t  solo_flags;
    char    *asset_dir;
    uint32_t last_kbps;
} AnyGpuSoloContext;

static av_cold int anygpu_solo_init(AVCodecContext *avctx)
{
    AnyGpuSoloContext *ctx = avctx->priv_data;
    SoloConfig cfg;
    char err[256] = { 0 };
    char dname[256] = { 0 };

    if (avctx->width < 64 || avctx->width > 1920 || (avctx->width % 64) != 0 ||
        avctx->height < 8 || avctx->height > 1088 || (avctx->height % 2) != 0) {
        av_log(avctx, AV_LOG_ERROR,
               "AnyGPU Solo AV1 requires width 64..1920 (multiple of 64) and height 8..1088 (even); got %dx%d\n",
               avctx->width, avctx->height);
        return AVERROR(EINVAL);
    }

    solo_config_default(&cfg);
    cfg.device_index = (uint32_t)ctx->gpu;
    cfg.bit_depth = (avctx->pix_fmt == AV_PIX_FMT_YUV420P10LE || avctx->pix_fmt == AV_PIX_FMT_P010LE ||
                     avctx->pix_fmt == AV_PIX_FMT_YUV422P10LE || avctx->pix_fmt == AV_PIX_FMT_YUV444P10LE) ? 10 : 8;
    cfg.chroma_format = (avctx->pix_fmt == AV_PIX_FMT_YUV444P || avctx->pix_fmt == AV_PIX_FMT_YUV444P10LE) ? 444 :
                        (avctx->pix_fmt == AV_PIX_FMT_YUV422P || avctx->pix_fmt == AV_PIX_FMT_YUV422P10LE) ? 422 : 420;
    avctx->profile = cfg.chroma_format == 420 ? AV_PROFILE_AV1_MAIN :
                     cfg.chroma_format == 444 ? AV_PROFILE_AV1_HIGH : AV_PROFILE_AV1_PROFESSIONAL;
    cfg.width  = (uint32_t)avctx->width;
    cfg.height = (uint32_t)avctx->height;

    if (avctx->framerate.num > 0 && avctx->framerate.den > 0) {
        cfg.fps_num = (uint32_t)avctx->framerate.num;
        cfg.fps_den = (uint32_t)avctx->framerate.den;
    } else if (avctx->time_base.num > 0 && avctx->time_base.den > 0) {
        cfg.fps_num = (uint32_t)avctx->time_base.den;
        cfg.fps_den = (uint32_t)avctx->time_base.num;
    }

    if (ctx->solo_flags >= 0) {
        cfg.flags = (uint64_t)ctx->solo_flags;
    } else {
        uint64_t pf = solo_preset_flags(ctx->preset);
        if (!pf) {
            av_log(avctx, AV_LOG_ERROR, "Unknown preset '%s' (use quality, 10, 9, 8b, balanced, fast, or rule)\n",
                   ctx->preset ? ctx->preset : "");
            return AVERROR(EINVAL);
        }
        cfg.flags = pf;
    }

    if (ctx->qindex > 0 && avctx->bit_rate <= 0) {
        cfg.kbps = 0;
        cfg.qindex = (uint32_t)ctx->qindex;
    } else if (avctx->bit_rate > 0) {
        int64_t kbps = (avctx->bit_rate + 500) / 1000;
        if (kbps < 1) kbps = 1;
        if (kbps > 100000) kbps = 100000;
        cfg.kbps = (uint32_t)kbps;
        cfg.qindex = ctx->qindex > 0 ? (uint32_t)ctx->qindex : 160u;
    } else {
        cfg.kbps = 8000u;
        cfg.qindex = 160u;
    }
    ctx->last_kbps = cfg.kbps;

    cfg.gop = avctx->gop_size > 0 ? (uint32_t)avctx->gop_size : 120u;
    cfg.warmup = (uint32_t)ctx->warmup;
    cfg.asset_dir = ctx->asset_dir;

    if (ctx->queue_mode) {
        if (!strcmp(ctx->queue_mode, "compute"))
            cfg.queue_mode = SOLO_QUEUE_COMPUTE;
        else if (!strcmp(ctx->queue_mode, "graphics"))
            cfg.queue_mode = SOLO_QUEUE_GRAPHICS;
        else
            cfg.queue_mode = SOLO_QUEUE_AUTO;
    }

    ctx->enc = solo_create(&cfg, err, sizeof(err));
    if (!ctx->enc) {
        av_log(avctx, AV_LOG_ERROR, "solo_create failed: %s\n", err);
        return AVERROR_EXTERNAL;
    }

    if (avctx->flags & AV_CODEC_FLAG_GLOBAL_HEADER) {
        const uint8_t *sh = NULL;
        size_t sh_len = 0;
        if (!solo_get_sequence_header(ctx->enc, &sh, &sh_len) || !sh || !sh_len) {
            av_log(avctx, AV_LOG_ERROR, "Failed to extract AV1 sequence header OBU\n");
            return AVERROR_EXTERNAL;
        }
        avctx->extradata = av_mallocz(sh_len + AV_INPUT_BUFFER_PADDING_SIZE);
        if (!avctx->extradata)
            return AVERROR(ENOMEM);
        memcpy(avctx->extradata, sh, sh_len);
        avctx->extradata_size = (int)sh_len;
    }

    solo_get_device_name(ctx->enc, dname, sizeof(dname));
    av_log(avctx, AV_LOG_INFO,
           "Initialized AnyGPU Solo AV1: %ux%u @ %u/%u fps, dev='%s', mode=%s, %s, kbps=%u, gop=%u, flags=%"PRIu64"\n",
           cfg.width, cfg.height, cfg.fps_num, cfg.fps_den, dname,
           solo_get_input_mode(ctx->enc), solo_get_acceleration(ctx->enc), cfg.kbps, cfg.gop, cfg.flags);
    return 0;
}

static int anygpu_solo_encode(AVCodecContext *avctx, AVPacket *avpkt,
                              const AVFrame *frame, int *got_packet)
{
    AnyGpuSoloContext *ctx = avctx->priv_data;
    SoloPacket pkt;
    char err[256] = { 0 };
    int force_key;
    int ret;

    *got_packet = 0;
    if (!frame)
        return 0;

    force_key = (frame->pict_type == AV_PICTURE_TYPE_I);

    if (frame->format == AV_PIX_FMT_NV12 || frame->format == AV_PIX_FMT_P010LE) {
        ret = (frame->format == AV_PIX_FMT_P010LE ? solo_encode_p010 : solo_encode_nv12)(ctx->enc,
                               frame->data[0], frame->linesize[0],
                               frame->data[1], frame->linesize[1],
                               force_key, &pkt, err, sizeof(err));
    } else {
        ret = solo_encode_planar(ctx->enc,
                               frame->data[0], frame->linesize[0],
                               frame->data[1], frame->linesize[1],
                               frame->data[2], frame->linesize[2],
                               force_key, &pkt, err, sizeof(err));
    }
    if (ret != 0) {
        av_log(avctx, AV_LOG_ERROR, "AnyGPU Solo encode failed: %s\n", err);
        return AVERROR_EXTERNAL;
    }

    ret = ff_alloc_packet(avctx, avpkt, pkt.size);
    if (ret < 0)
        return ret;

    memcpy(avpkt->data, pkt.data, pkt.size);
    avpkt->pts = frame->pts;
    avpkt->dts = frame->pts;
    avpkt->duration = frame->duration;
    if (pkt.is_keyframe)
        avpkt->flags |= AV_PKT_FLAG_KEY;

    *got_packet = 1;
    return 0;
}

static av_cold int anygpu_solo_close(AVCodecContext *avctx)
{
    AnyGpuSoloContext *ctx = avctx->priv_data;
    solo_destroy(ctx->enc);
    ctx->enc = NULL;
    return 0;
}

#define OFFSET(x) offsetof(AnyGpuSoloContext, x)
#define VE (AV_OPT_FLAG_VIDEO_PARAM | AV_OPT_FLAG_ENCODING_PARAM)

static const AVOption anygpu_solo_options[] = {
    { "gpu",        "Vulkan GPU device index",                          OFFSET(gpu),        AV_OPT_TYPE_INT,    { .i64 = 0 },          0, 64,   VE },
    { "preset",     "Preset: quality (11), 10, 9, 8b, balanced (8A), fast (7B), rule (5)", OFFSET(preset), AV_OPT_TYPE_STRING, { .str = "quality" }, 0, 0,   VE },
    { "qindex",     "Fixed quantizer index (1..255, used when -b:v 0)", OFFSET(qindex),     AV_OPT_TYPE_INT,    { .i64 = 0 },          0, 255,  VE },
    { "warmup",     "Cold-start GPU warmup frames",                     OFFSET(warmup),     AV_OPT_TYPE_INT,    { .i64 = 0 },          0, 1000, VE },
    { "queue",      "Vulkan queue preference: auto, compute, graphics", OFFSET(queue_mode), AV_OPT_TYPE_STRING, { .str = "auto" },     0, 0,    VE },
    { "solo_flags", "Explicit Solo flag mask (-1 = use preset)",        OFFSET(solo_flags), AV_OPT_TYPE_INT64,  { .i64 = -1 },        -1, INT64_MAX, VE },
    { "asset_dir",  "Directory containing solo_v2.spv & av1_tables_v2.bin", OFFSET(asset_dir), AV_OPT_TYPE_STRING, { .str = NULL },    0, 0,    VE },
    { NULL }
};

static const AVClass anygpu_solo_class = {
    .class_name = "anygpu_solo_av1",
    .item_name  = av_default_item_name,
    .option     = anygpu_solo_options,
    .version    = LIBAVUTIL_VERSION_INT,
};

static const FFCodecDefault anygpu_solo_defaults[] = {
    { "b", "8M"  },
    { "g", "120" },
    { NULL }
};

const FFCodec ff_anygpu_solo_av1_encoder = {
    .p.name         = "anygpu_solo_av1",
    CODEC_LONG_NAME("AnyGPU Solo AV1 (Vulkan Compute)"),
    .p.type         = AVMEDIA_TYPE_VIDEO,
    .p.id           = AV_CODEC_ID_AV1,
    .priv_data_size = sizeof(AnyGpuSoloContext),
    .init           = anygpu_solo_init,
    FF_CODEC_ENCODE_CB(anygpu_solo_encode),
    .close          = anygpu_solo_close,
    .p.capabilities = AV_CODEC_CAP_DR1,
    .caps_internal  = FF_CODEC_CAP_INIT_CLEANUP,
    CODEC_PIXFMTS(AV_PIX_FMT_YUV420P, AV_PIX_FMT_NV12, AV_PIX_FMT_YUV420P10LE, AV_PIX_FMT_P010LE,
                  AV_PIX_FMT_YUV422P, AV_PIX_FMT_YUV422P10LE, AV_PIX_FMT_YUV444P, AV_PIX_FMT_YUV444P10LE),
    .color_ranges   = AVCOL_RANGE_MPEG,
    .p.priv_class   = &anygpu_solo_class,
    .defaults       = anygpu_solo_defaults,
};
