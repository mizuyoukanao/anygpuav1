# Solo 実験版 — Vulkan Compute だけで AV1 を生成

## Phase 13（AV1、明示指定）

`SOLO_FLAGS_PHASE13` は **`105561472860071`**（Phase 11 + bit 45 COOP4 + bit 46）。
CLI は `$env:SOLO_FLAGS='105561472860071'`、C API は `solo_preset_flags("phase13")`、
FFmpeg は `-preset phase13` で選択する。既定の `quality` および `phase11` は引き続き `8356593575`。
対応する CLI またはコアと、同じ版の SPIR-V・テーブルを組み合わせる。

- 高さ 720 超では 16×16 の整数・小数探索の対象を増やす。レート指定時は 1/4 縮小画像の動き補償誤差と
  空間偏差から平坦で予測しにくいフレームを識別し、その場合は従来の市松探索を維持する。
  8-bit 4:2:0 は平均偏差 2 未満が対象。拡張形式は 4 未満を対象とし、該当時は補間を REGULAR に絞る。
  固定 Q ではこの判定を省く。720 以下の探索量とフィルター選択は Phase 11 と同じ。
- 拡張形式では高さ 720 超の輝度イントラに 4×4 WHT、4～16 角の色差イントラに DC、SMOOTH、Paeth、
  SMOOTH_V、SMOOTH_H を使う。4:2:2 の長方形と 32 角の色差は DC を維持する。
  10-bit の輝度は量子化幅で正規化した AC 係数のレート重みを調整する。先読み・並べ替えは追加しない。
- 1080p の開発 7 本では Phase 11 比の平均 BD-rate が VMAF −0.76%、PSNR-Y −1.07%、SSIM −1.01%。
  grain は全 4 点で同一出力。10-bit 4:2:0 は同じ原画で 8-bit 以上の PSNR-Y が 12 点中 10 点、
  VMAF は 3 点、SSIM は 1 点。8-bit の両 GPU の速度目標も未達のため、既定の変更は見送った。
- 未見 2 本の平均 BD-rate は VMAF −2.88%、PSNR-Y −6.79%、SSIM −6.22%。再測定には `tools/solo_phase13.py` を使う。

## Phase 12 の入力形式

`SOLO_BIT_DEPTH` は 8 / 10、`SOLO_CHROMA` は 420 / 422 / 444。省略時は従来どおり 8-bit 4:2:0。色は BT.709 limited SDR。10-bit 入力でも HDR メタデータの生成やトーンマッピングは行わない。

| サンプリング | AV1 プロファイル | 8-bit | 10-bit | 色差面のサイズ |
|---|---|---|---|---|
| 4:2:0 | Main | I420 | I010、P010 | 幅と高さが半分 |
| 4:2:2 | Professional | I422 | I210 | 幅が半分 |
| 4:4:4 | High | I444 | I410 | 輝度面と同じ |

```powershell
$env:SOLO_BIT_DEPTH='10'
$env:SOLO_CHROMA='422'
$env:SOLO_FLAGS='8356593575'
$env:SOLO_KBPS='8000'
.\build\solo.exe input.i210 out.ivf 1920 1080 180 0 160 run 64 1 120 56
Remove-Item Env:SOLO_BIT_DEPTH, Env:SOLO_CHROMA, Env:SOLO_FLAGS, Env:SOLO_KBPS
```

- 平面入力は Y、U、V の順で行パディングなし。10-bit はリトルエンディアン 16-bit の下位 10 ビットを使う。`SOLO_P010=1` では 10-bit 4:2:0 の上位 10 ビットを使い、Y の後に UV 交互の面を読む。trace が 1 のとき `run.blocks` は常に同一深度・同一サンプリングの平面形式。
- 幅は 64～1920 の 64 の倍数。v0.16.0 の v2 プリセットは 8-bit 4:2:0 を含む全形式で高さ 8～1088 の偶数に対応する（例 `1600×900`）。8 の倍数以外では末尾の行を複製して符号化し、表示高を保持して CDEF を無効にする。v1 の高さは 8 の倍数。
- 8-bit 4:2:0 は従来の SPIR-V とテーブルを使用。ほかの形式には `solo_v2_ext.spv` と `av1_tables_v2_ext.bin` が必要。Vulkan 1.1 の単一ストレージバッファに作業用 328 MiB を確保し、さらに入力・転送用メモリを使う。フィルター付き単一参照の v2 設定を使い、既定は Phase 11。旧経路専用の手動フラグには対応しない。
- 拡張経路は動き探索の輝度を 8-bit に正規化し、予測・変換・再構成・ループフィルターは出力深度で処理する。輝度のイントラ判定は 7 モードの SAD、色差イントラは DC、CDEF は主方向のみ。4:2:2 は 4×8、8×16、16×32 の色差変換を使う。10-bit 量子化表と矩形スキャンは同梱済みの `tools/solo_tables.json` から生成する。
- `python tools/solo_phase12.py conformance` で両 GPU の復号一致を検証できる。画質・速度の比較条件と制約は Phase 12 測定結果（ローカルの `results/solo-phase12/report.md`） を参照。

