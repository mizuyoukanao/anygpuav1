# Solo Linux x86-64 テストキット

Linux で C++ ホストをビルドし、Vulkan Compute で 8 bit I420 を AV1/IVF に変換する。ZIP に SPIR-V、表、シェーダーの再生成に必要なデータを収録。外部リポジトリ、学習環境、動画のダウンロードは不要。Linux 実機での動作と各 GPU の性能は未確認。

## 準備

Bash、C++17 対応の GCC または Clang、Vulkan 開発ファイルと GPU に合う Vulkan 1.1 以上のドライバーが必要。テストには Python 3.9 以上、NumPy、FFmpeg 5.1 以上（libdav1d と libaom-av1 の両デコーダー）、ffprobe を使う。標準試験には vulkaninfo と Khronos validation layer も必要。Debian / Ubuntu の例を示す。

```bash
sudo apt install g++ libvulkan-dev vulkan-tools vulkan-validationlayers python3 python3-numpy ffmpeg pciutils
vulkaninfo --summary
```

書き込み可能な場所に ZIP を展開し、展開先のルートで実行する。初回はパイプライン生成に時間がかかる。合成入力や再構成のため、標準 120 枚で数 GB の空きを推奨。

```bash
bash tools/solo_linux_test.sh --device 0
```

GPU 番号は Vulkan の列挙順。ログの device 名と照合する。検証レイヤーを用意できない場合は `--skip-validation` を指定する。復号照合と境界試験は引き続き実施する。次の例では合成試験に手元の素材を追加する。

```bash
bash tools/solo_linux_test.sh --device 1 --yuv /path/clip.yuv --width 1920 --height 1080 --frames 180
```

入力はヘッダーなしの I420、60 fps、BT.709 limited。幅は 64 の倍数で最大 1920、高さは 8 の倍数で最大 1088。`--frames` は 2～600。追加素材は先頭から指定枚数までの完全なフレームを使い、元ファイルは保持する。

## 出力と判定

- `results/linux-test-日時/` に summary.md、summary.json、environment.log、run.log と各走行の CSV、復号ハッシュを保存する。一時映像とトレースは終了時に削除する。
- 423、1447、98215、491431、2588583、35094439 の境界 10 ケースずつと、後者 3 設定の 8000 kbps で計 90 ケース。合成 720p60 と 1080p60 は 6 設定とも 8000 kbps、qindex 160、GOP 120、zone 56。ファイル・パイプの IVF も比較する。
- fps、p50、p99 はウォームアップ後の単一走行。GPU 段階別時間は独立走行。60 Hz の Late は予定時刻からパケット受信までが 16.67 ms を超えた枚数。PASS は整合性確認の成功を表し、60 fps の保証はない。
- libvmaf がない場合は VMAF、PSNR-Y、SSIM が N/A となる。VmRSS / VmHWM はプロセスのバイト数。取得可能な DRM VRAM はカード全体の使用量で、他プロセス分も含む。

## ビルドと単独実行

```bash
bash tools/build_solo.sh
SOLO_FLAGS=491431 SOLO_KBPS=8000 ./build/solo input.yuv out.ivf 1920 1080 180 0 160 stats 64 0 120 56
# シェーダーを編集した場合。glslc と spirv-val が必要
CXX=clang++ bash tools/build_solo.sh --rebuild-shaders
```

通常ビルドは同梱の SPIR-V とバイナリ表を再利用する。いずれかが欠けると両世代を再生成する。キットは tools 内の表と変換スケジュールを使用する。完全な開発ツリーは固定版 av1gpu と SVT のソースから抽出する。[ライセンスと出典](solo-notices.md) を参照。再学習用の実写素材や教師データは含まない。

## 問題が起きたとき

- `adapter` や Vulkan 初期化エラーはドライバー、ICD、デバイス番号、コンテナーの GPU アクセスを確認する。ソフトウェア Vulkan が選ばれていないか確認する。
- `insufficient device buffer range` は GOLDEN 使用時に 131 MiB のストレージバッファ範囲を確保できない場合に出る。`timestamps unsupported` は選択した計算キューで時刻を取得できない場合に出る。いずれも完全な試験を実施できない。
- `cannot read` は [Solo の実行手順](solo.md) に従い、必要なら `SOLO_DIR` に build を含む展開先を指定する。テスト一括実行では他のビルドとの混在を防ぐため、外部の SOLO_ 環境変数を解除する。
- デコーダー不足は `ffmpeg -hide_banner -decoders`、画質測定機能は `ffmpeg -hide_banner -filters` で確認する。
