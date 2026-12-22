// Mock AviUtl ExEdit2 host that dynamically loads anygpuav1_solo.auo2 via LoadLibraryW,
// calls InitializePlugin, GetOutputPluginTable, func_get_config_text, and func_output
// using real YUY2 frames (converted from I420 clip) and 48 kHz stereo PCM16 sine audio.
#ifndef UNICODE
#define UNICODE
#endif
#ifndef _UNICODE
#define _UNICODE
#endif
#ifndef NOMINMAX
#define NOMINMAX
#endif

#include <windows.h>
#include "output2.h"

#include <cmath>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <string>
#include <vector>

namespace {

int g_w = 1920, g_h = 1080, g_n = 60;
FILE *g_yuv = nullptr;
std::vector<uint8_t> g_i420;
std::vector<uint8_t> g_yuy2;
std::vector<int16_t> g_pcm;
int g_last_progress = -1;

void *mock_get_video(int frame, DWORD format) {
    if (format != 0x32595559u) // YUY2
        return nullptr;
    size_t y_bytes = size_t(g_w) * g_h;
    size_t c_bytes = y_bytes / 4;
    size_t frame_bytes = y_bytes + 2 * c_bytes;
    _fseeki64(g_yuv, int64_t(frame) * int64_t(frame_bytes), SEEK_SET);
    if (std::fread(g_i420.data(), 1, frame_bytes, g_yuv) != frame_bytes)
        return nullptr;

    const uint8_t *Y = g_i420.data();
    const uint8_t *U = Y + y_bytes;
    const uint8_t *V = U + c_bytes;
    for (int y = 0; y < g_h; y++) {
        const uint8_t *yr = Y + size_t(y) * g_w;
        const uint8_t *ur = U + size_t(y / 2) * (g_w / 2);
        const uint8_t *vr = V + size_t(y / 2) * (g_w / 2);
        uint8_t *dst = g_yuy2.data() + size_t(y) * g_w * 2;
        for (int cx = 0; cx < g_w / 2; cx++) {
            dst[4 * cx + 0] = yr[2 * cx];
            dst[4 * cx + 1] = ur[cx];
            dst[4 * cx + 2] = yr[2 * cx + 1];
            dst[4 * cx + 3] = vr[cx];
        }
    }
    return g_yuy2.data();
}

void *mock_get_audio(int start, int length, int *readed, DWORD format) {
    if (format != 1) {
        *readed = 0;
        return nullptr;
    }
    g_pcm.resize(size_t(length) * 2);
    for (int i = 0; i < length; i++) {
        double t = double(start + i) / 48000.0;
        int16_t s = static_cast<int16_t>(8000.0 * std::sin(2.0 * 3.141592653589793 * 440.0 * t));
        g_pcm[2 * i + 0] = s;
        g_pcm[2 * i + 1] = s;
    }
    *readed = length;
    return g_pcm.data();
}

bool mock_is_abort() { return false; }
void mock_rest_time(int now, int) { g_last_progress = now; }
void mock_set_buf(int, int) {}

} // namespace

int wmain(int argc, wchar_t **argv) {
    if (argc < 7) {
        std::fwprintf(stderr, L"usage: test_auo2_host plugin.auo2 input.yuv output.(ivf|mp4|mkv) width height frames\n");
        return 2;
    }
    _putenv("SOLO_AUO2_QUIET=1");
    const wchar_t *plugin_path = argv[1];
    const wchar_t *yuv_path = argv[2];
    const wchar_t *out_path = argv[3];
    g_w = std::wcstol(argv[4], nullptr, 10);
    g_h = std::wcstol(argv[5], nullptr, 10);
    g_n = std::wcstol(argv[6], nullptr, 10);

    HMODULE mod = LoadLibraryW(plugin_path);
    if (!mod) {
        std::fwprintf(stderr, L"LoadLibraryW failed (%lu): %ls\n", GetLastError(), plugin_path);
        return 1;
    }
    using InitFn = bool (*)(DWORD);
    using UninitFn = void (*)();
    using GetTableFn = OUTPUT_PLUGIN_TABLE *(*)();

    auto initFn = reinterpret_cast<InitFn>(GetProcAddress(mod, "InitializePlugin"));
    auto uninitFn = reinterpret_cast<UninitFn>(GetProcAddress(mod, "UninitializePlugin"));
    auto getTable = reinterpret_cast<GetTableFn>(GetProcAddress(mod, "GetOutputPluginTable"));
    if (!initFn || !uninitFn || !getTable) {
        std::fwprintf(stderr, L"Missing required AviUtl2 exports\n");
        return 1;
    }
    if (!initFn(20000)) {
        std::fwprintf(stderr, L"InitializePlugin failed\n");
        return 1;
    }
    OUTPUT_PLUGIN_TABLE *tbl = getTable();
    if (!tbl || !tbl->func_output || !tbl->func_get_config_text) {
        std::fwprintf(stderr, L"Invalid OUTPUT_PLUGIN_TABLE\n");
        return 1;
    }
    std::wprintf(L"AviUtl2 plugin loaded: name='%ls' info='%ls'\n", tbl->name, tbl->information);
    std::wprintf(L"Config text: %ls\n", tbl->func_get_config_text());

    g_yuv = _wfopen(yuv_path, L"rb");
    if (!g_yuv) {
        std::fwprintf(stderr, L"Cannot open %ls\n", yuv_path);
        return 1;
    }
    g_i420.resize(size_t(g_w) * g_h * 3 / 2);
    g_yuy2.resize(size_t(g_w) * g_h * 2);

    OUTPUT_INFO oip{};
    oip.flag = OUTPUT_INFO::FLAG_VIDEO | OUTPUT_INFO::FLAG_AUDIO;
    oip.w = g_w;
    oip.h = g_h;
    oip.rate = 60;
    oip.scale = 1;
    oip.n = g_n;
    oip.audio_rate = 48000;
    oip.audio_ch = 2;
    oip.audio_n = g_n * 800; // 48000 / 60 = 800 samples/frame
    oip.savefile = out_path;
    oip.func_get_video = mock_get_video;
    oip.func_get_audio = mock_get_audio;
    oip.func_is_abort = mock_is_abort;
    oip.func_rest_time_disp = mock_rest_time;
    oip.func_set_buffer_size = mock_set_buf;

    bool ok = tbl->func_output(&oip);
    std::fclose(g_yuv);
    uninitFn();
    FreeLibrary(mod);

    if (!ok) {
        std::fwprintf(stderr, L"func_output FAILED\n");
        return 1;
    }
    std::wprintf(L"AviUtl2 func_output PASS (%d frames, progress=%d) -> %ls\n", g_n, g_last_progress, out_path);
    return 0;
}