## Phase 11 の推奨設定（画質・速度両立の主力）

主力フラグは **`SOLO_FLAGS=8356593575`**（Phase 10 の `4061626279` + bit 32）。既定の `SOLO_FLAGS_QUALITY` は変更していない。測定結果（ローカルの `results/solo-phase11/report.md`）、実験記録（ローカルの `results/solo-phase11/experiments.md`）

```powershell
$env:SOLO_FLAGS='8356593575'
$env:SOLO_KBPS='8000'
.\build\solo.exe input.yuv out.ivf 1920 1080 180 0 160 run 64 0 120 56
```

- **v0.16.0 の追加実験**は Phase 11 に必要なビットを OR して指定する。16×16 の精密動き探索（bit 6）、修正済みの複合予測（bit 23、8-bit 4:2:0 のみ）、知覚 AQ（bit 26）、補間フィルター切替のマージン縮小（bit 37）、デブロック強化（bit 39）、協調レンジ符号化で CDF 更新を 4 並列にする COOP4（`1ULL << 45`）。bit 6・37・39・45 を加えると `35879923449831`。
- **フラグは 64 ビット**: `SOLO_FLAGS` と C API の `flags` は `uint64_t`。シェーダには下位 32 ビットを `featureFlags`、上位を `featureFlags2` として渡す。既存の値の出力は変わらない。
- **変更点**: 16×16 の半分だけを全探索して残りへ動きベクトルを伝搬、ブロックごとの SHARP / REGULAR 補間の切替、WHT によるイントラモード選択、構文化とレンジ符号化の高速化。
- **高さ 720 以下**: 内蔵 GPU の 60 fps を優先し、補間の切替と WHT を省き、伝搬と探索を軽くし、キーフレームの容量を約 2.5 フレーム分に抑える。
- **画質（1080p60、4 点 BD-rate、VMAF / PSNR-Y / SSIM）**: Phase 10 比で captureB −21.18% / −19.72% / −24.59%、captureA −13.23% / −12.85% / −12.98%。8 Mbps の VMAF は 90.32 と 85.92。ノイズ主体の素材などでは PSNR-Y や SSIM が悪化する。
- **速度**: RTX 5070 Ti の 1080p8M で 720 / 699 fps、内蔵 Radeon の 720p5M で 99 / 103 fps。内蔵 GPU の 60 Hz 入力では 600 枚中 0～2 枚遅れるので、常に遅れ 0 が必要なら `balanced`（`303529895`）を使う。

`SOLO_DP4A` などの環境変数は次の節のとおりで、Phase 11 でも同じ。

## Phase 10 の設定（前世代）

Phase 10 のフラグは **`SOLO_FLAGS=4061626279`**（Phase 9 の `1914142631` + bit 31）。bit 31 はこの組合せでだけ使える。測定結果（ローカルの `results/solo-phase10/report.md`）、実験記録（ローカルの `results/solo-phase10/experiments.md`）

```powershell
$env:SOLO_FLAGS='4061626279'
$env:SOLO_KBPS='8000'
.\build\solo.exe input.yuv out.ivf 1920 1080 180 0 160 run 64 0 120 56
```

- **変更点**: 文脈を見積もる RD 量子化、階層的な QP 配分（高さ 720 以下では遅延を抑えるため緩い）、最も大きいタイルの CDF を次フレームへ引き継ぎ、タイルサイズ欄の短縮。
- **画質（1080p60、4 点 BD-rate、VMAF / PSNR-Y / SSIM）**: Phase 9 比で captureB −6.61% / −9.90% / −4.77%、captureA −4.21% / −4.75% / −1.27%。8 Mbps の VMAF は 88.59 と 81.66。
- **速度**: RTX 5070 Ti の 1080p8M で 707 / 671 fps、内蔵 Radeon の 720p5M で 96 / 97 fps。内蔵 GPU の 60 Hz 入力ではキーフレームが遅れるので、遅れ 0 が必要なら `balanced`（`303529895`）を使う。
- **`SOLO_DP4A=auto|0|1`**: Vulkan 1.3 の整数内積を使う `solo_v2_dp4a.spv` を選ぶ。auto は GPU が accelerated と報告したときだけ使う。出力は同一。
- **`SOLO_COOPMAT=auto|0|1`**: 協調行列は測定した範囲で scalar に勝てず、現在は使われない。1 を指定すると警告を出して続行する。
- **`SOLO_INFLIGHT=1|2`**: CLI が同時に投入するフレーム数（既定 2）。出力は同一。`SOLO_PROFILE` 指定時やトレース時は 1 になる。2 のとき CSV の `ms` は順番待ちを含む。

