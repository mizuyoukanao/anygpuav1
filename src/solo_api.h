#ifndef ANYGPUAV1_SOLO_API_H
#define ANYGPUAV1_SOLO_API_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/* Verified Solo GPU AV1 preset flag masks (64-bit; every mask up to Phase 10 fits in 32 bits) */
#define SOLO_FLAGS_PHASE11  8356593575ull /* Phase 11: propagated motion field, switchable SHARP filter, parallel tokens */
#define SOLO_FLAGS_EXPERIMENT 226492480u /* optional Phase 11 additions: compound (23), TX set (24/27), perceptual AQ (26), thorough ME (6) */
#define SOLO_FLAGS_PHASE10   4061626279u /* Phase 10: context-aware RD quantizer, layered quality, donor-tile CDFs */
#define SOLO_FLAGS_PHASE9    1914142631u /* Phase 9: unlocked 256px ME, 7-mode Intra, 5-mode Chroma, proj GOLDEN, Wave64 CDEF */
#define SOLO_FLAGS_EXPERIMENT_ME 64ull /* Phase 11 thorough ME: dense search on every 16x16 block (+0.2 VMAF, -4% fps) */
#define SOLO_FLAGS_EXPERIMENT_FILTER_MARGIN (1ull << 37) /* Phase 11 experiment: filter switch margin step/16 instead of 3*step/32 */
#define SOLO_FLAGS_EXPERIMENT_DB_STRONG (1ull << 39) /* Phase 11 experiment: deblock level *5/4 */
#define SOLO_FLAGS_EXPERIMENT_COOP4 (1ull << 45) /* Phase 11 speed experiment: four parallel CDF adapters in the pipelined range stage */
#define SOLO_FLAG_PHASE13 (1ull << 46)
#define SOLO_FLAGS_PHASE13 (SOLO_FLAGS_PHASE11 | SOLO_FLAGS_EXPERIMENT_COOP4 | SOLO_FLAG_PHASE13)
#define SOLO_FLAGS_QUALITY   SOLO_FLAGS_PHASE11
#define SOLO_FLAGS_PHASE8B    840400807u /* Phase 8B: full 16x16 ME, chroma 3-mode ADST, balanced 60 tiles, Jev v2 */
#define SOLO_FLAGS_BALANCED   303529895u /* Phase 8A: balanced 60 tiles, Jev v2 (faster on iGPUs / older GPUs) */
#define SOLO_FLAGS_FAST        35094439u /* Phase 7B: Jev v2, legacy tile grid */
#define SOLO_FLAGS_RULE_V2       491431u /* Phase 5: rule-based 8x8 split + 32x32 TX */
#define SOLO_FLAGS_DEFAULT   UINT64_MAX /* the 32-bit value 0xFFFFFFFF of earlier versions is accepted too */

typedef enum SoloQueueMode {
    SOLO_QUEUE_AUTO     = 0,
    SOLO_QUEUE_COMPUTE  = 1,
    SOLO_QUEUE_GRAPHICS = 2
} SoloQueueMode;

typedef enum SoloInputMode {
    SOLO_INPUT_AUTO   = 0,
    SOLO_INPUT_CACHED = 1,
    SOLO_INPUT_WC     = 2,
    SOLO_INPUT_REBAR  = 3
} SoloInputMode;

typedef enum SoloRangeCoop {
    SOLO_RANGE_COOP_AUTO = -1,
    SOLO_RANGE_COOP_OFF  =  0,
    SOLO_RANGE_COOP_ON   =  1
} SoloRangeCoop;

typedef struct SoloDeviceInfo {
    uint32_t index;
    uint32_t vendor_id;
    uint32_t device_id;
    uint32_t device_type; /* VkPhysicalDeviceType: 1=iGPU, 2=dGPU, 3=vGPU, 4=CPU */
    char     name[256];
} SoloDeviceInfo;

typedef struct SoloConfig {
    uint32_t    device_index;
    uint32_t    width;        /* 64..1920, multiple of 64 */
    uint32_t    height;       /* 8..1088, even for extended formats, multiple of 8 for 8-bit 420 */
    uint32_t    fps_num;      /* Frame rate numerator (default 60 if 0) */
    uint32_t    fps_den;      /* Frame rate denominator (default 1 if 0) */
    uint32_t    kbps;         /* Target bitrate in kbps (0 = fixed qindex mode, 1..100000 = CBR) */
    uint32_t    qindex;       /* Initial/fixed quantizer index 1..255 (default 160 if 0) */
    uint32_t    gop;          /* Keyframe interval in frames (default 120 if 0) */
    uint32_t    deadzone;     /* Quantization deadzone 32..128 (default 48 if 0) */
    /* Occupy the previous alignment gap before flags on x64. */
    uint16_t    bit_depth;    /* 0/8 or 10 */
    uint16_t    chroma_format; /* 0/420, 422 or 444 */
    uint64_t    flags;        /* SOLO_FLAGS_* or SOLO_FLAGS_DEFAULT (Quality) */
    uint32_t    warmup;       /* Cold-start warmup frames (0..1000) */
    int32_t     queue_mode;   /* SoloQueueMode */
    int32_t     input_mode;   /* SoloInputMode */
    int32_t     range_coop;   /* SoloRangeCoop (-1=auto, 0=off, 1=on) */
    uint32_t    lanes;        /* 0 = auto, or 1..64 */
    const char *asset_dir;    /* Optional shader and table directory */
} SoloConfig;

