# AnyGPU AV1 (Solo GPU AV1)

**日本語** | [English](README.en.md)

> **Pure Vulkan Compute Standalone AV1 Encoder** — No NVENC, AMF, QSV, Vulkan Video, CUDA, or CPU codec required.  
> Generates spec-compliant AV1 bitstreams entirely on any Vulkan 1.1+ GPU (NVIDIA, AMD, iGPU, Linux/Windows), with native **OBS Studio**, **FFmpeg**, and **AviUtl2** plugin integrations.

**AnyGPU AV1（Solo GPU AV1）** は、専用ハードウェアエンコーダ（NVENC / AMF / QSV / Vulkan Video）や CPU 側コーデックを一切使わず、**Vulkan 1.1 Compute シェーダ単体**で AV1 ビットストリームをリアルタイム生成する実験的エンコーダです。

ハードウェア AV1 エンコーダを持たない世代の GPU（GTX 10 / 16 / RTX 20 / 30 / RX 6000 系や内蔵 GPU など）を含め、Vulkan Compute が動作する GPU であれば同じコードベースで AV1 リアルタイムエンコードを行えます。

---

## v0.17.0 の変更点

- **[AV1 Phase 13](docs/solo.md)** は FFmpeg の `-preset phase13` または CLI の `SOLO_FLAGS=105561472860071` で選択。既定の `quality`（Phase 11）比で、1080p の平均 BD-rate（VMAF / PSNR-Y / SSIM）は開発 7 本で −0.76% / −1.07% / −1.01%、未見 2 本で −2.88% / −6.79% / −6.22%。
- RTX 5070 Ti の 8-bit 4:2:0 は 2 枚並行で 2.7～5.3% 高速化。拡張 5 形式（10-bit 4:2:0、8/10-bit 4:2:2・4:4:4）は RTX で 3.2～6.6%、Radeon 内蔵 GPU で 11.4～14.0% 高速化。10-bit 4:2:0 の PSNR-Y が 8-bit 以上になった測定点は 2/12 から 10/12 に増加。
- **[AV2-5・AV2-6](docs/solo-av2.md)** で Vulkan 1.1 Compute の符号器と GPU 復号器を拡張。AV2-5 は明示的 CfL（+256）、インター輝度 IDTX（+512）、色差 RDOQ（+1024）に対応。AV2-6 の `--tools 30911` は既定の `191` に GOLDEN 動き探索（+2048）、LAST と GOLDEN の複合予測（+4096）、AV2 固有の色差 CCSO（+8192）、二乗誤差による参照選択（+16384）を追加。AV2-5 の 3 ビットは含まない。

## 主な特徴

- **完全 GPU 単体エンコード（ゼロ先読み・超低遅延）**:
  - 入力転送・縮小・動き探索（ME）・変換/量子化・イントラ予測・ループフィルタ（DLF / CDEF）・適応確率エントロピー符号化（レンジコーダ）・OBU パックまでを **1 フレーム 1 Submit** で GPU 上に完結。
  - ホスト CPU はフレーム入出力と Vulkan コマンド投入のみ（RTX 5070 Ti 1080p60 時 CPU 負荷 **0.35 ms/frame 未満**）。
- **AV1 仕様準拠（8/10-bit・4:2:0 / 4:2:2 / 4:4:4、Main / High / Professional Profile）**:
  - Phase 12 より **全 6 画素形式**（`8/10-bit 4:2:0`・`8/10-bit 4:2:2`・`8/10-bit 4:4:4`）に対応（拡張形式は専用 SPIR-V `solo_v2_ext.spv` で分離し、既存 8-bit 4:2:0 の出力と速度を完全維持）。
  - 64×64 / 32×32 / 16×16 / 8×8 パーティション、32×32〜4×4 DCT/ADST（4:2:2 は矩形色差変換）、LAST＋GOLDEN 時間外挿探索、`EIGHTTAP_REGULAR` / `SHARP` 8 タップ 1/4 画素補間、輝度 7 モード・色差 5 モードイントラ、DLF + CDEF、GPU-MCU 間接ディスパッチ＋整数 MLP 判定（Jev v2）、Wave32/Wave64 並列化、マルチシンボル適応 CDF レンジ符号化を実装。
  - 全 6 形式とも `libdav1d`・`libaom-av1` 復号および GPU 再構成画素と **完全一致（ビット決定性・GPU 間 IVF バイト一致）** を検証済み。