## Phase 9 の推奨設定（前世代）

Phase 9 のフラグは **`SOLO_FLAGS=1914142631`**（Phase 8B の `840400807` + bit 30 `1073741824`）。Phase 9 測定結果（ローカルの `results/solo-phase9/report.md`）

```powershell
$env:SOLO_FLAGS='1914142631'
$env:SOLO_KBPS='8000'
.\build\solo.exe input.yuv out.ivf 1920 1080 180 0 160 run 64 0 120 56
```

- **主な強化点**:
  1. 16×16 ME 早期終了の適正化（`cheap` 1/256・`certain` 2x）＋サブペル精度保持＋前フレーム左隣接 MV の 8 番目シード追加。
  2. GOLDEN 参照の時間外挿探索（`(0,0)` / `seed` / `lastMV * age / 4` の 63 スレッド並列評価）。
  3. 輝度 7 モード・色差 5 モードイントラ（`SMOOTH_V` / `SMOOTH_H` および AV1 仕様 `ADST_DCT` / `DCT_ADST`、適応 CDF 1020 ワード）。
  4. 32×32 末尾孤立係数トリミング（追加コストほぼゼロ）、8×8 分割精密探索の 32 画素化、高ビットレート先頭フレーム QP 適正化。
  5. Wave64 GPU（AMD Radeon）向けビット完全一致 CDEF 64 スレッド化（全フラグ共通）。
- **実測（1080p60・8 Mbps / 4 点 BD-rate）**: Phase 8B (`840400807`) 比で captureB **−4.31% VMAF（−6.65% PSNR-Y / −7.53% SSIM）**、captureA PSNR-Y −0.59% / SSIM −0.07%（VMAF +0.85%）。Phase 8A (`303529895`) 比では captureB **−13.07% VMAF**、captureA **−2.96% VMAF**。8 Mbps 実測は captureB VMAF **87.861**（SSIM **0.989674** で SVT-AV1 P11 RTC 0.98898 を上回る）、captureA VMAF **80.126**（SVT 78.553 を +1.57 上回る）。RTX 5070 Ti で **491.3 / 516.2 fps**、60 Hz パイプ **0/1,200 late**。
- **用途別の使い分け**: 単体 GPU 全般では **`1914142631`**（OBS / FFmpeg / AviUtl2 の `quality` 既定）を推奨。2-CU 級内蔵 GPU で 720p60 の厳密 0 late を優先する場合は `balanced`（**`303529895`**、91–104 fps）を選択可能。既存フラグはすべてビット完全一致を維持。

## Phase 8B の推奨設定（前世代）

新しい主力フラグは **`SOLO_FLAGS=840400807`**（Phase 8A の `303529895` + bit 29 `536870912`）。Phase 8B 測定結果（ローカルの `results/solo-phase8b/report.md`）

```powershell
$env:SOLO_FLAGS='840400807'
$env:SOLO_KBPS='8000'
.\build\solo.exe input.yuv out.ivf 1920 1080 180 0 160 run 64 0 120 56
```

- **主な強化点**: 全 256 画素（16×16 全行全列）整数＋1/4 画素 ME、QP 連動 MV コスト＋キーフレーム QP 下限解消、高周波デッドゾーン／係数上限緩和、P 内イントラ判定適正化、色差 3 モードイントラ（`UV_DC / UV_SMOOTH / UV_PAETH`＋AV1 仕様 `ADST_ADST`）。
- **実測（1080p60・8 Mbps）**: Phase 8A (`303529895`) 比の 4 点 BD-rate は captureB **−8.69% VMAF（−12.60% PSNR-Y）**、captureA **−3.88% VMAF（−5.21% PSNR-Y）**。8 Mbps 実測は captureB VMAF **87.465**（SSIM 0.98896）、captureA VMAF **80.178**（SVT-AV1 P11 RTC 78.553 を +1.63 上回る）。RTX 5070 Ti で **504.8 / 526.9 fps**、60 Hz パイプ 0/1,200 late。
- **用途別の使い分け**: 単体 GPU 全般では **`840400807`** を推奨。2-CU 級内蔵 GPU で 720p60 の厳密 0 late 余裕を優先する場合は **`303529895`**（91–104 fps）を選択可能。既存フラグはすべてビット完全一致を維持。

## Phase 8A の追加設定

既存フラグの出力は Phase 7B と同じ IVF（バイト一致）。高速化は自動で有効になる。測定結果（ローカルの `results/solo-phase8a/report.md`）

