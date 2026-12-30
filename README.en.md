# AnyGPU AV1 (Solo GPU AV1)

[日本語](README.md) | **English**

> **Pure Vulkan Compute Standalone AV1 Encoder** — No NVENC, AMF, QSV, Vulkan Video, CUDA, or CPU codec required.  
> Generates spec-compliant AV1 bitstreams entirely on any Vulkan 1.1+ GPU (NVIDIA, AMD, iGPU, Linux/Windows), with native **OBS Studio**, **FFmpeg**, and **AviUtl2** plugin integrations.

**AnyGPU AV1 (Solo GPU AV1)** is an experimental real-time AV1 video encoder built entirely on **Vulkan 1.1 Compute shaders**, without relying on dedicated hardware AV1 encoder blocks (NVENC / AMF / QSV / Vulkan Video) or CPU-side video encoders.

Any GPU capable of Vulkan Compute—including older generations without hardware AV1 encoding (GTX 10 / 16, RTX 20 / 30, RX 6000 series, and integrated GPUs)—can encode AV1 in real time using the exact same shader pipeline.

---

## What's new in v0.16.0

- AV1 v2 presets accept any even height from 8 through 1088, including `1600×900`, in the CLI, C ABI, FFmpeg, OBS and AviUtl2. Legacy v1 requires a multiple of 8. Mixed-resolution `--batch` jobs no longer inherit motion vectors from earlier clips.
- `SOLO_FLAGS_QUALITY` stays at `8356593575`. Optional Phase 11 flags enable thorough 16×16 ME (bit 6), compound prediction (23), perceptual AQ (26), a smaller filter-switch margin (37), stronger deblocking (39) and COOP4 (45). `tools/solo_common.py` now tags raw YUV references as limited-range BT.709 for quality measurements.
- [OBS Studio 33](docs/solo-av2-integrations.md) records AV2 with AAC directly to MKV. Selecting MP4 automatically remuxes the recording with faststart on stop. Use `record_av2.lua` to assign start, stop and toggle hotkeys.

## Key Features

- **100% GPU Compute Pipeline (Zero Lookahead, Ultra-Low Latency)**:
  - Upload, downsampling pyramid, motion estimation (ME), transform/quantization, intra prediction, loop filters (DLF + CDEF), adaptive multi-symbol range coding, and OBU packing all run in a **single Vulkan submission per frame**.
  - The host CPU only handles frame I/O and Vulkan command submission (**< 0.35 ms/frame** CPU time at 1080p60 on RTX 5070 Ti).
- **Spec-Compliant AV1 (8/10-bit, 4:2:0 / 4:2:2 / 4:4:4, Main / High / Professional Profiles)**:
  - Phase 12 adds all **6 pixel formats** (`8/10-bit 4:2:0`, `8/10-bit 4:2:2`, `8/10-bit 4:4:4`) via a dedicated companion SPIR-V (`solo_v2_ext.spv`), keeping the existing 8-bit 4:2:0 shaders byte-identical and at full speed.
  - 64×64 / 32×32 / 16×16 / 8×8 partitions, 32×32 down to 4×4 DCT/ADST (plus rectangular chroma transforms for 4:2:2), LAST + temporal-projected GOLDEN search, 8-tap `EIGHTTAP_REGULAR`/`SHARP` quarter-pel interpolation, 7-mode luma & 5-mode chroma intra prediction, DLF + Wave32/Wave64 CDEF, GPU-MCU indirect dispatch with integer MLP routing (`Jev v2`), cooperative range coding, and adaptive CDFs.
  - Verified **bit-exact** across all 6 formats against `libdav1d`, `libaom-av1`, internal GPU reconstruction, and cross-vendor GPUs (identical IVF output bytes).
- **Application Integrations**:
  - **OBS Studio plugin** (`anygpuav1_solo.dll` / `libanygpuav1_solo.so` — supports `I420`/`NV12`/`P010`/`I422`/`I444`)
  - **FFmpeg native encoder** (`-c:v anygpu_solo_av1` — all 6 pixel formats)
  - **AviUtl ExEdit2 output plugin** (`anygpuav1_solo.auo2` — supports 16-bit `PA64` input for 10-bit export)

