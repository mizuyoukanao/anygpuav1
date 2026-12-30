# AnyGPU Solo AV1 — OBS Studio / FFmpeg / AviUtl2 統合ガイド

純粋 Vulkan Compute 単体 AV1 エンコーダ (**Solo GPU AV1**) を、共通 C-ABI コアライブラリ ([src/solo_api.h](../src/solo_api.h), [src/solo_core.cpp](../src/solo_core.cpp)) 経由で **OBS Studio**・**FFmpeg**・**AviUtl2 (ExEdit2)** に直接統合しました。SVT-AV1 やハードウェア動画エンジン (NVENC/AMF/QSV/Vulkan Video) への依存はありません。

---

## 共通仕様・制約

- **対応解像度**: 幅 `64..1920` (64 の倍数)、高さ `8..1088`。v0.16.0 の v2 プリセットでは CLI・C ABI・FFmpeg・OBS・AviUtl2 のすべてで偶数高（例 `1600×900`、`320×180`）を使用できます。旧 v1 は高さが 8 の倍数に限られます。
- **色空間**: 8/10-bit BT.709 Limited Range (SDR)。4:2:0 は Main、4:2:2 は Professional、4:4:4 は High プロファイルです。
- **アセット配置**: 8-bit 4:2:0 では `solo_v2.spv` と `av1_tables_v2.bin`、ほかの形式では `solo_v2_ext.spv` と `av1_tables_v2_ext.bin` が必要です。`solo_v2_dp4a.spv` は任意で、同じ場所にあれば Vulkan 1.3 の整数内積が速い GPU で自動的に使います (出力は同一)。プラグイン/実行ファイルと同じフォルダに置くだけで自動検出されます (`SOLO_DIR` 環境変数での上書きも可)。
- **プリセット**:
  - `quality` (`8356593575`, Phase 11): 既定・推奨。動き場の伝搬・ブロックごとの補間フィルター切替・WHT によるイントラ判定。`11` / `phase11` / `hq` でも指定可。
  - `10` (`4061626279`, Phase 10): 前の主力。文脈を考慮する RD 量子化・階層的な QP 配分・前フレームからの CDF 引き継ぎ。
  - `9` (`1914142631`, Phase 9): 旧主力。
  - `8b` (`840400807`, Phase 8B): 旧主力（高画質＋軽量 ME）。
  - `balanced` (`303529895`, Phase 8A): 軽量・省電力。内蔵 GPU (iGPU) や旧世代 GPU で 720p60 0 遅延を最優先する場合に推奨。
  - `fast` (`35094439`, Phase 7B): 従来タイル構成の Jev v2。
  - `rule` (`491431`, Phase 5): ルールベース 8×8 分割 + 32×32 TX。

---

[Phase 11 の実験フラグ](solo.md)は任意で、既定の `SOLO_FLAGS_QUALITY = 8356593575` は変わりません。

OBS Studio 33 で AV2 と AAC を MKV にリアルタイム録画する場合は、[AV2 専用プラグインと record_av2.lua](solo-av2-integrations.md) を使用します。開始・停止・切り替えのホットキーを設定でき、MP4 を選ぶと停止時に自動で高速リマックスします。

## 1. OBS Studio プラグイン (`anygpuav1_solo`)