- **range の並列化**: 対応する単体 GPU（subgroup 16～64 幅、Jev v2、range 1 レーン）では range を取出し・CDF 更新 2 本・算術符号の 4 段に分けて流す。出力は 1 レーン版とバイト一致。内蔵 GPU では遅くなるので既定で無効。`SOLO_RANGE_COOP=0|1` で強制できる。非対応の構成で 1 を指定すると 1 レーン版に戻る。
- **キュー**: 計算専用キューを優先する。`SOLO_QUEUE=auto|compute|graphics` で指定でき、選択結果は標準エラーに `queue_family=` と出る。
- **入力**: `SOLO_INPUT_MODE=auto|cached|wc|rebar`。auto はキャッシュ付きホストメモリで、内蔵 GPU は従来どおり直接参照する。wc と rebar は両 GPU とも遅かった。
- **ウォームアップ**: `SOLO_WARMUP=N`（0～1000）で、録画前にダミーフレームを N 枚空打ちする。出力 IVF は N によらず同一。`tools/pace_solo.py --warmup N` も同じ動作。
- **均等タイル（bit 28）**: `SOLO_FLAGS=303529895`（35094439 + 2^28）。Level 5.0 の範囲（列 8 以下、64 タイル以下）でタイルの大きさをそろえる。1080p は 6×10、720p は 5×12。4 点 VMAF BD-rate は 35094439 比で captureB −0.302%、captureA −0.240%。RTX の 1080p では 35094439 より 3～9% 遅い。

## Phase 7B の推奨設定

Jev v2 の主力は `SOLO_FLAGS=35094439`。Rule 491431 と同じ縮小変換セットを使い、精密探索、32×32 結合、8×8 分割を学習モデルで判定する。実写 2 本、1080p60、各 180 枚、4・6・8・12 Mbps で測った Rule 比の VMAF BD-rate は captureB で −0.293%、captureA で −0.153%。差は小さく、別素材での優位は未確認。AQ、Compound、変換予測は個別試験用に残した。[設定一覧と学習手順](solo-v2-jev.md) を参照。フラグ省略時は従来どおり 0。

```powershell
$env:SOLO_FLAGS='35094439'
$env:SOLO_KBPS='8000'
.\build\solo.exe input.yuv out.ivf 1920 1080 180 0 160 run 64 0 120 56
```

映像符号化は GPU 上で完結する。ホストが行うのはファイルまたはパイプ入出力、Vulkan の初期化とコマンド投入、完了待ち、IVF の付加、計時。FFmpeg や SVT をランタイムにロードしない。専用 AV1 エンコーダー、CUDA、Vulkan Video も使わない。既存の SVT Exact 経路とは独立した、非 Exact の実験版。OBS プラグインへの組み込みは未実施。

## Phase 6B の配布版

Windows x64 版は展開後にそのまま実行できる。Vulkan ドライバーと Visual C++ x64 ランタイムが必要。[Linux テストキット](solo-linux.md) は展開先で `bash tools/solo_linux_test.sh` を実行する。Linux 実機での検証は未実施。

推奨の比較基準は Rule 491431。整数 MLP の Shadow 1015719、Adaptive 1540007、Guarded 2588583 は明示選択する。[Jev の仕様](solo-v2-jev.md) に判定内容を記載した。フラグ未指定時は従来どおり 0。

CLI は `SOLO_DIR` が指定されていればその直下の build を使う。未指定なら現在のディレクトリの build を優先し、必要な SPIR-V と表が揃わなければ実行ファイルのある build を使う。入力・出力と CSV の相対パスは呼び出し元基準。実験の各フェーズへの results リンクは開発ツリー用。

## Phase 5 の使い方

Windows 配布版では次のビルドコマンドを省略する。

```powershell
pwsh -NoProfile -File tools/build_solo.ps1
$env:SOLO_FLAGS='491431'
$env:SOLO_KBPS='8000'
.\build\solo.exe input.yuv phase5.ivf 1920 1080 180 0 160 phase5 64 0 120 56
```

- 131072 は残差付き32×32を有効にする。98215 に加えると 229287。画面内に収まる領域で輝度32×32、色差16×16を使用する。キーフレームは低分散、P は同じ参照の近い動きで統合コストが低い場合に選ぶ。レート制御と 16384 を併用すると中高周波の閾値も変わる。
- 262144 は P の内部8×8分割を有効にする。98215 に加えると 360359。32×32領域ごとに最大1個の16×16を間接実行し、4個の8×8の推定コストが低い場合に採用する。両機能を使う設定は 491431。
- CSV の wide は統合選択数、coded32 は残差付き32×32の数。queued と executed は16×16候補の投入数と探索数、splits は採用数、split8_leaves は端数行を除く8×8の生成数。新しい選択処理はプロファイルの dct に含む。適応 CDF は901ワード。32×32変換は常に64スレッドを使う。
- 検証結果（ローカルの `results/solo-phase5/report.md`） と 実装の詳細（ローカルの `results/solo-phase5/design.md`）。