---

## Measured Encoding Performance by GPU

> All numbers below are measured using pure Vulkan Compute (no hardware video encoder blocks). Test clips (`captureA/B` 1080p60 real-world footage vs. synthetic `pattern.py`) and flag revisions are noted explicitly.

### 1. Latest Flagship Preset (Phase 11: `quality` / `SOLO_FLAGS=8356593575`)

| GPU | OS | Resolution / Bitrate | Clip | Speed (fps) | Median Round Trip at 60 Hz Input | 60 Hz Real-Time (600f) |
|---|---|---|---|---:|---:|---|
| **NVIDIA GeForce RTX 5070 Ti** | Windows | 1080p / 8 Mbps | Real footage (2 clips) | **699.1 – 720.4 fps** | 2.5 ms | **0 / 1,200 late** (p99 4.4–4.5 ms) |
| **NVIDIA GeForce RTX 5070 Ti** | Windows | 1080p / 8 Mbps | `pattern.py` | **961.0 fps** | — | — |
| **NVIDIA GeForce RTX 5070 Ti** | Windows | 720p / 5 Mbps | `pattern.py` | **1593.7 fps** | — | — |
| **AMD Radeon Integrated GPU (2-CU iGPU)** | Windows | 720p / 5 Mbps | Real footage (2 clips) | **99.3 – 103.4 fps** | 12.2–12.5 ms | 0–2 / 600 late (five runs per clip, median 1) |
| **AMD Radeon Integrated GPU (2-CU iGPU)** | Windows | 720p / 5 Mbps (`balanced`, measured with Phase 9) | Real footage (2 clips) | **91.0 – 104.0 fps** | — | **0 / 1,200 late** |

> Speeds use the CLI default of two frames in flight. The OBS / FFmpeg / AviUtl2 plugins encode one frame at a time and run about 25% slower than this (about 5% on the iGPU).

### 2. Cross-GPU Benchmarks (Phase 7B Baseline `SOLO_FLAGS=35094439` / Fast `423`, `pattern.py`, 8 Mbps)

> Cross-platform verification measurements across Windows and Linux GPUs. Discrete GPUs are faster and higher quality on Phase 8A–11.

| GPU | OS | 1080p (`35094439`) | 720p (`35094439`) | 1080p Fast (`423`) | 720p Fast (`423`) | Notes |
|---|---|---:|---:|---:|---:|---|
| **NVIDIA GeForce RTX 3060** | Linux | **289.7 fps** (3.36 ms) | **373.3 fps** (2.62 ms) | 727.8 fps | 925.4 fps | Comfortable 1080p60 |
| **AMD Radeon RX 6700 XT** | Linux | **251.9 fps** (3.26 ms) | **290.7 fps** (2.62 ms) | 350.1 fps | 335.1 fps | Reference run while VRChat was active |
| **NVIDIA GeForce GTX 1070 Ti** | Windows | **173.2 fps** (5.49 ms) | — | 286.9 fps | — | Comfortable 1080p60 on Pascal |
| **NVIDIA GeForce RTX 2060 SUPER** | Linux | **160.8 fps** (6.09 ms) | **216.9 fps** (4.54 ms) | 155.8 fps | 456.5 fps | Reference run on open-source Mesa NVK driver |
| **NVIDIA GeForce GTX 1650** | Linux | **103.0 fps** (9.58 ms) | **153.9 fps** (6.46 ms) | 186.5 fps | 273.7 fps | Reference run on open-source Mesa NVK driver (>1080p60 even on entry-level GPU) |
| **AMD Radeon Integrated GPU (2-CU iGPU)** | Windows | 50.5 – 52.7 fps (real) | **98.0 – 103.0 fps** (real) | 113.3 fps (real) | — | Real-time 720p60 capable |

### 3. Quality Results (1080p60, 8 Mbps, 180 Frames, 2 Real-World Clips)