- **実用アプリケーション統合**:
  - **OBS Studio プラグイン** (`anygpuav1_solo.dll` / `libanygpuav1_solo.so` — `I420`/`NV12`/`P010`/`I422`/`I444` 対応)
  - **FFmpeg ネイティブエンコーダ** (`-c:v anygpu_solo_av1` — 8/10-bit 4:2:0/4:2:2/4:4:4 全対応)
  - **AviUtl ExEdit2 出力プラグイン** (`anygpuav1_solo.auo2` — `PA64` 16-bit 入力からの 10-bit 出力対応)

---

## GPU ごとのエンコード速度（実測値）

> 各数値は Vulkan Compute 単体（専用ハードウェアエンコーダ不使用）での実測値です。テスト条件（実写 1080p60 / 合成テスト `pattern.py` / 世代フラグ）の違いを明記しています。

### 1. 最新主力設定（Phase 11: `quality` / `SOLO_FLAGS=8356593575`）

| GPU | OS | 解像度・ビットレート | 素材 | 速度 (fps) | 60 Hz 入力時の 1 枚の往復 (中央値) | 60 Hz リアルタイム (600f) |
|---|---|---|---|---:|---:|---|
| **NVIDIA GeForce RTX 5070 Ti** | Windows | 1080p / 8 Mbps | 実写 2 種 | **699.1 – 720.4 fps** | 2.5 ms | **0 / 1,200 late** (p99 4.4–4.5 ms) |
| **NVIDIA GeForce RTX 5070 Ti** | Windows | 1080p / 8 Mbps | `pattern.py` | **961.0 fps** | — | — |
| **NVIDIA GeForce RTX 5070 Ti** | Windows | 720p / 5 Mbps | `pattern.py` | **1593.7 fps** | — | — |
| **AMD Radeon 内蔵 GPU (2-CU 級 iGPU)** | Windows | 720p / 5 Mbps | 実写 2 種 | **99.3 – 103.4 fps** | 12.2–12.5 ms | 0–2 / 600 late（5 回ずつの測定、中央値 1） |
| **AMD Radeon 内蔵 GPU (2-CU 級 iGPU)** | Windows | 720p / 5 Mbps (`balanced`、Phase 9 時の測定) | 実写 2 種 | **91.0 – 104.0 fps** | — | **0 / 1,200 late** |

> fps は CLI の既定（2 枚同時投入）での値です。OBS / FFmpeg / AviUtl2 プラグインは 1 枚ずつ処理するため、これより 1/4 ほど低くなります（内蔵 GPU では約 5%）。

### 2. マルチ GPU 横断実測（Phase 7B 基準 `SOLO_FLAGS=35094439` / 軽量 `423`、`pattern.py`・8 Mbps）

> 下記は Windows / Linux 各 GPU でのクロスプラットフォーム動作確認・性能測定値です（Phase 8A〜11 で単体 GPU はさらに高速化・高画質化されています）。

| GPU | OS | 1080p (`35094439`) | 720p (`35094439`) | 1080p 軽量 (`423`) | 720p 軽量 (`423`) | 備考 |
|---|---|---:|---:|---:|---:|---|
| **NVIDIA GeForce RTX 3060** | Linux | **289.7 fps** (3.36 ms) | **373.3 fps** (2.62 ms) | 727.8 fps | 925.4 fps | 1080p60 余裕 |
| **AMD Radeon RX 6700 XT** | Linux | **251.9 fps** (3.26 ms) | **290.7 fps** (2.62 ms) | 350.1 fps | 335.1 fps | ※ゲーム（VRChat）同時起動中の参考値 |
| **NVIDIA GeForce GTX 1070 Ti** | Windows | **173.2 fps** (5.49 ms) | — | 286.9 fps | — | Pascal 世代で 1080p60 余裕 |
| **NVIDIA GeForce RTX 2060 SUPER** | Linux | **160.8 fps** (6.09 ms) | **216.9 fps** (4.54 ms) | 155.8 fps | 456.5 fps | ※オープンソース Mesa NVK ドライバでの参考値 |
| **NVIDIA GeForce GTX 1650** | Linux | **103.0 fps** (9.58 ms) | **153.9 fps** (6.46 ms) | 186.5 fps | 273.7 fps | ※オープンソース Mesa NVK ドライバでの参考値（エントリー GPU でも 1080p60 超え） |
| **AMD Radeon 内蔵 GPU (2-CU 級 iGPU)** | Windows | 50.5 – 52.7 fps (実写) | **98.0 – 103.0 fps** (実写) | 113.3 fps (実写) | — | 720p60 リアルタイム対応 |