## Phase 4 の使い方

Windows x64 版を展開し、展開先で次の例を実行する。入力は 1920×1080、60 fps、BT.709 limited の 8 bit I420。機器番号は Vulkan の列挙順で、例の 0 は最初の GPU。入出力を両方 `-` にすると、1 枚の入力ごとに IVF パケットを返す。先読みとフレームの並べ替えはない。内蔵 GPU での 60 Hz の締め切りは保証しない。

```powershell
$env:SOLO_FLAGS='98215'
$env:SOLO_KBPS='8000'
.\build\solo.exe input.yuv phase4.ivf 1920 1080 180 0 160 phase4 64 0 120 56
```

- **98215** は 16295 に 16384 と 65536 を加えた設定。色差を維持しながら輝度を調整する。比較用に 16295、8103、1447 と旧経路を引き続き選べる。
- **16384** は輝度のデブロック強度を従来の 1.5 倍にする。レート制御時には輝度の量子化閾値を走査順位 0～11、12～23、24 以降でそれぞれ 3、8、16/64 ステップ下げる。8192 も有効なら 16×16 ブロックの色差 AC 閾値の上乗せを 100/64 から 10/64 に抑え、P の qindex 補正を GOP 内の 16 の倍数で −6、その他の 4 の倍数で −4、それ以外で +2 とする。
- **65536** は GOLDEN 参照用に 3 MiB を追加する。2048 が必要。表示キーでは全スロットが暗黙更新され、GOP 内 16 枚ごとの P でスロット 0 と 1 を更新する。LAST を通常探索し、早期終了しなかった候補の一部で GOLDEN のゼロ MV と整数シードを同じ間引き格子で比較する。参照が異なるスキップブロックは統合しない。
- **32768** は実験用の SB 別 AQ。98215 に加えると **130983** になる。64×64 ごとに輝度 64 点から対数分散を求め、フレーム平均との差から qindex を 4 刻みで最大 ±8 調整する。固定 Q 指定時も基準値の周囲で変化する。64×64 全体がスキップなら前の値を引き継ぎ、タイルの先頭で基準値に戻す。CDF の初期化とループフィルターはフレームの基準値を使う。比較試験で VMAF が下がったため 98215 には含めていない。
- Phase 4 時点の適応 CDF は 699 ワード。変換・探索・DLF は 64 スレッド、CDEF とレンジ符号化は 32 スレッド。内蔵 GPU ではホスト可視バッファから直接入力を読む。`SOLO_STAGE_INPUT=1` でコピー経由に戻せる。比較用の `SOLO_TX_GROUP=32` は変換のみを変更する。

## Phase 3 の使い方

画質調整を使うには `SOLO_FLAGS=16295` と `SOLO_KBPS=8000` を指定する。ビット 8192 は v2 のレート制御時だけ有効。先読み、フレームの並べ替え、参照フレームの追加は行わない。入力 1 枚ごとに 1 枚を出力する。60 Hz の締め切りを保証する設定ではない。

- キーフレームの qindex は従来と同じ基準値 −14 に上下限を適用する。GOP 内の P は 16 の倍数で −12、残りの 4 の倍数で −8、その他で +3。移動平均と予算差の補正を併用する。
- 動きベクトルの推定ビットに掛ける係数を AC 量子化幅の 1/9 から 1/15 に変更。16×16 輝度の末尾が走査順位 20 以上、直前の非ゼロから 6 以上離れた ±1 で閾値に近い場合に 1 個を落とす。逆変換と構文出力の両方に適用する。
- 通常サイズの色差 AC の閾値を量子化幅の 100/64 だけ上げ、輝度にビットを回す。両素材で色差 PSNR が低下する。色の細部や既存の画質を優先する場合は 8103 を使う。
- v2 はインター変換のサイズごとにパイプラインを分け、REGULAR の整列済み参照画素を変換前の共有メモリに置く。整数軸の積和は省略する。DLF は通常 64 ライン単位、CDEF は 8×8 単位で近傍画素を共有する。
- Phase 3 時点の適応 CDF は 694 ワード。レンジ符号化のワークグループは既定 32、比較時は `SOLO_RANGE_GROUP=64` も使用可能。`SOLO_LANES` は別の設定で、同時に担当するタイル数を表す。v2 のプロファイル CSV は `dlf_v,dlf_h,cdef` にフィルター内訳を記録する。これらは `reconstruct` に含まれる。

### 設定と入力