### インストール (Windows x64)
1. 配布 ZIP の `obs-studio/` 内にある以下 6 ファイルを OBS のプラグインフォルダに配置します:
   - `anygpuav1_solo.dll`
   - `solo_v2.spv`
   - `solo_v2_dp4a.spv`
   - `av1_tables_v2.bin`
   - `solo_v2_ext.spv`
   - `av1_tables_v2_ext.bin`
   - 配置例 (システム全体): `C:\Program Files\obs-studio\obs-plugins\64bit\`
   - 配置例 (ユーザーフォルダ): `%ProgramData%\obs-studio\plugins\anygpuav1_solo\bin\64bit\`
2. OBS を起動し、**設定 → 出力 → 映像エンコーダ** から **`AnyGPU Solo AV1 (Vulkan Compute)`** を選択します。

### ビルド (Windows / Linux)
- Windows (MSVC x64 + Vulkan SDK):
  ```powershell
  pwsh -File tools/build_obs_solo.ps1 -BuildTest
  ```
- Linux (g++ + `libobs-dev` + `libvulkan-dev`):
  ```bash
  bash tools/build_obs_solo.sh
  ```
  生成された `build/obs-solo/anygpuav1_solo.so` と `build/solo_v2.spv`・`build/solo_v2_dp4a.spv`・`build/av1_tables_v2.bin`・`build/solo_v2_ext.spv`・`build/av1_tables_v2_ext.bin` を `~/.config/obs-studio/plugins/anygpuav1_solo/bin/64bit/` へ配置してください。

### 主な設定項目
- **Vulkan GPU**: システム上の Vulkan GPU を自動列挙して選択。
- **Preset**: `Quality (Phase 11)` / `Phase 10` / `Phase 9` / `Phase 8B` / `Balanced (Phase 8A)` / `Fast (Phase 7B)` / `Legacy Rule v2`。
- **Rate Control**: `CBR` (ライブ配信中の動的ビットレート変更 `OBS_ENCODER_CAP_DYN_BITRATE` 対応) または `CQP` (固定 qindex)。
- **Keyframe Interval**: 秒指定 (既定 2 秒)。任意フレームレート (24/30/60/120 fps) に応じてビットレート予算を自動補正します。
- **Cold-Start Warmup Frames**: 既定 8。配信開始直後のシェーダ/クロック初動遅延スパイクを抑制します。
- **入力形式**: `I420` / `NV12` / `P010` / `I422` / `I444` に対応 (OBS 側で自動的に BT.709 Limited へ変換)。

---

## 2. FFmpeg ネイティブエンコーダ (`anygpu_solo_av1`)

`deps/FFmpeg` を一切汚さず、別コピーへパッチ適用してネイティブエンコーダ `anygpu_solo_av1` を組み込みます。

### ビルド (Windows / Linux)
- Windows (MSYS2 + MSVC x64 + Vulkan SDK):
  ```powershell
  pwsh -File tools/build_ffmpeg_solo.ps1 -Configure
  ```
  成果物: `build/ffmpeg-solo/ffmpeg.exe`, `build/ffmpeg-solo/ffprobe.exe`
- Linux:
  ```bash
  bash tools/build_ffmpeg_solo.sh /path/to/ffmpeg-source
  ```

`yuv420p`、`nv12`、`yuv420p10le`、`p010le`、`yuv422p`、`yuv422p10le`、`yuv444p`、`yuv444p10le` に対応します。MP4 / MKV の av1C は出力形式に合わせたシーケンスヘッダーから生成します。

### 使用例
```bash
# 10-bit 4:2:2
ffmpeg -i input.mov -pix_fmt yuv422p10le -c:v anygpu_solo_av1 -b:v 8M -an out422.mp4

# MP4 (+faststart, av1C extradata 自動生成)
ffmpeg -i input.mp4 -c:v anygpu_solo_av1 -b:v 8M -g 120 -preset quality -c:a aac -b:a 192k -movflags +faststart out.mp4

# MKV (NV12 入力 + GPU 1 + Balanced プリセット)
ffmpeg -i input.mkv -vf format=nv12 -c:v anygpu_solo_av1 -gpu 1 -preset balanced -b:v 6M out.mkv