### 3. 画質実績（1080p60・8 Mbps・180 フレーム実写 2 種）

| エンコーダ / 設定 | 実写 B (VMAF / PSNR-Y / SSIM) | 実写 A (VMAF / PSNR-Y / SSIM) |
|---|---|---|
| **Solo GPU AV1 Phase 11 (`8356593575`)** | **90.316 / 34.864 / 0.99150** | **85.922 / 31.050 / 0.97516** |
| Solo GPU AV1 Phase 10 (`4061626279`) | 88.590 / 34.410 / 0.99000 | 81.660 / 30.524 / 0.97037 |
| Solo GPU AV1 Phase 9 (`1914142631`) | 87.861 / 34.131 / 0.98967 | 80.126 / 30.260 / 0.97004 |
| Solo GPU AV1 Phase 8B (`840400807`) | 87.465 / 33.917 / 0.98896 | 80.178 / 30.232 / 0.97002 |
| Solo GPU AV1 Phase 8A (`303529895`) | 86.050 / 33.413 / 0.98793 | 78.336 / 29.959 / 0.96650 |
| SVT-AV1 v4.3.0 Preset 11 RTC（CPU 参考値） | 88.836 / 35.356 / 0.98898 | 78.553 / 30.627 / 0.96306 |

- Phase 11 は VMAF と SSIM が両素材で SVT-AV1 P11 RTC を上回り、PSNR-Y は実写 A だけ上回ります（実写 B は 0.49 dB 低い）。調整に使っていない 7 素材の BD-rate では、Phase 10 比で VMAF が 7/7、SSIM が 6/7、PSNR-Y が 5/7 で改善し、ノイズ主体の素材では PSNR-Y と SSIM が悪化しました。

---

## プログラム構造

### 1. アーキテクチャ概要

エンコード本体は共有 C-ABI コアライブラリ（`src/solo_api.h` + `src/solo_core.cpp`）に集約され、CLI・OBS・FFmpeg・AviUtl2 のすべてが同一の Vulkan Compute パイプラインを共有します。

```mermaid
flowchart LR
    subgraph Apps["フロントエンド / プラグイン"]
        CLI["CLI (tools/solo.cpp)"]
        OBS["OBS Studio (integrations/obs/solo_obs.cpp)"]
        FF["FFmpeg (integrations/ffmpeg/anygpu_solo_enc.c)"]
        AUO["AviUtl2 (integrations/aviutl2/anygpuav1_solo.cpp)"]
    end

    subgraph Core["共有 C-ABI コア"]
        API["src/solo_api.h / src/solo_core.cpp"]
        TBL["av1_tables_v2.bin + solo_v2.spv\n(対応 GPU では solo_v2_dp4a.spv)"]
    end

    subgraph GPU["Vulkan 1.1 Compute 1-Submit パイプライン (src/solo_v2.comp)"]
        S1["1. Setup & Pyramid\n(I420/NV12 転送 + 1/2・1/4 縮小)"]
        S2["2. Motion Estimation\n(16x16 階層探索 + Subpel + GOLDEN)"]
        S3["3. GPU-MCU Routing & RC\n(Jev v2 整数 MLP + 間接 8x8 分割 + RC)"]
        S4["4. Transform & Recon\n(32x32/16x16/8x8/4x4 DCT/ADST + 7/5ch Intra)"]
        S5["5. Loop Filters\n(DLF + Wave32/64 CDEF)"]
        S6["6. Syntax & Range Coder\n(適応 CDF レンジ符号化 + OBU Pack)"]
        S1 --> S2 --> S3 --> S4 --> S5 --> S6
    end

    CLI --> GPU
    OBS --> API
    FF --> API
    AUO --> API
    API --> TBL --> GPU
```