`SOLO_FLAGS=1447`（1024 + 423）で Solo v2 の基本設定を選択する。フィルターと追加の予測機能を有効にする場合は 7591、さらに REGULAR 補間を使う場合は 8103 を指定する。旧経路の設定は 423。入力、IVF、再構成 I420、CSV、パイプの形式は共通。v2 には `build/solo_v2.spv` と `build/av1_tables_v2.bin` が必要。

```powershell
$env:SOLO_FLAGS='16295'
$env:SOLO_KBPS='8000'
.\build\solo.exe input.yuv video-v2.ivf 1920 1080 180 0 160 timing-v2 64 0 120 56
```

- 64×64 SB を縦横それぞれ最大 8 分割し、余りを先頭から配分する。1080p は列幅 4/4/4/4/4/4/3/3、行高 3/2/2/2/2/2/2/2 で最大 12 SB。720p も 8 列 8 行。ヘッダーは Main プロファイル、レベル 5.0、メインティア。任意の固定 Q や高レートまでレベルのビットレート制約を保証するものではない。
- 16×16 の輝度、8×8 の色差に DCT を適用し、最下段が 8 画素なら各辺を半分にする。基本設定は I で DC 予測、P で LAST 参照を使う。1/4 解像度で ±48 画素相当の段階探索を行い、1/2 解像度で候補を比較する。低コストの一致は早期終了し、残りを整数、1/4 画素の順に絞り込む。残差がなく動きが同じ正方形を 32、64 画素に統合する。
- P のタイル内適応はビット 4、予測の REGULAR 補間はビット 512 で選ぶ。探索時の小数画素コストは bilinear。旧経路の探索切り替え、学習モデルや .route は v2 の検証対象外。既定は両社とも 1 グループ 1 タイルで、CDF が共有メモリの上限から 2048 バイトを引いた領域に収まる場合はレーン単位で共有メモリに配置する。超える場合はデバイスバッファに置く。
- 2048 で垂直・水平のデブロックと CDEF を有効にし、処理後の画像を参照とトレースに使う。CDEF は全フレームで強度インデックスが 1 種類。主方向だけを使用し、色差は高い qindex で有効になる。残差のない 8×8 は CDEF の対象外。
- 4096 で輝度の DC、垂直、水平、SMOOTH、PAETH を比較する。色差は DC。P では入力の境界で Intra のコストを見積もり、選択したブロックのみ Inter 再構成後に対角線順で間接実行する。適応が有効なら GOP の最初の P で CDF を初期化し、次の P から前フレームの中央番号のタイルの CDF を適応回数をリセットして引き継ぐ。
- `scan-limit` は各変換の全係数に対する 64 分率。固定 Q で 64 を指定すると16×16以下は全域、32×32は先頭1023位置を使用できる。レート制御時は当該 P フレームの SAD、移動平均、目標との差の累積を使う。高周波側の孤立した係数に大きめの閾値を使い、輝度 16×16 はキーで最大 256 − floor(3 × qindex / 4)、P で最大 128 係数を残す。先読みなし。瞬間レートの保証はない。
- `SOLO_PROFILE` の列名は旧版と共通。v2 の setup はアップロードと縮小、search は粗探索、refine は候補比較と整数・小数探索、fraction はフレーム内レート制御、dct は変換・量子化と再構成、reconstruct は統合と MV スタックに加えて有効なループフィルターも含む。通常実行ではレンジ符号化と垂直デブロックを並行実行できる。syntax 以降は記号生成、レンジ符号化、ヘッダー、パック。queued、executed、votes は旧経路と Phase 5 の探索統計。fractional は小数 MV の基本ブロック数。
- v2 の GPU バッファは作業用 128 MiB（GOLDEN 有効時は 131 MiB）、表と入力用 4 MiB、ホスト可視 10 MiB。旧版は作業用 96 MiB。1 フレーム 1 submit で、キーでは対角線間に同期を入れる。ハードウェアデコーダーや配信サービスの検証は別途必要。

## 旧経路をすぐに試す

Windows x64 版を展開し、展開先をカレントディレクトリにする。Vulkan 1.1 ドライバーと Visual C++ x64 ランタイムが必要。自前の BT.709 limited、8 bit I420、60 fps の入力を指定する。例は 1080p 180 枚。機器番号は Vulkan の列挙順。標準エラーに実際の機器名が出る。出力と CSV は既存ファイルを上書きするため、新しい名前を使う。

```powershell
$env:SOLO_FLAGS='423'
$env:SOLO_KBPS='12000'
.\build\solo.exe input.yuv video.ivf 1920 1080 180 0 160 timing 64 0 120 56
ffmpeg -v error -xerror -c:v libdav1d -i video.ivf -f null -
ffmpeg -v error -i video.ivf -c:v copy -movflags +faststart -n video.mp4
```

変換元が通常の動画なら、例えば次のように入力を用意できる。FFmpeg は素材変換、再生用のコンテナ変換、外部評価のために使う。