| Encoder / Preset | Clip B (VMAF / PSNR-Y / SSIM) | Clip A (VMAF / PSNR-Y / SSIM) |
|---|---|---|
| **Solo GPU AV1 Phase 11 (`8356593575`)** | **90.316 / 34.864 / 0.99150** | **85.922 / 31.050 / 0.97516** |
| Solo GPU AV1 Phase 10 (`4061626279`) | 88.590 / 34.410 / 0.99000 | 81.660 / 30.524 / 0.97037 |
| Solo GPU AV1 Phase 9 (`1914142631`) | 87.861 / 34.131 / 0.98967 | 80.126 / 30.260 / 0.97004 |
| Solo GPU AV1 Phase 8B (`840400807`) | 87.465 / 33.917 / 0.98896 | 80.178 / 30.232 / 0.97002 |
| Solo GPU AV1 Phase 8A (`303529895`) | 86.050 / 33.413 / 0.98793 | 78.336 / 29.959 / 0.96650 |
| SVT-AV1 v4.3.0 Preset 11 RTC (CPU reference) | 88.836 / 35.356 / 0.98898 | 78.553 / 30.627 / 0.96306 |

- Phase 11 beats SVT-AV1 P11 RTC in VMAF and SSIM on both clips. In PSNR-Y it leads only on Clip A and is 0.49 dB behind on Clip B. On seven clips not used for tuning, BD-rate against Phase 10 improves on 7/7 in VMAF, 6/7 in SSIM and 5/7 in PSNR-Y; a noise-dominated clip gets worse in PSNR-Y and SSIM.

---

## Architecture & Project Layout

### 1. Pipeline Overview

The encoder engine is exposed via a shared C-ABI core library (`src/solo_api.h` + `src/solo_core.cpp`), allowing the standalone CLI, OBS Studio, FFmpeg, and AviUtl2 plugins to share the exact same Vulkan Compute pipeline.

```mermaid
flowchart LR
    subgraph Apps["Frontends & Plugins"]
        CLI["CLI (tools/solo.cpp)"]
        OBS["OBS Studio (integrations/obs/solo_obs.cpp)"]
        FF["FFmpeg (integrations/ffmpeg/anygpu_solo_enc.c)"]
        AUO["AviUtl2 (integrations/aviutl2/anygpuav1_solo.cpp)"]
    end

    subgraph Core["Shared C-ABI Core"]
        API["src/solo_api.h / src/solo_core.cpp"]
        TBL["av1_tables_v2.bin + solo_v2.spv\n(solo_v2_dp4a.spv on capable GPUs)"]
    end

    subgraph GPU["Vulkan 1.1 Compute 1-Submit Pipeline (src/solo_v2.comp)"]
        S1["1. Setup & Pyramid\n(I420/NV12 Upload + 1/2 & 1/4 Downsample)"]
        S2["2. Motion Estimation\n(16x16 Hierarchical ME + Subpel + GOLDEN)"]
        S3["3. GPU-MCU Routing & RC\n(Jev v2 Integer MLP + Indirect 8x8 Split + RC)"]
        S4["4. Transform & Recon\n(32x32..4x4 DCT/ADST + 7/5ch Intra)"]
        S5["5. Loop Filters\n(DLF + Wave32/64 CDEF)"]
        S6["6. Syntax & Range Coder\n(Adaptive CDF Range Coding + OBU Pack)"]
        S1 --> S2 --> S3 --> S4 --> S5 --> S6
    end

    CLI --> GPU
    OBS --> API
    FF --> API
    AUO --> API
    API --> TBL --> GPU
```

### 2. Directory Structure

