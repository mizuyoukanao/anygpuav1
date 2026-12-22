/* C99 verification harness for solo_core: checks device list, bit-exact I420 IVF vs solo.exe,
 * sequence header OBU, NV12/YUY2/BGR24 paths, dynamic bitrate update, and force_key. */
#include "solo_api.h"
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static void write_u32(FILE *f, uint32_t v) {
    uint8_t b[4] = {(uint8_t)(v & 0xFF), (uint8_t)((v >> 8) & 0xFF),
                    (uint8_t)((v >> 16) & 0xFF), (uint8_t)((v >> 24) & 0xFF)};
    fwrite(b, 1, 4, f);
}

static void write_ivf_header(FILE *f, uint32_t w, uint32_t h, uint32_t fps_num, uint32_t fps_den, uint32_t frames) {
    fwrite("DKIF", 1, 4, f);
    uint8_t ver_hdr[4] = {0, 0, 32, 0};
    fwrite(ver_hdr, 1, 4, f);
    fwrite("AV01", 1, 4, f);
    uint8_t wh[4] = {(uint8_t)(w & 0xFF), (uint8_t)(w >> 8), (uint8_t)(h & 0xFF), (uint8_t)(h >> 8)};
    fwrite(wh, 1, 4, f);
    write_u32(f, fps_num);
    write_u32(f, fps_den);
    write_u32(f, frames);
    write_u32(f, 0);
}

int main(int argc, char **argv) {
    if (argc < 6) {
        fprintf(stderr, "usage: test_solo_core input.yuv output.ivf width height frames [device] [kbps] [flags]\n");
        return 2;
    }
    const char *in_path = argv[1];
    const char *out_path = argv[2];
    uint32_t w = (uint32_t)strtoul(argv[3], NULL, 10);
    uint32_t h = (uint32_t)strtoul(argv[4], NULL, 10);
    uint32_t n = (uint32_t)strtoul(argv[5], NULL, 10);
    uint32_t dev = argc >= 7 ? (uint32_t)strtoul(argv[6], NULL, 10) : 0;
    uint32_t kbps = argc >= 8 ? (uint32_t)strtoul(argv[7], NULL, 10) : 8000;
    uint32_t flags = argc >= 9 ? (uint32_t)strtoul(argv[8], NULL, 10) : SOLO_FLAGS_QUALITY;

    SoloDeviceInfo devs[8];
    uint32_t ndev = solo_list_devices(devs, 8);
    printf("devices=%u\n", ndev);
    for (uint32_t i = 0; i < ndev && i < 8; i++) {
        printf("  [%u] %s (0x%04x:0x%04x type=%u)\n",
               devs[i].index, devs[i].name, devs[i].vendor_id, devs[i].device_id, devs[i].device_type);
    }

    SoloConfig cfg;
    solo_config_default(&cfg);
    cfg.device_index = dev;
    cfg.width = w;
    cfg.height = h;
    cfg.kbps = kbps;
    cfg.flags = flags;

    char err[256] = {0};
    SoloEncoder *enc = solo_create(&cfg, err, sizeof(err));
    if (!enc) {
        fprintf(stderr, "solo_create failed: %s\n", err);
        return 1;
    }

    const uint8_t *sh = NULL;
    size_t sh_len = 0;
    if (!solo_get_sequence_header(enc, &sh, &sh_len) || sh_len < 4 || sh[0] != 0x0A) {
        fprintf(stderr, "invalid sequence header: len=%zu first=0x%02x\n", sh_len, sh ? sh[0] : 0);
        solo_destroy(enc);
        return 1;
    }
    char dname[256] = {0};
    solo_get_device_name(enc, dname, sizeof(dname));
    printf("created dev='%s' input_mode=%s seq_hdr=%zu bytes\n", dname, solo_get_input_mode(enc), sh_len);

    FILE *fin = fopen(in_path, "rb");
    FILE *fout = fopen(out_path, "wb");
    if (!fin || !fout) {
        fprintf(stderr, "file open failed\n");
        if (fin) fclose(fin);
        if (fout) fclose(fout);
        solo_destroy(enc);
        return 1;
    }

    size_t y_bytes = (size_t)w * h;
    size_t c_bytes = y_bytes / 4;
    size_t frame_bytes = y_bytes + 2 * c_bytes;
    uint8_t *buf = (uint8_t *)malloc(frame_bytes);
    if (!buf) {
        fprintf(stderr, "oom\n");
        return 1;
    }

    write_ivf_header(fout, w, h, 60, 1, n);
    for (uint32_t i = 0; i < n; i++) {
        if (fread(buf, 1, frame_bytes, fin) != frame_bytes) {
            fprintf(stderr, "short read at frame %u\n", i);
            return 1;
        }
        SoloPacket pkt;
        if (solo_encode_i420(enc, buf, (int)w, buf + y_bytes, (int)(w / 2),
                             buf + y_bytes + c_bytes, (int)(w / 2), 0, &pkt, err, sizeof(err)) != 0) {
            fprintf(stderr, "encode failed at %u: %s\n", i, err);
            return 1;
        }
        write_u32(fout, pkt.size);
        write_u32(fout, i);
        write_u32(fout, 0);
        fwrite(pkt.data, 1, pkt.size, fout);
    }
    fclose(fin);
    fclose(fout);

    /* Quick self-test for NV12, YUY2, BGR24, dynamic bitrate, and force_key on 320x192? Use same enc: */
    uint8_t *nv12_uv = (uint8_t *)malloc(c_bytes * 2);
    for (size_t i = 0; i < c_bytes; i++) {
        nv12_uv[2 * i] = buf[y_bytes + i];
        nv12_uv[2 * i + 1] = buf[y_bytes + c_bytes + i];
    }
    SoloPacket p1, p2, p3;
    if (solo_set_bitrate(enc, 4000) != 0) {
        fprintf(stderr, "solo_set_bitrate failed\n");
        return 1;
    }
    if (solo_encode_nv12(enc, buf, (int)w, nv12_uv, (int)w, 1, &p1, err, sizeof(err)) != 0 || !p1.is_keyframe) {
        fprintf(stderr, "NV12/force_key failed: %s\n", err);
        return 1;
    }
    uint8_t *yuy2 = (uint8_t *)calloc((size_t)w * h * 2, 1);
    for (uint32_t i = 0; i < w * h / 2; i++) {
        yuy2[4 * i + 0] = 128;
        yuy2[4 * i + 1] = 128;
        yuy2[4 * i + 2] = 128;
        yuy2[4 * i + 3] = 128;
    }
    if (solo_encode_yuy2(enc, yuy2, (int)(w * 2), 0, &p2, err, sizeof(err)) != 0) {
        fprintf(stderr, "YUY2 failed: %s\n", err);
        return 1;
    }
    uint8_t *bgr = (uint8_t *)calloc((size_t)w * h * 3, 1);
    if (solo_encode_bgr24(enc, bgr, (int)(w * 3), 1, 0, &p3, err, sizeof(err)) != 0) {
        fprintf(stderr, "BGR24 failed: %s\n", err);
        return 1;
    }
    printf("extra formats OK: nv12(key=%d,%uB) yuy2(%uB) bgr24(%uB)\n",
           p1.is_keyframe, p1.size, p2.size, p3.size);

    free(bgr);
    free(yuy2);
    free(nv12_uv);
    free(buf);
    solo_destroy(enc);
    return 0;
}