```powershell
ffmpeg -i source.mp4 -an -vf "fps=60,scale=1920:1080:flags=lanczos:out_range=tv:out_color_matrix=bt709,format=yuv420p" -frames:v 180 -f rawvideo -n input.yuv
```

引数の順序は `input.yuv output.ivf width height frames device qindex trace-prefix [scan-limit [trace [gop [deadzone64]]]]`。入力または出力に `-` を指定すると stdin / stdout でバイナリ転送する。出力パイプには初期化後すぐに IVF ヘッダーを出し、1 枚ごとにフラッシュする。フレーム数をあらかじめ指定し、出力を読み取ること。バイナリを文字列化するシェルのパイプは使わない。`tools/pace_solo.py` は Python subprocess の使用例。

- 幅は 64 の倍数で最大 1920、高さは 8～1088 の偶数（v1 は 8 の倍数）。検証の中心は 1280×720 と 1920×1080。60 fps 固定。フレーム数は 1～1000000。
- qindex は 1～255。大きいほど粗い。scan-limit は輝度 8×8 の走査順で残す係数数、1～64、既定 64。trace は 0 が既定、1 で確認用の再構成 I420 も prefix.blocks に保存する。GOP は既定 120、1 で全キーフレーム。deadzone64 は小さい係数の切り捨て閾値で量子化幅の 1/64 単位、32～128、既定 48。レート制御時の qindex は初期値とキーフレームの上限になる。
- `SOLO_PROFILE=1` で追加の Vulkan タイムスタンプとホストの時間内訳を CSV に記録。`SOLO_LANES` は 1～64 で同一グループの並行タイル数を上書き。旧経路の既定は AMD 16、その他 1。`SOLO_UNCACHED=1` はホストキャッシュ優先を解除する診断用。すべて未設定で使うのが通常の動作。
- 旧経路は 96 MiB と 4 MiB の device-local バッファと 10 MiB の coherent ホストバッファが必要。タイルや記号列の容量不足、2 MiB 以上のフレーム、GPU 異常などは停止して非ゼロ終了する。失敗時の途中までの出力は破棄する。CPU フォールバックはない。

## 旧経路の配信用設定

`SOLO_KBPS` は映像ペイロードの平均目標 kbps。0 または未設定なら固定 Q、上限は 100000。目標と実際のバイト数の差と累積差から、GPU が後続フレームの Q を調節する。量子化の上限でも出力が多い場合は閾値も調節する。瞬間レート制限や VBV 保証はなく、特にキーフレームとカットで超過する。音声・容器・ネットワークの分を別に確保する。

`SOLO_FLAGS` は次の値の和。既定 0 で前版の動作。現段階では 423 を推奨する。439 は AI を使う試験例。探索省略による画質低下を避ける場合は 423（全件探索）、モデルを記録だけにする場合は 431 を使用する。処理時間が長ければ 183（整数探索まで）も試す。8 Mbps では動きの激しい映像で画質が大きく落ちる。951 は補間フィルターの比較用。PowerShell で元に戻すには `$env:SOLO_FLAGS='0'` と `$env:SOLO_KBPS='0'` を指定する。

| 値 | 動作 |
|---:|---|
| 1 | 粗探索 ±12、4 画素刻み、選ばれたタイルで追加探索 |
| 2 | P のゼロ残差を 16・32・64 角のスキップブロックに統合 |
| 4 | P のタイル内で CDF を AV1 の規則どおりに適応更新。フレーム間の持ち越しなし |
| 8 | 小型モデルの投票のみ記録。1 と併用し、16 は付けない |
| 16 | 学習済み線形モデルで追加探索を選択。1 と併用。64 より優先 |
| 32 | GPU が書いた仕事リストと件数を vkCmdDispatchIndirect で参照 |
| 64 | 追加探索を SAD と候補差の固定閾値で選択。1 と併用 |
| 128 | 追加探索を 7×7 の 1 画素刻みに変更。色差の半画素補間を有効化 |
| 256 | さらに 7×7 の 1/4 画素探索。1 と 128 が必要 |
| 512 | AV1 の REGULAR 補間。幅 4 の色差用カーネルと大ブロック用カーネルを分ける |

GPU は原画像と直前の再構成画像で特徴を算出する。モデルは PyTorch で学習した 5 入力の整数スコア。粗探索の最小 SAD、次点との差、ゼロ位置 SAD、ゼロ位置の最良フラグ、探索端フラグを使う。差が小さいとき、誤差が大きいとき、監視用の 1/64 は追加探索を行う。実機上の処理件数は CSV の queued / executed、AI の票数は votes、統合ブロック数は skip16 / skip32 / skip64、適応 CDF のタイル数は cdf、非整数ベクトルのタイル数は fractional。trace 1 とモデルを併用すると検算用の .route も出力する。