```text
anygpuav1/
├── LICENSE                       # BSD 2-Clause License
├── THIRD_PARTY_NOTICES.md        # Notices for AOM, libaom, SVT-AV1, av1gpu, AviUtl2 SDK, etc.
├── README.md                     # Japanese README
├── README.en.md                  # English README (this file)
├── src/                          # Core encoder & Vulkan Compute shaders
│   ├── solo_api.h                #   Public C-ABI header (I420/NV12 input, OBU/AV1C output)
│   ├── solo_core.cpp             #   Shared encoder core (dynamic bitrate, force-keyframe)
│   ├── solo_v2.comp              #   Main Solo v2 Compute shader entry & stage dispatcher
│   ├── solo_v2_me.glsl           #   Hierarchical ME, full-256px subpel, temporal GOLDEN search
│   ├── solo_v2_motion.glsl       #   Motion field propagation, filter choice, inter/intra decision
│   ├── solo_v2_route.glsl        #   GPU-MCU indirect queue, Jev v2 integer MLP, rate control
│   ├── solo_v2_tx.glsl           #   DCT/ADST transform, quantization, recon, 7/5-mode intra
│   ├── solo_v2_filters.glsl      #   Deblocking Loop Filter (DLF) & Wave32/Wave64 CDEF
│   ├── solo_v2_syntax.glsl       #   AV1 syntax, cooperative range encoder, OBU packing
│   ├── solo_regular.glsl         #   8-tap EIGHTTAP_REGULAR interpolation
│   ├── solo_fraction.glsl        #   v1 fractional ME helper
│   └── solo.comp                 #   Legacy v1 shader (flags=423/951 compatibility)
├── integrations/                 # Host application integrations
│   ├── obs/                      #   OBS Studio plugin (solo_obs.cpp, test_obs_solo.cpp)
│   ├── ffmpeg/                   #   FFmpeg native encoder (anygpu_solo_enc.c, patcher)
│   └── aviutl2/                  #   AviUtl ExEdit2 output plugin (.auo2 + MIT SDK output2.h)
├── models/                       # Jev integer MLP weights (JSON, SHA-256 verified)
│   ├── solo-v2-jev-v2.json
│   └── solo-v2-jev.json
├── tools/                        # Build, table generation, verification, and Linux test kit
│   ├── solo.cpp                  #   Standalone CLI encoder
│   ├── solo_tables.py            #   AV1 table & SPIR-V build driver
│   ├── solo_v2_tables.py         #   Solo v2 CDF banks, butterfly schedules, Jev GLSL generator
│   ├── solo_tables.json          #   Standalone AV1 normative table snapshot (builds without deps/)
│   ├── solo_butterflies.glsl     #   Standalone AV1 integer DCT/ADST butterfly snapshot
│   ├── build_solo.{ps1,sh}       #   CLI + shader build scripts
│   ├── build_solo_core.{ps1,sh}  #   Shared C-ABI core library build scripts
│   ├── build_obs_solo.{ps1,sh}   #   OBS Studio plugin build scripts
│   ├── build_ffmpeg_solo.{ps1,sh}#   FFmpeg native integration build scripts
│   ├── build_aviutl2_solo.ps1    #   AviUtl2 .auo2 plugin build script
│   ├── solo_linux_test.{sh,py}   #   Linux GPU verification & benchmark suite
│   └── check_solo*.py / pace_solo.py / verify_integrations.py / pattern.py
└── docs/                         # Detailed documentation
    ├── solo.md                   #   CLI options, bitflags, and phase specifications
    ├── integrations.md           #   OBS / FFmpeg / AviUtl2 build & install guides
    ├── solo-linux.md             #   Linux build & test guide
    ├── solo-v2-jev.md            #   GPU-MCU & Jev integer MLP specification
    └── solo-notices.md           #   Detailed third-party notices
```

---

## Presets

| Preset | `SOLO_FLAGS` | Recommended Use |
|---|---:|---|
| **`quality`** (default) | `8356593575` | Discrete GPUs (Phase 11, highest quality) |
| **`10`** | `4061626279` | Previous flagship (Phase 10) |
| **`9`** | `1914142631` | Older flagship (Phase 9) |
| **`balanced`** | `303529895` | 2-CU iGPUs needing strict 0-late at 720p60 or lower GPU load (Phase 8A uniform tiles) |
| **`fast`** | `35094439` | Lightweight mode / Phase 7B Jev v2 baseline |

---

## Build & Quick Start

### Prerequisites

- **Vulkan 1.1+ capable GPU & driver**
- **Vulkan SDK** (`glslc`, `spirv-val`, Vulkan headers/loader)
- **Python 3.9+** (with `numpy` for test pattern generation and Jev tooling)
- **C++17 compiler** (Windows: Visual Studio / Build Tools MSVC; Linux: GCC or Clang)