# 固定量子化 (CQP モード)
ffmpeg -i input.y4m -c:v anygpu_solo_av1 -b:v 0 -qindex 130 out.ivf
```

### 専用オプション (`ffmpeg -h encoder=anygpu_solo_av1`)
| オプション | 既定値 | 説明 |
|---|---:|---|
| `-gpu` | `0` | Vulkan GPU インデックス |
| `-preset` | `quality` | `quality` / `9` / `8b` / `balanced` / `fast` / `rule` |
| `-qindex` | `0` | 固定量子化値 (`1..255`, `-b:v 0` 時に有効) |
| `-warmup` | `0` | 初期ウォームアップ枚数 |
| `-queue` | `auto` | Vulkan キュー優先 (`auto` / `compute` / `graphics`) |
| `-solo_flags` | `-1` | 高度な手動フラグマスク (`-1` で preset 使用) |
| `-asset_dir` | 自動 | SPIR-V とテーブルの配置ディレクトリ |

---

## 3. AviUtl2 (ExEdit2) 出力プラグイン (`anygpuav1_solo.auo2`)

公式 `output2.h` ABI に準拠した Windows x64 出力プラグインです。

### インストール
1. AviUtl2 のプラグインフォルダ (例: `Plugins/`) に以下を配置します:
   - `anygpuav1_solo.auo2`
   - `solo_v2.spv`
   - `solo_v2_dp4a.spv`
   - `av1_tables_v2.bin`
   - `solo_v2_ext.spv`
   - `av1_tables_v2_ext.bin`
   - `ffmpeg.exe` (MP4 / MKV + AAC 音声出力用。PATH 上にある `ffmpeg.exe` でも可。`.ivf` 単独出力時は不要)
2. AviUtl2 の **ファイル → プラグイン出力 → `AnyGPU Solo AV1 (Vulkan Compute)`** を選択します。

### 機能
- **ネイティブ設定ダイアログ**: GPU 選択・プリセット・CBR/CQP・映像ビットレート・qindex・GOP・AAC 音声ビットレート・Warmup を GUI で設定でき、同フォルダの `anygpuav1_solo.ini` に自動保存されます。
- **Pixel Format** で 4:2:0 / 4:2:2 / 4:4:4 の各 8/10-bit を選べます。追加の 5 形式は `PA64` (乗算済み 16-bit RGBA、黒背景) から変換します。既定の 8-bit 4:2:0 は `YUY2` を優先取得し、非対応時は `BI_RGB` (24-bit DIB) へ自動フォールバックします。
- **コンテナ出力**:
  - `.ivf`: 外部依存ゼロで直接書き出し。
  - `.mp4` / `.mkv`: GPU でエンコードした AV1 ストリームと PCM16 音声を `ffmpeg.exe` で高速マルチプレックス (MP4 は `+faststart` 付与、音声 AAC エンコード)。

### ビルド (Windows x64)
```powershell
pwsh -File tools/build_aviutl2_solo.ps1 -BuildTest
```

---

## 4. 共通 C-ABI コアライブラリ (`src/solo_api.h`)

独自アプリ・配信ツール・録画エンジンから直接呼び出す場合は `src/solo_api.h` と `build/solo_core.lib` (Linux: `build/libsolo_core.a`) をリンクしてください。

```powershell
pwsh -File tools/build_solo_core.ps1 -BuildTest
```

`solo_config_default` で初期化し、`SoloConfig.bit_depth` に 8 / 10、`chroma_format` に 420 / 422 / 444 を指定します。各フィールドの 0 はそれぞれ 8、420 です。`solo_encode_planar` は Y/U/V 各面とバイト単位のストライドを受け取ります。10-bit は 16-bit LE の下位 10 ビットです。`solo_encode_p010` は上位 10 ビットの Y 面と UV 交互の面を受け取ります。従来の I420 / NV12 関数は 8-bit 4:2:0 専用です。

主要 API: `solo_list_devices`, `solo_config_default`, `solo_create`, `solo_get_sequence_header`, `solo_set_bitrate`, `solo_encode_i420`, `solo_encode_nv12`, `solo_encode_yuy2`, `solo_encode_bgr24`, `solo_destroy`。