### 2. ディレクトリ構成

```text
anygpuav1/
├── LICENSE                       # BSD 2-Clause License
├── THIRD_PARTY_NOTICES.md        # AOM / libaom / SVT-AV1 / av1gpu / AviUtl2 SDK 等の権利表記
├── README.md                     # 本ドキュメント
├── src/                          # エンコーダコア & Vulkan Compute シェーダ
│   ├── solo_api.h                #   C-ABI 公開ヘッダ (I420 / NV12 入力, OBU/AV1C 出力)
│   ├── solo_core.cpp             #   共有エンコーダコア実装 (動的ビットレート・強制キーフレーム対応)
│   ├── solo_accel.h              #   Vulkan 1.3 機能の実行時検出 (DP4a / 協調行列)
│   ├── solo_v2.comp              #   Solo v2 メイン Compute シェーダ (エントリ & ステージ制御)
│   ├── solo_v2_me.glsl           #   階層 ME・全 256 画素 1/4 画素探索・GOLDEN 時間外挿探索
│   ├── solo_v2_motion.glsl       #   動き場の伝搬・補間フィルター選択・P 内イントラ判定
│   ├── solo_v2_route.glsl        #   GPU-MCU 間接キュー・Jev v2 整数 MLP・レート制御
│   ├── solo_v2_tx.glsl           #   DCT/ADST 変換・量子化・再構成・輝度 7/色差 5 モードイントラ
│   ├── solo_v2_filters.glsl      #   デブロッキング (DLF) & Wave32/Wave64 CDEF
│   ├── solo_v2_syntax.glsl       #   AV1 構文生成・協調レンジコーダ・OBU ヘッダ/パック
│   ├── solo_dot.glsl             #   DP4a 版シェーダ用の整数内積
│   ├── solo_regular.glsl         #   8 タップ EIGHTTAP_REGULAR 補間
│   ├── solo_fraction.glsl        #   v1 小数画素補助
│   └── solo.comp                 #   v1 互換シェーダ (flags=423/951)
├── integrations/                 # ホストアプリケーション統合
│   ├── obs/                      #   OBS Studio プラグイン (solo_obs.cpp, test_obs_solo.cpp)
│   ├── ffmpeg/                   #   FFmpeg ネイティブエンコーダ (anygpu_solo_enc.c, patcher)
│   └── aviutl2/                  #   AviUtl ExEdit2 出力プラグイン (.auo2 + MIT SDK output2.h)
├── models/                       # Jev 整数 MLP 学習済み重み (JSON, SHA-256 検証付き)
│   ├── solo-v2-jev-v2.json
│   └── solo-v2-jev.json
├── tools/                        # ビルド・テーブル生成・検証・Linux テストキット
│   ├── solo.cpp                  #   スタンドアロン CLI エンコーダ
│   ├── solo_tables.py            #   AV1 テーブル＆SPIR-V ビルドドライバ
│   ├── solo_v2_tables.py         #   Solo v2 CDF バンク・バタフライ・Jev GLSL 生成
│   ├── solo_tables.json          #   AV1 仕様デフォルトテーブルスナップショット（deps 不要ビルド用）
│   ├── solo_butterflies.glsl     #   AV1 整数 DCT/ADST バタフライスナップショット
│   ├── build_solo.{ps1,sh}       #   CLI + シェーダビルド
│   ├── build_solo_core.{ps1,sh}  #   共有 C-ABI コアライブラリビルド
│   ├── build_obs_solo.{ps1,sh}   #   OBS プラグインビルド
│   ├── build_ffmpeg_solo.{ps1,sh}#   FFmpeg ネイティブ組み込みビルド
│   ├── build_aviutl2_solo.ps1    #   AviUtl2 .auo2 プラグインビルド
│   ├── solo_linux_test.{sh,py}   #   Linux 実機テストスイート
│   └── check_solo*.py / pace_solo.py / verify_integrations.py / pattern.py
└── docs/                         # 詳細ドキュメント
    ├── solo.md                   #   CLI オプション・フラグ詳細・各 Phase 仕様
    ├── integrations.md           #   OBS / FFmpeg / AviUtl2 導入・ビルド手順
    ├── solo-linux.md             #   Linux ビルド・検証手順
    ├── solo-v2-jev.md            #   GPU-MCU & Jev 整数 MLP 仕様
    └── solo-notices.md           #   サードパーティ通知詳細
```