### Windows (PowerShell)

```powershell
# 1. Generate shaders/tables and build the CLI (build/solo.exe)
pwsh -NoProfile -File tools/build_solo.ps1

# 2. Generate a synthetic test clip and encode (1080p60 / 8 Mbps / Phase 11)
python tools/pattern.py --raw-yuv build/test.yuv
$env:SOLO_FLAGS='8356593575'
$env:SOLO_KBPS='8000'
.\build\solo.exe build\test.yuv build\out.ivf 1920 1080 120 0 160 build\timing 64 0 120 56

# 3. Build shared C-ABI core & plugins
pwsh -NoProfile -File tools/build_solo_core.ps1
pwsh -NoProfile -File tools/build_obs_solo.ps1
pwsh -NoProfile -File tools/build_aviutl2_solo.ps1
```

### Linux (Bash)

```bash
# Example dependencies (Ubuntu / Debian)
# sudo apt install g++ python3 python3-numpy libvulkan-dev glslc spirv-tools

# 1. Rebuild shaders & compile CLI
bash tools/build_solo.sh --rebuild-shaders

# 2. Run verification & benchmark suite on GPU 0
bash tools/solo_linux_test.sh --device 0

# 3. Build shared C-ABI core & OBS plugin
bash tools/build_solo_core.sh
bash tools/build_obs_solo.sh
```

