// AviUtl ExEdit2 Output Plugin (.auo2) for AnyGPU Solo AV1 (pure Vulkan Compute).
// Uses official integrations/aviutl2/output2.h ABI.
// Supports native .ivf output (zero dependencies) and .mp4/.mkv with AAC audio via ffmpeg.exe.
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
#include <commctrl.h>
#include "output2.h"
#include "solo_api.h"

#include <algorithm>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <cwctype>
#include <filesystem>
#include <string>
#include <vector>

namespace fs = std::filesystem;

namespace {

constexpr DWORD FOURCC_YUY2 = 0x32595559u; // 'Y','U','Y','2'

constexpr DWORD FOURCC_PA64 = 0x34364150u;
constexpr const wchar_t *formats[] = {L"8-bit 4:2:0", L"10-bit 4:2:0", L"8-bit 4:2:2",
                                      L"10-bit 4:2:2", L"8-bit 4:4:4", L"10-bit 4:4:4"};
struct PluginConfig {
    int pixel_format = 0;
    int gpu = 0;
    int preset = 0;       // 0=quality(11), 1=balanced(8A), 2=fast(7B), 3=rule(5), 4=phase 9, 5=phase 10
    int rate_control = 0; // 0=CBR, 1=CQP
    int bitrate_kbps = 8000;
    int qindex = 140;
    int gop = 120;        // 0 = auto (2s)
    int warmup = 4;
    int audio_kbps = 192;
};

HINSTANCE g_hinst = nullptr;
PluginConfig g_cfg{};
wchar_t g_config_text[256] = L"";
bool g_quiet_ui = false; // set via SOLO_AUO2_QUIET=1 for automated tests

const char *presetKey(int p) {
    switch (p) {
    case 1: return "balanced";
    case 2: return "fast";
    case 3: return "rule";
    case 4: return "9";
    case 5: return "10";
    default: return "quality";
    }
}

const wchar_t *presetLabel(int p) {
    switch (p) {
    case 1: return L"Balanced 8A";
    case 2: return L"Fast 7B";
    case 3: return L"Rule v2";
    case 4: return L"Phase 9";
    case 5: return L"Phase 10";
    default: return L"Quality 11";
    }
}

fs::path pluginDir() {
    wchar_t path[32768]{};
    DWORD len = GetModuleFileNameW(g_hinst, path, 32768);
    if (len && len < 32768)
        return fs::path(std::wstring(path, len)).parent_path();
    return fs::current_path();
}

fs::path iniPath() {
    return pluginDir() / L"anygpuav1_solo.ini";
}

void loadConfig() {
    std::wstring p = iniPath().wstring();
    g_cfg.pixel_format = GetPrivateProfileIntW(L"SoloAV1", L"pixel_format", 0, p.c_str());
    if (g_cfg.pixel_format < 0 || g_cfg.pixel_format > 5) g_cfg.pixel_format = 0;
    g_cfg.gpu          = GetPrivateProfileIntW(L"SoloAV1", L"gpu", 0, p.c_str());
    g_cfg.preset       = GetPrivateProfileIntW(L"SoloAV1", L"preset", 0, p.c_str());
    g_cfg.rate_control = GetPrivateProfileIntW(L"SoloAV1", L"rate_control", 0, p.c_str());
    g_cfg.bitrate_kbps = GetPrivateProfileIntW(L"SoloAV1", L"bitrate_kbps", 8000, p.c_str());
    g_cfg.qindex       = GetPrivateProfileIntW(L"SoloAV1", L"qindex", 140, p.c_str());
    g_cfg.gop          = GetPrivateProfileIntW(L"SoloAV1", L"gop", 120, p.c_str());
    g_cfg.warmup       = GetPrivateProfileIntW(L"SoloAV1", L"warmup", 4, p.c_str());
    g_cfg.audio_kbps   = GetPrivateProfileIntW(L"SoloAV1", L"audio_kbps", 192, p.c_str());

    g_cfg.gpu = std::max(0, std::min(64, g_cfg.gpu));
    g_cfg.preset = std::max(0, std::min(5, g_cfg.preset));
    g_cfg.rate_control = std::max(0, std::min(1, g_cfg.rate_control));
    g_cfg.bitrate_kbps = std::max(100, std::min(100000, g_cfg.bitrate_kbps));
    g_cfg.qindex = std::max(20, std::min(255, g_cfg.qindex));
    g_cfg.gop = std::max(0, std::min(10000, g_cfg.gop));
    g_cfg.warmup = std::max(0, std::min(64, g_cfg.warmup));
    g_cfg.audio_kbps = std::max(64, std::min(512, g_cfg.audio_kbps));
}

void saveConfig() {
    std::wstring p = iniPath().wstring();
    auto put = [&](const wchar_t *k, int v) {
        wchar_t buf[32];
        std::swprintf(buf, 32, L"%d", v);
        WritePrivateProfileStringW(L"SoloAV1", k, buf, p.c_str());
    };
    put(L"pixel_format", g_cfg.pixel_format);
    put(L"gpu", g_cfg.gpu);
    put(L"preset", g_cfg.preset);
    put(L"rate_control", g_cfg.rate_control);
    put(L"bitrate_kbps", g_cfg.bitrate_kbps);
    put(L"qindex", g_cfg.qindex);
    put(L"gop", g_cfg.gop);
    put(L"warmup", g_cfg.warmup);
    put(L"audio_kbps", g_cfg.audio_kbps);
}

void showError(const std::wstring &msg) {
    std::fwprintf(stderr, L"[anygpuav1_solo.auo2] %ls\n", msg.c_str());
    if (!g_quiet_ui)
        MessageBoxW(nullptr, msg.c_str(), L"AnyGPU Solo AV1", MB_OK | MB_ICONERROR);
}

std::wstring widenUtf8(const char *s) {
    if (!s || !*s) return L"";
    int n = MultiByteToWideChar(CP_UTF8, 0, s, -1, nullptr, 0);
    if (n <= 1) return L"";
    std::wstring w(size_t(n - 1), L'\0');
    MultiByteToWideChar(CP_UTF8, 0, s, -1, &w[0], n);
    return w;
}

std::wstring lowerExt(const fs::path &p) {
    std::wstring ext = p.extension().wstring();
    for (auto &ch : ext) ch = static_cast<wchar_t>(std::towlower(ch));
    return ext;
}

void writeU16(FILE *f, uint16_t v) {
    uint8_t b[2] = {uint8_t(v & 0xFF), uint8_t(v >> 8)};
    std::fwrite(b, 1, 2, f);
}

void writeU32(FILE *f, uint32_t v) {
    uint8_t b[4] = {uint8_t(v & 0xFF), uint8_t((v >> 8) & 0xFF),
                    uint8_t((v >> 16) & 0xFF), uint8_t((v >> 24) & 0xFF)};
    std::fwrite(b, 1, 4, f);
}

bool writeWavFromAudio(OUTPUT_INFO *oip, const fs::path &wavPath) {
    if (!(oip->flag & OUTPUT_INFO::FLAG_AUDIO) || !oip->func_get_audio ||
        oip->audio_n <= 0 || oip->audio_rate <= 0 || oip->audio_ch <= 0)
        return false;

    FILE *fw = _wfopen(wavPath.c_str(), L"wb");
    if (!fw) return false;

    const uint16_t channels = static_cast<uint16_t>(oip->audio_ch);
    const uint32_t rate = static_cast<uint32_t>(oip->audio_rate);
    const uint16_t bits = 16;
    const uint16_t blockAlign = channels * (bits / 8);
    const uint32_t byteRate = rate * blockAlign;

    // Placeholder RIFF/WAVE header (patched after writing samples)
    std::fwrite("RIFF", 1, 4, fw);
    writeU32(fw, 0);
    std::fwrite("WAVEfmt ", 1, 8, fw);
    writeU32(fw, 16);
    writeU16(fw, 1); // WAVE_FORMAT_PCM
    writeU16(fw, channels);
    writeU32(fw, rate);
    writeU32(fw, byteRate);
    writeU16(fw, blockAlign);
    writeU16(fw, bits);
    std::fwrite("data", 1, 4, fw);
    writeU32(fw, 0);

    uint64_t totalDataBytes = 0;
    const int chunk = std::max(1024, oip->audio_rate / 10);
    for (int pos = 0; pos < oip->audio_n;) {
        if (oip->func_is_abort && oip->func_is_abort()) {
            std::fclose(fw);
            return false;
        }
        int want = std::min(chunk, oip->audio_n - pos);
        int readed = 0;
        void *pcm = oip->func_get_audio(pos, want, &readed, 1 /* WAVE_FORMAT_PCM */);
        if (!pcm || readed <= 0)
            break;
        size_t bytes = size_t(readed) * blockAlign;
        if (std::fwrite(pcm, 1, bytes, fw) != bytes) {
            std::fclose(fw);
            return false;
        }
        totalDataBytes += bytes;
        pos += readed;
    }

    uint32_t dataSize32 = totalDataBytes > 0xFFFFFF00ULL ? 0xFFFFFF00u : static_cast<uint32_t>(totalDataBytes);
    std::fseek(fw, 4, SEEK_SET);
    writeU32(fw, 36u + dataSize32);
    std::fseek(fw, 40, SEEK_SET);
    writeU32(fw, dataSize32);
    std::fclose(fw);
    return totalDataBytes > 0;
}

fs::path findFfmpeg() {
    std::error_code ec;
    if (const wchar_t *env = _wgetenv(L"SOLO_FFMPEG"); env && *env) {
        fs::path p(env);
        if (fs::exists(p, ec)) return p;
    }
    fs::path dir = pluginDir();
    std::vector<fs::path> candidates = {
        dir / L"ffmpeg.exe",
        dir / L"ffmpeg" / L"ffmpeg.exe",
        dir.parent_path() / L"ffmpeg-solo" / L"ffmpeg.exe",
        dir.parent_path() / L"ffmpeg.exe"
    };
    for (const auto &c : candidates) {
        if (fs::exists(c, ec)) return c;
    }
    wchar_t found[32768]{};
    if (SearchPathW(nullptr, L"ffmpeg.exe", nullptr, 32768, found, nullptr))
        return fs::path(found);
    return {};
}

bool runFfmpegMux(const fs::path &ffmpeg, const fs::path &ivfPath, const fs::path &wavPath,
                  const fs::path &outPath, int audioKbps) {
    std::wstring ext = lowerExt(outPath);
    bool isMp4 = (ext == L".mp4" || ext == L".m4v" || ext == L".mov");

    std::wstring cmd = L"\"" + ffmpeg.wstring() + L"\" -y -hide_banner -loglevel error -i \"" +
                       ivfPath.wstring() + L"\"";
    if (!wavPath.empty())
        cmd += L" -i \"" + wavPath.wstring() + L"\"";
    cmd += L" -c:v copy";
    if (!wavPath.empty()) {
        wchar_t ab[32];
        std::swprintf(ab, 32, L"%d", audioKbps);
        cmd += L" -c:a aac -b:a ";
        cmd += ab;
        cmd += L"k";
    }
    if (isMp4)
        cmd += L" -movflags +faststart";
    cmd += L" \"" + outPath.wstring() + L"\"";

    STARTUPINFOW si{};
    si.cb = sizeof(si);
    si.dwFlags = STARTF_USESHOWWINDOW;
    si.wShowWindow = SW_HIDE;
    PROCESS_INFORMATION pi{};
    std::vector<wchar_t> cmdBuf(cmd.begin(), cmd.end());
    cmdBuf.push_back(L'\0');

    if (!CreateProcessW(nullptr, cmdBuf.data(), nullptr, nullptr, FALSE,
                        CREATE_NO_WINDOW, nullptr, nullptr, &si, &pi)) {
        return false;
    }
    WaitForSingleObject(pi.hProcess, INFINITE);
    DWORD exitCode = 1;
    GetExitCodeProcess(pi.hProcess, &exitCode);
    CloseHandle(pi.hThread);
    CloseHandle(pi.hProcess);
    return exitCode == 0;
}

// The host supplies premultiplied R16G16B16A16_UNORM. Composite over
// black and average each chroma footprint before rounding to limited 709.
int encodePA64(SoloEncoder *enc, const SoloConfig &cfg, const uint16_t *rgba,
               std::vector<uint8_t> &buf, SoloPacket *pkt, char *err, size_t cap) {
    const int w = int(cfg.width), h = int(cfg.height), dx = cfg.chroma_format == 444 ? 1 : 2;
    const int dy = cfg.chroma_format == 420 ? 2 : 1, bytes = cfg.bit_depth == 10 ? 2 : 1;
    const int scale = bytes == 2 ? 4 : 1, cw = w / dx, ch = h / dy;
    buf.resize(size_t(w * h + 2 * cw * ch) * bytes);
    auto *y = buf.data(), *u = y + w * h * bytes, *v = u + cw * ch * bytes;
    auto store = [bytes, scale](uint8_t *plane, int pos, double value) {
        const auto sample = static_cast<uint16_t>(value * scale + 0.5);
        std::memcpy(plane + pos * bytes, &sample, bytes);
    };
    for (int row = 0; row < h; row += dy) {
        for (int col = 0; col < w; col += dx) {
            double cb = 0, cr = 0;
            for (int j = 0; j < dy; ++j) for (int k = 0; k < dx; ++k) {
                const int pos = (row + j) * w + col + k;
                const auto *p = rgba + 4 * pos;
                const double luma = 0.2126 * p[0] + 0.7152 * p[1] + 0.0722 * p[2];
                store(y, pos, 16 + 219 * luma / 65535);
                cb += p[2] - luma;
                cr += p[0] - luma;
            }
            const int pos = row / dy * cw + col / dx;
            store(u, pos, 128 + 112 * cb / (0.9278 * 65535 * dx * dy));
            store(v, pos, 128 + 112 * cr / (0.7874 * 65535 * dx * dy));
        }
    }
    return solo_encode_planar(enc, y, w * bytes, u, cw * bytes, v, cw * bytes, 0, pkt, err, cap);
}

bool func_output(OUTPUT_INFO *oip) {
    if (!oip || !oip->savefile || !(oip->flag & OUTPUT_INFO::FLAG_VIDEO) || !oip->func_get_video) {
        showError(L"Invalid output parameters.");
        return false;
    }
    if (oip->w < 64 || oip->w > 1920 || (oip->w % 64) != 0 ||
        oip->h < 8 || oip->h > 1088 || (oip->h % 2) != 0) {
        wchar_t msg[256];
        std::swprintf(msg, 256,
                      L"AnyGPU Solo AV1 supports width 64..1920 (multiple of 64) and height 8..1088 (even).\n"
                      L"Current resolution: %dx%d (e.g. use 1920x1080 or 1280x720).",
                      oip->w, oip->h);
        showError(msg);
        return false;
    }

    if (oip->func_set_buffer_size)
        oip->func_set_buffer_size(4, 4);

    const fs::path savePath(oip->savefile);
    const std::wstring ext = lowerExt(savePath);
    const bool directIvf = (ext == L".ivf");

    fs::path ffmpegPath;
    if (!directIvf) {
        ffmpegPath = findFfmpeg();
        if (ffmpegPath.empty()) {
            showError(L"ffmpeg.exe was not found for MP4/MKV muxing.\n"
                      L"Place ffmpeg.exe next to anygpuav1_solo.auo2 (or in PATH), or output as .ivf directly.");
            return false;
        }
    }

    const uint32_t fpsNum = oip->rate > 0 ? static_cast<uint32_t>(oip->rate) : 60u;
    const uint32_t fpsDen = oip->scale > 0 ? static_cast<uint32_t>(oip->scale) : 1u;
    const uint32_t autoGop = static_cast<uint32_t>((2.0 * double(fpsNum) / double(fpsDen)) + 0.5);

    SoloConfig cfg;
    solo_config_default(&cfg);
    cfg.bit_depth = (g_cfg.pixel_format & 1) ? 10 : 8;
    cfg.chroma_format = g_cfg.pixel_format < 2 ? 420 : g_cfg.pixel_format < 4 ? 422 : 444;
    cfg.device_index = static_cast<uint32_t>(g_cfg.gpu);
    cfg.width = static_cast<uint32_t>(oip->w);
    cfg.height = static_cast<uint32_t>(oip->h);
    cfg.fps_num = fpsNum;
    cfg.fps_den = fpsDen;
    cfg.flags = solo_preset_flags(presetKey(g_cfg.preset));
    if (!cfg.flags) cfg.flags = SOLO_FLAGS_QUALITY;
    if (g_cfg.rate_control == 0) {
        cfg.kbps = static_cast<uint32_t>(g_cfg.bitrate_kbps);
        cfg.qindex = 160;
    } else {
        cfg.kbps = 0;
        cfg.qindex = static_cast<uint32_t>(g_cfg.qindex);
    }
    cfg.gop = g_cfg.gop > 0 ? static_cast<uint32_t>(g_cfg.gop) : (autoGop ? autoGop : 120u);
    cfg.warmup = static_cast<uint32_t>(g_cfg.warmup);

    char err[256]{};
    SoloEncoder *enc = solo_create(&cfg, err, sizeof(err));
    if (!enc) {
        showError(L"Failed to initialize AnyGPU Solo AV1 encoder:\n" + widenUtf8(err));
        return false;
    }

    fs::path ivfPath = directIvf ? savePath : fs::path(savePath.wstring() + L".solo_tmp.ivf");
    fs::path wavPath = directIvf ? fs::path() : fs::path(savePath.wstring() + L".solo_tmp.wav");
    std::error_code ec;

    auto cleanupTmp = [&]() {
        if (!directIvf) {
            fs::remove(ivfPath, ec);
            fs::remove(wavPath, ec);
        }
    };

    FILE *fout = _wfopen(ivfPath.c_str(), L"wb");
    if (!fout) {
        solo_destroy(enc);
        showError(L"Failed to open output file for writing:\n" + ivfPath.wstring());
        return false;
    }

    // Write 32-byte IVF header
    std::fwrite("DKIF", 1, 4, fout);
    writeU16(fout, 0);
    writeU16(fout, 32);
    std::fwrite("AV01", 1, 4, fout);
    writeU16(fout, static_cast<uint16_t>(oip->w));
    writeU16(fout, static_cast<uint16_t>(oip->h));
    writeU32(fout, fpsNum);
    writeU32(fout, fpsDen);
    writeU32(fout, static_cast<uint32_t>(oip->n));
    writeU32(fout, 0);

    bool ok = true;
    uint32_t encodedFrames = 0;
    std::vector<uint8_t> planar;
    const int dibStride = ((oip->w * 3) + 3) & ~3;

    for (int i = 0; i < oip->n; i++) {
        if (oip->func_is_abort && oip->func_is_abort()) {
            ok = false;
            break;
        }
        if (oip->func_rest_time_disp)
            oip->func_rest_time_disp(i, oip->n);

        SoloPacket pkt{};
        int rc = -1;
        if (g_cfg.pixel_format) {
            const auto *rgba = static_cast<const uint16_t *>(oip->func_get_video(i, FOURCC_PA64));
            if (!rgba) {
                showError(L"AviUtl2 did not supply a PA64 frame.");
                ok = false;
                break;
            }
            rc = encodePA64(enc, cfg, rgba, planar, &pkt, err, sizeof(err));
        } else {
            void *yuy2 = oip->func_get_video(i, FOURCC_YUY2);
            if (yuy2) {
                rc = solo_encode_yuy2(enc, static_cast<const uint8_t *>(yuy2), oip->w * 2,
                                      0, &pkt, err, sizeof(err));
            } else {
                void *rgb = oip->func_get_video(i, 0 /* BI_RGB */);
                if (!rgb) {
                    showError(L"AviUtl2 returned null video frame.");
                    ok = false;
                    break;
                }
                rc = solo_encode_bgr24(enc, static_cast<const uint8_t *>(rgb), dibStride, 1,
                                       0, &pkt, err, sizeof(err));
            }
        }
        if (rc != 0) {
            showError(L"GPU encode error:\n" + widenUtf8(err));
            ok = false;
            break;
        }

        writeU32(fout, pkt.size);
        writeU32(fout, encodedFrames);
        writeU32(fout, 0);
        if (std::fwrite(pkt.data, 1, pkt.size, fout) != pkt.size) {
            showError(L"Disk write error.");
            ok = false;
            break;
        }
        encodedFrames++;
    }

    if (ok && encodedFrames != static_cast<uint32_t>(oip->n)) {
        std::fseek(fout, 24, SEEK_SET);
        writeU32(fout, encodedFrames);
    }
    std::fclose(fout);
    solo_destroy(enc);

    if (!ok) {
        cleanupTmp();
        return false;
    }

    if (!directIvf) {
        bool hasAudio = writeWavFromAudio(oip, wavPath);
        if (oip->func_is_abort && oip->func_is_abort()) {
            cleanupTmp();
            return false;
        }
        if (!runFfmpegMux(ffmpegPath, ivfPath, hasAudio ? wavPath : fs::path(), savePath, g_cfg.audio_kbps)) {
            cleanupTmp();
            showError(L"FFmpeg muxing failed for:\n" + savePath.wstring());
            return false;
        }
        cleanupTmp();
    }

    if (oip->func_rest_time_disp)
        oip->func_rest_time_disp(oip->n, oip->n);
    return true;
}

// --- Native Win32 Config Dialog (built via in-memory DLGTEMPLATE, no .rc compiler needed) ---
enum ControlId {
    IDC_GPU = 1001,
    IDC_PRESET,
    IDC_FORMAT,
    IDC_RC,
    IDC_BITRATE,
    IDC_QINDEX,
    IDC_GOP,
    IDC_AUDIO_KBPS,
    IDC_WARMUP
};

struct DlgState {
    PluginConfig cfg;
    bool accepted = false;
};

int getEditInt(HWND dlg, int id, int fallback) {
    wchar_t buf[64]{};
    GetDlgItemTextW(dlg, id, buf, 64);
    wchar_t *end = nullptr;
    long v = std::wcstol(buf, &end, 10);
    return (end != buf) ? static_cast<int>(v) : fallback;
}

void setEditInt(HWND dlg, int id, int v) {
    wchar_t buf[32];
    std::swprintf(buf, 32, L"%d", v);
    SetDlgItemTextW(dlg, id, buf);
}

void updateRcEnable(HWND dlg) {
    int rc = static_cast<int>(SendDlgItemMessageW(dlg, IDC_RC, CB_GETCURSEL, 0, 0));
    EnableWindow(GetDlgItem(dlg, IDC_BITRATE), rc == 0);
    EnableWindow(GetDlgItem(dlg, IDC_QINDEX), rc == 1);
}

INT_PTR CALLBACK configDlgProc(HWND dlg, UINT msg, WPARAM wp, LPARAM lp) {
    auto *st = reinterpret_cast<DlgState *>(GetWindowLongPtrW(dlg, GWLP_USERDATA));
    switch (msg) {
    case WM_INITDIALOG: {
        st = reinterpret_cast<DlgState *>(lp);
        SetWindowLongPtrW(dlg, GWLP_USERDATA, reinterpret_cast<LONG_PTR>(st));
        SetWindowTextW(dlg, L"AnyGPU Solo AV1 Settings");

        HFONT font = static_cast<HFONT>(GetStockObject(DEFAULT_GUI_FONT));
        auto addLabel = [&](int y, const wchar_t *text) {
            HWND h = CreateWindowExW(0, L"STATIC", text, WS_CHILD | WS_VISIBLE,
                                     16, y + 3, 150, 20, dlg, nullptr, g_hinst, nullptr);
            SendMessageW(h, WM_SETFONT, reinterpret_cast<WPARAM>(font), TRUE);
        };
        auto addCombo = [&](int y, int id) -> HWND {
            HWND h = CreateWindowExW(0, L"COMBOBOX", L"",
                                     WS_CHILD | WS_VISIBLE | WS_TABSTOP | CBS_DROPDOWNLIST | WS_VSCROLL,
                                     172, y, 240, 160, dlg, reinterpret_cast<HMENU>(intptr_t(id)), g_hinst, nullptr);
            SendMessageW(h, WM_SETFONT, reinterpret_cast<WPARAM>(font), TRUE);
            return h;
        };
        auto addEdit = [&](int y, int id) -> HWND {
            HWND h = CreateWindowExW(WS_EX_CLIENTEDGE, L"EDIT", L"",
                                     WS_CHILD | WS_VISIBLE | WS_TABSTOP | ES_NUMBER,
                                     172, y, 120, 22, dlg, reinterpret_cast<HMENU>(intptr_t(id)), g_hinst, nullptr);
            SendMessageW(h, WM_SETFONT, reinterpret_cast<WPARAM>(font), TRUE);
            return h;
        };

        int y = 16;
        addLabel(y, L"Vulkan GPU:");
        HWND cbGpu = addCombo(y, IDC_GPU);
        SoloDeviceInfo devs[16]{};
        uint32_t ndev = solo_list_devices(devs, 16);
        if (ndev == 0) {
            SendMessageW(cbGpu, CB_ADDSTRING, 0, reinterpret_cast<LPARAM>(L"[0] Default GPU"));
        } else {
            for (uint32_t i = 0; i < ndev && i < 16; i++) {
                std::wstring item = L"[" + std::to_wstring(devs[i].index) + L"] " + widenUtf8(devs[i].name);
                SendMessageW(cbGpu, CB_ADDSTRING, 0, reinterpret_cast<LPARAM>(item.c_str()));
            }
        }
        SendMessageW(cbGpu, CB_SETCURSEL, st->cfg.gpu < int(std::max(1u, ndev)) ? st->cfg.gpu : 0, 0);

        y += 32;
        addLabel(y, L"Preset:");
        HWND cbPre = addCombo(y, IDC_PRESET);
        SendMessageW(cbPre, CB_ADDSTRING, 0, reinterpret_cast<LPARAM>(L"Quality (Phase 11 - Recommended)"));
        SendMessageW(cbPre, CB_ADDSTRING, 0, reinterpret_cast<LPARAM>(L"Balanced (Phase 8A - Faster / iGPU)"));
        SendMessageW(cbPre, CB_ADDSTRING, 0, reinterpret_cast<LPARAM>(L"Fast (Phase 7B)"));
        SendMessageW(cbPre, CB_ADDSTRING, 0, reinterpret_cast<LPARAM>(L"Legacy Rule v2 (Phase 5)"));
        SendMessageW(cbPre, CB_ADDSTRING, 0, reinterpret_cast<LPARAM>(L"Phase 9"));
        SendMessageW(cbPre, CB_ADDSTRING, 0, reinterpret_cast<LPARAM>(L"Phase 10"));
        SendMessageW(cbPre, CB_SETCURSEL, st->cfg.preset, 0);

        y += 32;
        addLabel(y, L"Pixel Format:");
        HWND cbFormat = addCombo(y, IDC_FORMAT);
        for (const auto *name : formats)
            SendMessageW(cbFormat, CB_ADDSTRING, 0, reinterpret_cast<LPARAM>(name));
        SendMessageW(cbFormat, CB_SETCURSEL, st->cfg.pixel_format, 0);

        y += 32;
        addLabel(y, L"Rate Control:");
        HWND cbRc = addCombo(y, IDC_RC);
        SendMessageW(cbRc, CB_ADDSTRING, 0, reinterpret_cast<LPARAM>(L"CBR (Target Bitrate)"));
        SendMessageW(cbRc, CB_ADDSTRING, 0, reinterpret_cast<LPARAM>(L"CQP (Fixed Quantizer)"));
        SendMessageW(cbRc, CB_SETCURSEL, st->cfg.rate_control, 0);

        y += 32;
        addLabel(y, L"Video Bitrate (kbps):");
        addEdit(y, IDC_BITRATE);
        setEditInt(dlg, IDC_BITRATE, st->cfg.bitrate_kbps);

        y += 30;
        addLabel(y, L"CQP qindex (20..255):");
        addEdit(y, IDC_QINDEX);
        setEditInt(dlg, IDC_QINDEX, st->cfg.qindex);

        y += 30;
        addLabel(y, L"Keyframe Interval (0=2s):");
        addEdit(y, IDC_GOP);
        setEditInt(dlg, IDC_GOP, st->cfg.gop);

        y += 30;
        addLabel(y, L"Audio AAC (kbps):");
        addEdit(y, IDC_AUDIO_KBPS);
        setEditInt(dlg, IDC_AUDIO_KBPS, st->cfg.audio_kbps);

        y += 30;
        addLabel(y, L"GPU Warmup Frames:");
        addEdit(y, IDC_WARMUP);
        setEditInt(dlg, IDC_WARMUP, st->cfg.warmup);

        y += 40;
        HWND btnOk = CreateWindowExW(0, L"BUTTON", L"OK", WS_CHILD | WS_VISIBLE | WS_TABSTOP | BS_DEFPUSHBUTTON,
                                     226, y, 88, 26, dlg, reinterpret_cast<HMENU>(IDOK), g_hinst, nullptr);
        HWND btnCancel = CreateWindowExW(0, L"BUTTON", L"Cancel", WS_CHILD | WS_VISIBLE | WS_TABSTOP,
                                         324, y, 88, 26, dlg, reinterpret_cast<HMENU>(IDCANCEL), g_hinst, nullptr);
        SendMessageW(btnOk, WM_SETFONT, reinterpret_cast<WPARAM>(font), TRUE);
        SendMessageW(btnCancel, WM_SETFONT, reinterpret_cast<WPARAM>(font), TRUE);

        updateRcEnable(dlg);
        return TRUE;
    }
    case WM_COMMAND:
        if (LOWORD(wp) == IDC_RC && HIWORD(wp) == CBN_SELCHANGE) {
            updateRcEnable(dlg);
            return TRUE;
        }
        if (LOWORD(wp) == IDOK && st) {
            st->cfg.gpu = std::max(0, static_cast<int>(SendDlgItemMessageW(dlg, IDC_GPU, CB_GETCURSEL, 0, 0)));
            st->cfg.pixel_format = std::max(0, static_cast<int>(SendDlgItemMessageW(dlg, IDC_FORMAT, CB_GETCURSEL, 0, 0)));
            st->cfg.preset = std::max(0, static_cast<int>(SendDlgItemMessageW(dlg, IDC_PRESET, CB_GETCURSEL, 0, 0)));
            st->cfg.rate_control = std::max(0, static_cast<int>(SendDlgItemMessageW(dlg, IDC_RC, CB_GETCURSEL, 0, 0)));
            st->cfg.bitrate_kbps = std::max(100, std::min(100000, getEditInt(dlg, IDC_BITRATE, st->cfg.bitrate_kbps)));
            st->cfg.qindex = std::max(20, std::min(255, getEditInt(dlg, IDC_QINDEX, st->cfg.qindex)));
            st->cfg.gop = std::max(0, std::min(10000, getEditInt(dlg, IDC_GOP, st->cfg.gop)));
            st->cfg.audio_kbps = std::max(64, std::min(512, getEditInt(dlg, IDC_AUDIO_KBPS, st->cfg.audio_kbps)));
            st->cfg.warmup = std::max(0, std::min(64, getEditInt(dlg, IDC_WARMUP, st->cfg.warmup)));
            st->accepted = true;
            EndDialog(dlg, IDOK);
            return TRUE;
        }
        if (LOWORD(wp) == IDCANCEL) {
            EndDialog(dlg, IDCANCEL);
            return TRUE;
        }
        break;
    }
    return FALSE;
}

bool func_config(HWND hwnd, HINSTANCE) {
    struct alignas(4) EmptyDlgTemplate {
        DLGTEMPLATE dt;
        WORD menu;
        WORD cls;
        WORD title;
    } tpl{};
    tpl.dt.style = DS_MODALFRAME | DS_CENTER | WS_POPUP | WS_CAPTION | WS_SYSMENU;
    tpl.dt.cx = 224;
    tpl.dt.cy = 208;

    DlgState st{g_cfg, false};
    DialogBoxIndirectParamW(g_hinst, &tpl.dt, hwnd, configDlgProc, reinterpret_cast<LPARAM>(&st));
    if (st.accepted) {
        g_cfg = st.cfg;
        saveConfig();
        return true;
    }
    return false;
}

LPCWSTR func_get_config_text() {
    if (g_cfg.rate_control == 0) {
        std::swprintf(g_config_text, 256,
                      L"Solo AV1 [%ls] CBR %d kbps / GOP %d / GPU %d / AAC %d kbps",
                      presetLabel(g_cfg.preset), g_cfg.bitrate_kbps, g_cfg.gop, g_cfg.gpu, g_cfg.audio_kbps);
    } else {
        std::swprintf(g_config_text, 256,
                      L"Solo AV1 [%ls] CQP q=%d / GOP %d / GPU %d / AAC %d kbps",
                      presetLabel(g_cfg.preset), g_cfg.qindex, g_cfg.gop, g_cfg.gpu, g_cfg.audio_kbps);
    }
    return g_config_text;
}

OUTPUT_PLUGIN_TABLE g_table = {
    OUTPUT_PLUGIN_TABLE::FLAG_VIDEO | OUTPUT_PLUGIN_TABLE::FLAG_AUDIO,
    L"AnyGPU Solo AV1 (Vulkan Compute)",
    L"MP4 File (*.mp4)\0*.mp4\0Matroska File (*.mkv)\0*.mkv\0AV1 IVF File (*.ivf)\0*.ivf\0All Files (*.*)\0*.*\0",
    L"AnyGPU Solo AV1 (Vulkan Compute) Output Plugin v1.0",
    func_output,
    func_config,
    func_get_config_text,
    nullptr,
    nullptr
};

} // namespace

BOOL WINAPI DllMain(HINSTANCE hinst, DWORD reason, LPVOID) {
    if (reason == DLL_PROCESS_ATTACH) {
        g_hinst = hinst;
        DisableThreadLibraryCalls(hinst);
    }
    return TRUE;
}

extern "C" {

__declspec(dllexport) bool InitializePlugin(DWORD) {
    g_quiet_ui = (std::getenv("SOLO_AUO2_QUIET") != nullptr);
    loadConfig();
    return true;
}

__declspec(dllexport) void UninitializePlugin(void) {}

__declspec(dllexport) OUTPUT_PLUGIN_TABLE *GetOutputPluginTable(void) {
    loadConfig();
    return &g_table;
}

} // extern "C"