## 開発ビルドと再試験

作業ルートで Vulkan SDK、Python 3、x64 MSVC の開発用 PowerShell を使用。表データは参照元の以下の版に固定し、LF 正規化後の SHA-256 を確認する。既存の checkout がある場合は別ディレクトリへ上書きしない。

```powershell
git clone --no-checkout https://github.com/maddog107/av1gpu.git deps/av1gpu
git -C deps/av1gpu checkout --detach a35d0d135228bc6bbfaf1135b0907fe8d87260df
# v2 の整数変換生成用。既存の deps/svt がある場合は変更しない。
git clone --no-checkout https://gitlab.com/AOMediaCodec/SVT-AV1.git deps/svt
git -C deps/svt checkout --detach e3d63405f9ba8219913a7276c2c47d10e5d022fe
pwsh -NoProfile -File tools/build_solo.ps1
python tools/check_solo_edges.py --devices 0 1 --flags 1447
python tools/check_solo_edges.py --devices 0 1 --flags 7591
python tools/check_solo_edges.py --devices 0 1 --flags 8103
python tools/check_solo_edges.py --devices 0 1 --flags 16295
python tools/check_solo_edges.py --devices 0 1 --flags 16295 --kbps 8000
python tools/check_solo.py --clip captureB --height 1080 --frames 180 --devices 0 1 --q 160 --zone 56 --flags 16295 --kbps 8000 --repeats 5
python tools/pace_solo.py --clip captureB --height 1080 --device 1 --frames 600 --q 160 --zone 56 --flags 16295 --kbps 8000
python tools/check_solo.py --clip captureB --height 1080 --frames 180 --devices 0 1 --q 160 --zone 56 --flags 1447 --kbps 8000
python tools/check_solo.py --clip captureB --height 1080 --frames 180 --devices 0 1 --q 160 --zone 56 --flags 423 --kbps 8000
python tools/pace_solo.py --clip captureB --height 1080 --device 1 --frames 600 --q 160 --zone 56 --flags 423 --kbps 12000
python tools/solo_policy.py --device 0 --frames 60
```

同梱の models/solo-route-v1.json はビルド時に形式とハッシュを確認し SPIR-V に埋め込む。再学習は PyTorch 2.2.2 CPU 環境で `python tools/train_solo.py` を実行し再ビルドする。推論用 PC に Python は不要。検証スクリプトでは NumPy も使う。長時間試験は pace_solo.py に --frames 36000 を指定。素材を 600 枚単位でループし、全編の復号検証と先頭 600 枚の画質評価を行う。

`--batch` は同じ GPU・フラグでクリップごとに独立して符号化する。v0.16.0 では解像度変更後の最下段 8 行で前のクリップの動きベクトルを参照する問題を修正した。`tools/solo_common.py` は画質比較時に生 YUV 参照映像を BT.709 limited と明示し、意図しない RGB 経由の変換を防ぐ。

検証にはローカルの実写 600 枚とメタデータ、libdav1d、libaom-av1、libvmaf 付き FFmpeg、ffprobe、検証レイヤーを使う。各試験は results 直下の新規フォルダーに保存する。上流 A のビルド後、`python tools/compare_solo.py results/solo-xxxxxxxxxx` で実測した出力レートに近づけて比較できる。比較は CPU CLI の起動込み時間。GPU の total_fps は GPU 初期化からファイルのフラッシュまででプロセスの起動・破棄は含まない。厳密な同一条件の速度合格判定には使わない。

## 旧経路の GPU 上の処理

I は DC 予測。P は LAST 参照でタイル先頭の NEWMV と後続の NEARESTMV を使う。Y は 8×8 DCT、UV は 4×4 DC 残差。キーは対角線順、P は行並列で再構成し、参照面を交互に使う。符号化記号を GPU 内で区間列にし、適応モードではタイルごとに構文順に確率更新してレンジ符号化する。GPU が OBU とタイル連結まで担当する。1 枚 1 submit、最大 10 dispatch、先読みなし。工程と補間フィルターの特殊化定数を設定して初期化時に 10 本のパイプラインを作る。DCT は偶奇対称性を利用し、非ゼロ係数の最終位置をワークグループ内で集約する。

残差を持つ大ブロックの変換、色差 AC、複数参照、ループフィルター、配信用 VBV は未実装。64×64 タイル（1080p で 510）と level index 31 のため一般のハードウェア復号器や配信サービスでの互換性は未保証。CPU 版と同じ画質・圧縮効率は未達。

表とレンジ符号化の出典・ライセンスは [solo-notices.md](solo-notices.md) を参照。SVT の構文、係数、補間、逆変換も照合した。参照した外部エンコーダー本体は実行時に使用しない。