Prebuilt Windows binaries (AV1 CLI, AV2 CLI, and OBS/FFmpeg/AviUtl2 plugins) and the standalone Linux test kit are available on the [GitHub Releases](https://github.com/mizuyoukanao/anygpuav1/releases) page. See [docs/integrations.md](docs/integrations.md) for detailed plugin installation instructions.

---

## Solo GPU AV2 (Experimental — Phase AV2-4)

This repository also includes a standalone pure Vulkan 1.1 Compute **AV2 v1.0 (`.obu`)** encoder and decoder (`src/solo_av2*`, `tools/solo_av2*`). See [docs/solo-av2.md](docs/solo-av2.md) and [docs/solo-av2-integrations.md](docs/solo-av2-integrations.md) for full details.

- **Conformance**: All 81 conditions × 648 encodes across 14 geometries (`16×16`–`1920×1088` + 4K `3840×2160`), Q 1–255, tool combinations, and tile grids—plus **all 81 GPU decode conditions × 1,636 frames on both RTX and Radeon**—pass **GPU recon == Vulkan Compute GPU decode == VideoLAN `dav2d --strict 1` bit-exact decode**, **RTX == Radeon `.obu` byte identity**, and **cooperative == sequential MSAC / 1-in-flight == 2-in-flight identity**.
- **Measured 1080p60 / 8 Mbps Quality (Quality Default `--tools 191`, Phase AV2-4)**:
  - Improves VMAF and SSIM BD-rate across **all 7 benchmark clips vs both AV2-2 and AV2-3** (7-clip average: **−3.87% VMAF vs AV2-2 / −3.28% VMAF vs AV2-3**).
  - Clip B: **VMAF 94.801 / PSNR-Y 37.528 dB** (−3.09% VMAF / −2.76% PSNR-Y / −5.83% SSIM vs AV2-2), plus consistent gains on `captureA` (−1.66% vs AV2-3), `motion` (−3.81%), `zoom` (−3.54%), `fractal` (−3.46%), `grain` (−9.61%), and newly added blind `fractal2`/`grain2`.
- **Speed & Real-Time Latency (Phase AV2-4)**:
  - **RTX 5070 Ti (1080p8M)**: Full quality + 16×8 tiles (`--tools 191 --tiles 16x8`) gains **+11.9–13.9%** in same-day A/B tests (409–494 fps, VMAF 94.39 / 91.51), **0 / 1,198 late** at 60 Hz (p99 5.2–5.8 ms).
  - **AMD Radeon 2-CU iGPU (720p5M)**: Fast preset (`--tools 197`) reaches **87.6 / 106.9 fps** (**+26–32% faster vs AV2-3**), **0 / 718 late** at 720p30 (`16x8` + `--key-budget-pct 50`), cutting 720p60 late frames from 286 → 115 / 1,198 (use AV1 for strict 0-late 720p60 on 2-CU iGPUs).
- **Low-CPU Playback & Pure Vulkan Compute GPU AV2 Decoder**:
  - NASM SIMD `libdav2d` + GPU YUV texture presentation (default, 4 threads) cuts average 1080p60 playback CPU from 14.62% → **3.1–3.6% (~75–79% reduction)**.
  - Also includes a **pure Vulkan 1.1 Compute AV2 decoder** (`src/solo_av2_dec.comp`, tile-parallel MSAC → IDCT → MC/Intra → Deblock → CDEF on GPU, **151.6 fps** via FFmpeg / **208.9 fps** C-API 2-in-flight async, **4.84%** avg CPU, selectable via `SOLO_AV2_DEC=gpu` with seamless automatic CPU fallback).
- **Build**: Windows `pwsh -NoProfile -File tools/build_solo_av2.ps1`; Linux `bash tools/build_solo_av2.sh --snapshot-only`.
- **Plugins & Local Playback**: Includes the shared AV2 C-ABI core (`src/solo_av2_api.h` / `src/solo_av2_core.cpp`), **FFmpeg native AV2 encoder (`-c:v anygpu_solo_av2`) + GPU/SIMD AV2 decoder + standalone `ffplay.exe` player (`tools/play_av2.cmd`)**, **AviUtl2 output plugin (`anygpuav2_solo.auo2`)**, and **OBS Studio 33 MKV, MP4 and OBU recording plugin (`anygpuav2_solo.dll` + `record_av2.lua`)**. See [docs/solo-av2-integrations.md](docs/solo-av2-integrations.md).

---

## License & Credits

### License

- This repository is licensed under the **[BSD 2-Clause License](LICENSE)**.
- **AV1 / AV2 Patents**: This project does not grant independent patent rights. Refer to the Alliance for Open Media's [AOMedia Patent License 1.0](https://aomedia.org/license/patent-license/) for patent terms.
- **Plugin Distribution Notes**:
  - **OBS Studio plugin** (`integrations/obs/solo_obs.cpp`): Source is BSD 2-Clause; compiled binaries linked against GPLv2+ `libobs` must be redistributed under **GPLv2 or later**.
  - **FFmpeg encoder** (`integrations/ffmpeg/anygpu_solo_enc.c`): Source is BSD 2-Clause (compatible with LGPLv2.1+ and GPLv2+); compiled `ffmpeg` binaries follow FFmpeg's build configuration license.
  - **AviUtl2 SDK header** (`integrations/aviutl2/output2.h`): Redistributed from Kenkun's AviUtl ExEdit2 Plugin SDK under the **MIT License**.

### Credits & Acknowledgments

Full license texts and attributions are in [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md) and [docs/solo-av2-notices.md](docs/solo-av2-notices.md).

- **Alliance for Open Media (AOM)** — AV1 / AV2 Bitstream Specifications, `libaom`, `SVT-AV1`, and `SVT-AV2` (normative CDFs and integer transform butterfly schedules)
- **VideoLAN (`dav1d` / `dav2d`)** — Conformance decoding and AV2 normative table reference (BSD 2-Clause)
- **maddog107 / av1gpu** — AV1 normative table generation and GPU range-coding design reference
- **Kenkun** — AviUtl ExEdit2 Plugin SDK (`output2.h`, MIT License)
- **OBS Project / FFmpeg / Khronos Group (Vulkan)** — Host plugin APIs and Vulkan Compute ecosystem
- **Netflix (`VMAF`)** — Quality evaluation tool
- **Architectural references**:
  - `kusuriya-labs/shelf` (GPU-MCU / workgroup scheduling insights)
  - `jyohukuchan/rdna2-av1-gpu-encoding-postmortem` (GPU synchronization & granularity analysis)
  - `7drien/av1forGPU` & `DeadFrostt/MetalAV1` (GPU block analysis & motion estimation references)
