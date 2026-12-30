// Real libobs process, no UI, profiles, devices or network.
#include <obs.h>
#include <media-io/video-frame.h>
#include <util/platform.h>
#include <chrono>
#include <cmath>
#include <cstdio>
#include <cstring>
#include <string>
#include <thread>
#include <vector>
#include <filesystem>
#ifdef _WIN32
#include <windows.h>
#endif

#define CHECK(x) do { if (!(x)) { std::fprintf(stderr, "failed: %s\n", #x); return 1; } } while (0)

static bool tone(void *opaque, uint64_t start, uint64_t, uint64_t *ts,
                 uint32_t active, audio_output_data *mixes) {
    *ts = start;
    auto &sample = *static_cast<uint64_t *>(opaque);
    for (unsigned i = 0; i < AUDIO_OUTPUT_FRAMES; ++i, ++sample) {
        const float v = float(0.25 * std::sin(double(sample) * 440 * 6.283185307179586 / 48000));
        for (unsigned m = 0; m < MAX_AUDIO_MIXES; ++m)
            if (active & (1u << m)) mixes[m].data[0][i] = mixes[m].data[1][i] = v;
    }
    return true;
}

int main(int argc, char **argv) {
    CHECK(argc >= 4 && argc <= 6); // module, 1080p I420, output, [obs-ffmpeg [--all-mixes]]
    const bool all = argc == 6 && !std::strcmp(argv[5], "--all-mixes");
    constexpr int w = 1920, h = 1080, count = 180;
#ifdef _WIN32
    wchar_t dllPath[32768]{};
    CHECK(GetModuleFileNameW(GetModuleHandleW(L"obs.dll"), dllPath, 32768));
    const auto bin = std::filesystem::path(dllPath).parent_path();
    CHECK(AddDllDirectory(bin.c_str()));
    const auto cwd = std::filesystem::current_path();
    std::filesystem::current_path(bin);
#endif
    CHECK(obs_startup("en-US", nullptr, nullptr));
#ifdef _WIN32
    // The libobs interleaver queries the global canvas frame rate even for
    // a private video_t. Keep the synthetic I420 feed independent of rendering.
    obs_video_info canvas{};
    canvas.graphics_module = "libobs-d3d11";
    canvas.base_width = canvas.output_width = w;
    canvas.base_height = canvas.output_height = h;
    canvas.fps_num = 60;
    canvas.fps_den = 1;
    canvas.output_format = VIDEO_FORMAT_I420;
    canvas.colorspace = VIDEO_CS_709;
    canvas.range = VIDEO_RANGE_PARTIAL;
    CHECK(obs_reset_video(&canvas) == OBS_VIDEO_SUCCESS);
    std::filesystem::current_path(cwd);
#endif
    obs_module_t *module = nullptr;
    CHECK(obs_open_module(&module, argv[1], ".") == MODULE_SUCCESS && obs_init_module(module));
    audio_t *audio = nullptr;
    std::vector<obs_encoder_t *> encoders;
    uint64_t sample = 0;
    if (argc >= 5) {
        auto locale = (std::filesystem::u8path(argv[4]).parent_path() / "data").generic_u8string();
        CHECK(obs_open_module(&module, argv[4], locale.c_str()) == MODULE_SUCCESS && obs_init_module(module));
        audio_output_info ai{};
        ai.name = "AV2 verification tone";
        ai.samples_per_sec = 48000;
        ai.format = AUDIO_FORMAT_FLOAT_PLANAR;
        ai.speakers = SPEAKERS_STEREO;
        ai.input_callback = tone;
        ai.input_param = &sample;
        CHECK(audio_output_open(&audio, &ai) == AUDIO_OUTPUT_SUCCESS);
        auto *as = obs_data_create();
        obs_data_set_int(as, "bitrate", 192);
        for (size_t i = 0; i < (all ? 6u : 1u); ++i) {
            const auto name = "AAC " + std::to_string(i + 1);
            auto *aac = obs_audio_encoder_create("ffmpeg_aac", name.c_str(), as, all ? i : 5, nullptr);
            CHECK(aac);
            obs_encoder_set_audio(aac, audio);
            encoders.push_back(aac);
        }
        obs_data_release(as);
    }
    video_output_info vi{};
    vi.name = "AV2 verification";
    vi.width = w; vi.height = h;
    vi.fps_num = 60; vi.fps_den = 1;
    vi.format = VIDEO_FORMAT_I420;
    vi.cache_size = 32;
    vi.colorspace = VIDEO_CS_709;
    vi.range = VIDEO_RANGE_PARTIAL;
    video_t *video = nullptr;
    CHECK(video_output_open(&video, &vi) == VIDEO_OUTPUT_SUCCESS);
    auto *settings = obs_data_create();
    obs_data_set_string(settings, "path", argv[3]);
    auto *enc = obs_video_encoder_create("anygpuav2_solo", "AV2", nullptr, nullptr);
    auto *out = obs_output_create("anygpuav2_file_output", "AV2 test", settings, nullptr);
    obs_data_release(settings);
    CHECK(enc && out);
    obs_encoder_set_video(enc, video);
    obs_output_set_video_encoder(out, enc);
    for (size_t i = 0; i < encoders.size(); ++i) obs_output_set_audio_encoder(out, encoders[i], i);
    CHECK(obs_output_start(out));
    uint8_t *extra = nullptr;
    size_t size = 0;
    CHECK(obs_encoder_get_extra_data(enc, &extra, &size) && size > 3 && extra[3] == 4);
    auto *f = std::fopen(argv[2], "rb");
    CHECK(f);
    std::vector<uint8_t> pixels(w * h * 3 / 2);
    // Paired encoders require at least one PCM block before first video.
    uint64_t start = os_gettime_ns() + (audio ? 100000000 : 0);
    for (int i = 0; i < count; ++i) {
        CHECK(std::fread(pixels.data(), 1, pixels.size(), f) == pixels.size());
        uint64_t ts = start + uint64_t(i) * 1000000000 / 60;
        os_sleepto_ns(ts);
        video_frame frame{};
        CHECK(video_output_lock_frame(video, &frame, 1, ts));
        auto *src = pixels.data();
        for (int c = 0; c < 3; ++c) {
            int width = c ? w / 2 : w;
            for (int j = 0; j < (c ? h / 2 : h); ++j) {
                std::memcpy(frame.data[c] + j * frame.linesize[c], src, width);
                src += width;
            }
        }
        video_output_unlock_frame(video);
    }
    std::fclose(f);
    for (int i = 0; i < 500 && obs_output_get_total_frames(out) < count; ++i)
        std::this_thread::sleep_for(std::chrono::milliseconds(10));
    int total = obs_output_get_total_frames(out);
    if (all) {
        // Snapshot before clean close, without Duration, SeekHead or Cues.
        const auto src = std::filesystem::u8path(argv[3]);
        CHECK(std::filesystem::copy_file(src, src.parent_path() / "incomplete.mkv"));
    }
    obs_output_stop(out);
    for (int i = 0; i < 500 && obs_output_active(out); ++i)
        std::this_thread::sleep_for(std::chrono::milliseconds(10));
    CHECK(!obs_output_active(out));
    const auto *error = obs_output_get_last_error(out);
    const bool ok = !error || !*error;
    obs_output_release(out);
    for (auto *aac : encoders) obs_encoder_release(aac);
    obs_encoder_release(enc);
    obs_wait_for_destroy_queue();
    video_output_close(video);
    if (audio) audio_output_close(audio);
    std::printf("libobs %s: %d frames, %zu bytes extradata\n", obs_get_version_string(), total, size);
    obs_shutdown();
    CHECK(total == count);
    CHECK(ok);
    return 0;
}