---

## プリセット一覧

| プリセット | `SOLO_FLAGS` | 推奨用途 |
|---|---:|---|
| **`quality`**（既定） | `8356593575` | 単体 GPU 全般（Phase 11・最高画質） |
| **`10`** | `4061626279` | 前の主力（Phase 10） |
| **`9`** | `1914142631` | 旧主力（Phase 9） |
| **`balanced`** | `303529895` | 2-CU 級 iGPU の 720p60 厳密 0-late や省負荷重視（Phase 8A + 均等タイル） |
| **`fast`** | `35094439` | 軽量動作・旧世代比較用（Phase 7B Jev v2） |

---

## ビルド・実行方法

### 前提ツール

- **Vulkan 1.1+ 対応 GPU & ドライバ**
- **Vulkan SDK**（`glslc`, `spirv-val`, Vulkan ヘッダ/ローダ）
- **Python 3.9+**（テーブル & SPIR-V 生成用）
- **C++17 コンパイラ**（Windows: Visual Studio / Build Tools MSVC、Linux: GCC または Clang）

### Windows (PowerShell)

```powershell
# 1. シェーダ・テーブル生成と CLI (build/solo.exe) ビルド
pwsh -NoProfile -File tools/build_solo.ps1

# 2. テスト映像を生成してエンコード実行 (1080p60 / 8 Mbps / Phase 11)
python tools/pattern.py --raw-yuv build/test.yuv
$env:SOLO_FLAGS='8356593575'
$env:SOLO_KBPS='8000'
.\build\solo.exe build\test.yuv build\out.ivf 1920 1080 120 0 160 build\timing 64 0 120 56

# 3. 共有 C-ABI コア & 各プラグインのビルド
pwsh -NoProfile -File tools/build_solo_core.ps1
pwsh -NoProfile -File tools/build_obs_solo.ps1
pwsh -NoProfile -File tools/build_aviutl2_solo.ps1
```

### Linux (Bash)

```bash
# 依存パッケージ例 (Ubuntu / Debian)
# sudo apt install g++ python3 libvulkan-dev glslc spirv-tools

# 1. シェーダ生成＋CLI ビルド
bash tools/build_solo.sh --rebuild-shaders

# 2. 動作確認＆ベンチマークテスト実行
bash tools/solo_linux_test.sh --device 0

# 3. 共有 C-ABI コア & OBS プラグインビルド
bash tools/build_solo_core.sh
bash tools/build_obs_solo.sh
```