typedef struct SoloPacket {
    const uint8_t *data;      /* Encoded AV1 OBU bytes; valid until next encode/destroy call */
    uint32_t       size;      /* Byte length */
    int32_t        is_keyframe;
    uint32_t       frame_index; /* Internal GOP-relative/running frame counter */
} SoloPacket;

typedef struct SoloEncoder SoloEncoder;

/* Fill cfg with safe defaults (Quality preset, 60 fps, 8000 kbps, GOP 120). */
void solo_config_default(SoloConfig *cfg);

/* Map preset name ("quality"/"11", "10", "9", "8b", "balanced", "fast", "rule") to flags, or 0 if unknown. */
uint64_t solo_preset_flags(const char *name);

/* Scale user kbps for non-60fps streams so GPU rate control hits exact target rate. */
uint32_t solo_effective_kbps(uint32_t kbps, uint32_t fps_num, uint32_t fps_den);

/* Enumerate Vulkan compute-capable devices. Returns total device count (writes up to max_count). */
uint32_t solo_list_devices(SoloDeviceInfo *out, uint32_t max_count);

/* Create and initialize a Solo Vulkan AV1 encoder. Returns NULL on failure (writes err_buf if non-NULL). */
SoloEncoder *solo_create(const SoloConfig *cfg, char *err_buf, size_t err_cap);

/* Destroy encoder and release all Vulkan resources. Safe to call with NULL. */
void solo_destroy(SoloEncoder *enc);

/* Return cached AV1 Sequence Header OBU (0x0a ...) suitable for OBS get_extra_data / FFmpeg extradata.
 * Returns 1 on success, 0 if unavailable. Pointer valid until solo_destroy(). */
int solo_get_sequence_header(const SoloEncoder *enc, const uint8_t **data, size_t *size);

/* Copy selected Vulkan device name into buf (null-terminated). */
void solo_get_device_name(const SoloEncoder *enc, char *buf, size_t cap);

/* Return active input transfer mode string ("direct", "cached", "wc", "rebar"). */
const char *solo_get_input_mode(const SoloEncoder *enc);

/* Return the active accelerated paths, e.g. "dp4a=1 coopmat=0". They change speed only: the
 * stream is identical. Override with the environment variables SOLO_DP4A / SOLO_COOPMAT = auto|0|1. */
const char *solo_get_acceleration(const SoloEncoder *enc);

/* Dynamically update target bitrate in kbps (0 = fixed qindex, 1..100000 = CBR). Returns 0 on success. */
int solo_set_bitrate(SoloEncoder *enc, uint32_t kbps);

/* Configured planar Y/U/V, byte strides. 10-bit words are LE, LSB aligned. */
int solo_encode_planar(SoloEncoder *enc,
                     const uint8_t *y, int y_stride,
                     const uint8_t *u, int u_stride,
                     const uint8_t *v, int v_stride,
                     int force_key,
                     SoloPacket *out,
                     char *err_buf, size_t err_cap);

/* Encode one P010 10-bit MSB aligned LE (BT.709 limited) frame. Returns 0 on success, -1 on error. */
int solo_encode_p010(SoloEncoder *enc,
                     const uint8_t *y, int y_stride,
                     const uint8_t *uv, int uv_stride,
                     int force_key,
                     SoloPacket *out,
                     char *err_buf, size_t err_cap);

/* Encode one I420 8-bit (BT.709 limited) frame. Returns 0 on success, -1 on error. */
int solo_encode_i420(SoloEncoder *enc,
                     const uint8_t *y, int y_stride,
                     const uint8_t *u, int u_stride,
                     const uint8_t *v, int v_stride,
                     int force_key,
                     SoloPacket *out,
                     char *err_buf, size_t err_cap);

/* Encode one NV12 8-bit (BT.709 limited) frame. Returns 0 on success, -1 on error. */
int solo_encode_nv12(SoloEncoder *enc,
                     const uint8_t *y, int y_stride,
                     const uint8_t *uv, int uv_stride,
                     int force_key,
                     SoloPacket *out,
                     char *err_buf, size_t err_cap);

/* Encode one YUY2 4:2:2 8-bit (BT.709 limited) frame (e.g. AviUtl2). Returns 0 on success, -1 on error. */
int solo_encode_yuy2(SoloEncoder *enc,
                     const uint8_t *yuy2, int stride,
                     int force_key,
                     SoloPacket *out,
                     char *err_buf, size_t err_cap);

/* Encode one BGR24 frame (top-down if bottom_up==0, Windows DIB bottom-up if bottom_up!=0) -> BT.709 limited I420. */
int solo_encode_bgr24(SoloEncoder *enc,
                      const uint8_t *bgr, int stride, int bottom_up,
                      int force_key,
                      SoloPacket *out,
                      char *err_buf, size_t err_cap);

#ifdef __cplusplus
}
#endif

#endif /* ANYGPUAV1_SOLO_API_H */