ビルド済みの Windows バイナリ（AV1 CLI・AV2 CLI および OBS / FFmpeg / AviUtl2 プラグイン集）と Linux テストキットは [GitHub Releases](https://github.com/mizuyoukanao/anygpuav1/releases) からダウンロードできます。OBS Studio・FFmpeg・AviUtl2 の詳しい導入方法・オプションは [docs/integrations.md](docs/integrations.md) を参照してください。

---

## Solo GPU AV2（実験版、Phase AV2-6）

[Vulkan 1.1 Compute 符号器・復号器](docs/solo-av2.md) は 8-bit 4:2:0 の I・P フレームに対応。画質設定の既定値は `--tools 191`。新しい構文の GPU 復号には同じ版のシェーダーと表を使用してください。

- `30911` の AV2-5 `191` 比での平均 BD-rate（VMAF / PSNR-Y / Cb / Cr）は、1080p・4/6/8/12 Mbps の開発 7 本で −1.31% / −3.43% / −16.52% / −10.82%、未見の合成映像 2 本で −2.68% / −8.80% / −20.55% / −19.31%。captureA では VMAF と PSNR-Y が悪化しました。
- RTX 5070 Ti の `30911`（1080p・8 Mbps、16×8 タイル）は 433～516 fps、60 Hz の期限超過は 0/1,198 枚。Vulkan 復号は C API で 542 fps、起動と rawvideo 出力を含む FFmpeg で 310 fps（表示速度は未測定）。
- AV2-4 と AV2-5 の比較で RTX の `191` は 5.5～5.7% 高速化（captureB は 500.69 fps）。Radeon 2 CU 内蔵 GPU の `197`（720p60・5 Mbps）では期限超過が AV2-4 の 99 枚から AV2-5 で 76 枚、AV2-6 で 77 枚に減少（各 1,198 枚）。
- RTX と Radeon の 157/157 条件で OBU が一致し、各 GPU の再構成画・GPU 復号画・`dav2d --strict 1` の復号画がビット単位で一致しました。
- **ビルド**: Windows は `pwsh -NoProfile -File tools/build_solo_av2.ps1`、Linux は `bash tools/build_solo_av2.sh --snapshot-only`。
- **プラグイン統合 & ローカル再生**: AV2 共有 C-ABI コア（`src/solo_av2_api.h` / `src/solo_av2_core.cpp`）、**FFmpeg ネイティブ AV2 エンコーダ（`-c:v anygpu_solo_av2`）＋GPU/SIMD デコーダ＋`ffplay.exe` ローカル再生ランチャー（`tools/play_av2.cmd`）**、**AviUtl2 出力プラグイン（`anygpuav2_solo.auo2`）**、**OBS Studio 33 専用 MKV・MP4・OBU 録画プラグイン（`anygpuav2_solo.dll` + `record_av2.lua`）** を同梱しています。手順は [docs/solo-av2-integrations.md](docs/solo-av2-integrations.md) を参照してください。

---

## ライセンスとクレジット

### ライセンス

- 本リポジトリのソースコードは **[BSD 2-Clause License](LICENSE)** の下で公開しています。
- **AV1 / AV2 特許**: 本プロジェクト自体は特許ライセンスを付与しません。AV1 / AV2 の特許条件については Alliance for Open Media の [AOMedia Patent License 1.0](https://aomedia.org/license/patent-license/) を参照してください。
- **プラグイン配布時の注意**:
  - **OBS Studio プラグイン** (`integrations/obs/solo_obs.cpp`): ソース自体は BSD 2-Clause ですが、GPLv2+ の `libobs` とリンクしたバイナリ（`.dll` / `.so`）を再配布する場合は **GPLv2 or later** が適用されます。
  - **FFmpeg エンコーダ** (`integrations/ffmpeg/anygpu_solo_enc.c`): ソースは BSD 2-Clause（LGPLv2.1+ / GPLv2+ 互換）です。ビルドした `ffmpeg` バイナリは FFmpeg 側の構成ライセンスに従います。
  - **AviUtl2 SDK ヘッダ** (`integrations/aviutl2/output2.h`): Kenkun 氏による AviUtl ExEdit2 Plugin SDK（MIT License）を同梱しています。

### クレジット・謝辞

詳細な権利表記・ライセンス全文は [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md) および [docs/solo-av2-notices.md](docs/solo-av2-notices.md) に記載しています。

- **Alliance for Open Media (AOM)** — AV1 / AV2 Bitstream Specification / `libaom` / `SVT-AV1` / `SVT-AV2`（規格・デフォルト CDF・整数変換バタフライ定義）
- **VideoLAN (`dav1d` / `dav2d`)** — AV1・AV2 準拠性検証および AV2 規範テーブル参照（BSD 2-Clause）
- **maddog107 / av1gpu** — AV1 規範テーブル生成および GPU 側レンジ符号化の設計参考
- **Kenkun（ＫＥＮくん）** — AviUtl ExEdit2 Plugin SDK (`output2.h`, MIT License)
- **OBS Project / FFmpeg / Khronos Group (Vulkan)** — ホストプラグイン API および Vulkan Compute エコシステム
- **Netflix (`VMAF`)** — 画質評価ツール
- **設計上の知見・参考リポジトリ**:
  - `kusuriya-labs/shelf`（GPU-MCU / ワークグループ制御の知見）
  - `jyohukuchan/rdna2-av1-gpu-encoding-postmortem`（GPU 同期・細粒度転送ボトルネック分析）
  - `7drien/av1forGPU` / `DeadFrostt/MetalAV1`（GPU ブロック解析・動き探索の参考）
