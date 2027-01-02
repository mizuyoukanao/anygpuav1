# Solo GPU AV2 — Vulkan Compute で AV2 を符号化・復号（Phase AV2-6）

AV2 v1.0 の Section 5 OBU を Vulkan 1.1 の計算シェーダで生成する単体エンコーダ。8 bit 4:2:0、Main プロファイルの I・P フレームに対応する。CPU が I420 の入出力と 1 フレームにつき 1 回の投入を担当し、符号化の判断、再構成、フィルタ、エントロピー符号化、OBU の組立てはすべて GPU で行う。AV1 版とはファイルもバイナリも分かれている。

[再生とプラグインの使い方](solo-av2-integrations.md)・[第三者表示](solo-av2-notices.md)

## ビルド

Vulkan SDK（glslc、spirv-val、ヘッダ、ローダ）と Python 3.9 以上を使用する。GPU はワークグループあたり 32 KiB 以上の共有メモリと 160 レーンが必要。作業用バッファの上限も起動時に確認する。

```powershell
.\tools\build_solo_av2.ps1                 # Windows、MSVC /W4 /WX
.\tools\build_solo_av2.ps1 --snapshot-only # 同梱の表から生成
```

```bash
bash tools/build_solo_av2.sh               # Linux、g++ -Wall -Wextra -Werror
```

どちらも build/ に solo_av2（Windows では .exe）、solo_av2.spv、solo_av2_dec.spv、av2_tables.bin を生成する。表の生成スクリプトは deps/dav2d があれば既定 CDF や変換係数を抽出し、tools/solo_av2_tables.json と tools/solo_av2_butterflies.glsl を更新する。deps/ がない場合と `--snapshot-only` 指定時は同梱の 2 ファイルを使う。どちらの方法でも生成結果は同じになる。

## 使い方

```powershell
.\build\solo_av2.exe input.yuv out.obu 1920 1080 180 --kbps 8000
.\build\solo_av2.exe input.yuv out.obu 1920 1080 180 --q 126
.\build\solo_av2.exe input.yuv out.obu 1280 720 120 --fps 30 --kbps 5000 --gpu 1 --tools 197 --tiles 16x8 --key-budget-pct 50 --low-latency
```

既定の `--tools 191` は画質優先。速度を優先する場合は `--tools 199`、内蔵 GPU で CDEF も省く場合は `--tools 197` を指定する。速度優先の 2 設定は P 内イントラ、第 2 参照、RD 量子化も省く。RTX で画質機能と速度を両立する場合は `--tools 191 --tiles 16x8` も選べる。デバイス番号だけを変更した場合は同じ符号化設定が使われる。

入力と出力は `-` でパイプになる。幅と高さは 16～8192 の偶数。検証した範囲は測定結果を参照。

| 指定 | 意味（既定） |
|---|---|
| `--kbps N`、`SOLO_AV2_KBPS` | 目標ビットレート（kbps） |
| `--key-budget-pct N` | 定期キーでレート制御に渡す予算の割合（1～100%、既定 100）。GOP の残りのフレームに差額を配分する。固定 Q と GOP 1 では無効 |
| `--q N` | 固定の基準 Q 1～255（110）。24 増えると量子化幅が 2 倍になる |
| `--fps N` | レート制御に使うフレームレート（60） |
| `--gop N` | キーフレームの最大間隔（120） |
| `--tiles CxR`、`SOLO_AV2_TILES` | 16 列、8 行までの 2 の累乗。省略時は解像度と設定から決める |
| `--tools N` | 下表の機能ビットの和（191） |
| `--gpu N` | Vulkan のデバイス番号（0） |
| `--recon FILE` | GPU の再構成画像を I420 で書き出す |
| `--trace FILE` | フレームごとの種別、Q、バイト数、時間 |
| `--low-latency` | 1 枚ずつ投入してすぐに出力する。既定は 2 枚まで並行投入 |
| `--scalar-range` | 1 レーンで MSAC を実行する比較用経路 |
| `--cache FILE` | Vulkan のパイプラインキャッシュ。自分で生成したローカルファイルを使い、同時書き込みを避ける |
| `--profile` | 段ごとの GPU 時間。測定のため段間の並行実行を止める |
| `--validate` | Khronos 検証レイヤを有効にし、警告かエラーがあれば終了コード 3 |

| 値 | 機能 |
|---:|---|
| 1 | デブロック |
| 2 | CDEF |
| 4 | 場面転換時にキーフレームへ切替 |
| 8 | P フレームで 16×16 のイントラを比較 |
| 16 | 16 フレームごとに更新する第 2 参照 |
| 32 | インター残差の RD 量子化と EOB 選択 |
| 64 | 高速探索。粗探索の間引き、原寸探索の縮小、上下左右の半画素探索、最大 16×16 の変換、端を除き 16×16 のキー、自動タイルの増加 |
| 128 | 前フレームのベクトルと市松模様の先行グループの探索結果を候補に追加 |
| 256 | 明示型 CfL。再構成した輝度と隣接画素から U・V を別々の係数で予測する |
| 512 | インター輝度の DCT と IDTX を比較する。非ゼロ係数の推定符号量で候補を制限する |
| 1024 | 色差の RDOQ の基本重みを 46 から 32 に下げる。32 と併用した場合のみ有効 |
| 2048 | GOLDEN の整数画素探索。16 と併用する |
| 4096 | LAST と GOLDEN の等重み複合予測。16 と併用する。2048 を省くと GOLDEN は同位置のみ |
| 8192 | 輝度を 8 帯域に分けて色差を補正する CCSO。U と V を個別に選択する |
| 16384 | 2048 または 4096 が有効な場合の参照選択に二乗誤差を使う |

AV2-6 の候補は `--tools 30911`。色差の改善は開発用 7 本と未見 2 本すべてで確認した。captureA の輝度と未見 2 本目の SSIM などには悪化が残り、既定は 191 のままとした。GOLDEN 探索のみを加える場合は 2239、複合予測のみなら 4287、両方なら 6335、CCSO のみなら 8383。3 機能の組み合わせが 14527、さらに二乗誤差を使うのが 30911。新しい構文の GPU 再生には AV2-6 のデコーダーと、同じビルドの表とシェーダーを使う。

AV2-5 の追加機能は実験用。従来の画質設定に CfL を加える場合は `--tools 447`、IDTX も加える場合は `--tools 959`、さらに色差の量子化を緩める場合は `--tools 1983` を使う。素材ごとに改善と悪化が分かれたため、CLI と C API の既定値は 191 を維持した。CfL と IDTX を含むストリームの GPU 再生には AV2-5 以降のデコーダーを使用する。シェーダーと表は同じビルドのものを組み合わせる。

## Vulkan 復号

`src/solo_av2_dec_api.h` の C API は 1 回の呼び出しで Section 5 形式の時間単位を 1 個受け取る。CPU は OBU と非圧縮ヘッダーを確認し、タイルのバイト範囲を求める。ヘッダーを除いた圧縮データと相対オフセットを転送し、1 フレーム分のコマンドをまとめて 1 回投入する。

1. タイルごとに 32 レーンで CDF と圧縮データの先頭最大 1,536 ワードを共有メモリへ読み、バイト順を整えて末尾をゼロで埋める。1 レーンが 15 bit の MSAC を逐次復号する。CDF は 16 bit の値を 2 個ずつ格納し、指定タイルの更新結果を次のフレームへ引き継ぐ。小さなタイルでは上端と現在のスーパーブロック行の予測情報も共有メモリに保持する。分割、モード、動きベクトル、非ゼロ係数を GPU メモリに書き出す。
2. ブロックごとに逆量子化と 4～32 点の逆 DCT またはインター輝度の逆 IDTX を実行する。インターは LAST、動き補償付きの GOLDEN、両者の等重み複合予測を利用できる。イントラは 7 モードと明示型 CfL を扱い、タイルごとに 16×16 単位の波面を進める。逆変換・補間・予測・デブロック・CDEF・CCSO は符号器と演算を共有する。
3. フィルター後の画像を GPU 参照スロットに残す。`SoloAV2Image` は次回の呼び出しまで有効な I420 の 3 平面とストライドを返す。出力引数を NULL にすると参照だけ更新する。これは表示を省いた計測やフレームを捨てる処理に使える。

同期 API は従来どおり `solo_av2_dec_frame` を使う。FFmpeg が利用する非同期 API では `solo_av2_dec_submit` で最大 2 枚を投入し、`solo_av2_dec_receive` で古い順に受け取る。投入時に 1 が返ったら、満杯またはシーケンス境界なので、1 枚受け取って同じパケットを再投入する。末尾では受け取りが 1 を返すまで排出する。どちらも成功時は 0、エラー時は −1。出力は次の投入前にコピーする。未回収の画像がある間は同期 API を混用しない。参照更新は単一の Vulkan キューで順序を守り、フレームごとにステージング、読み戻し先、フェンスを分ける。

対象は Solo の 8 bit 4:2:0、単層、閉じたキーで始まるストリーム。C API 単体は対応外の構文やデバイスエラーを返す。FFmpeg ラッパーは直前のキーからの圧縮パケットを保持し、失敗時に dav2d で再復号する。すでに出力した画像を捨ててから現在の時刻に追いつく。上限は 4,096 パケットまたは 128 MiB で、上限到達時にも CPU へ切り替える。以後その再生では CPU を使う。任意の外部ストリームの互換性は保証しない。

## 復号と検証

```powershell
.\build\solo_av2.exe input.yuv out.obu 1920 1080 60 --q 126 --recon recon.yuv
.\build\dav2d\tools\dav2d.exe --strict 1 -i out.obu -o dec.yuv
pwsh -File tools/build_solo_av2_core.ps1
.\build\test_solo_av2_dec.exe out.obu 0 gpu.yuv
Get-FileHash recon.yuv,dec.yuv,gpu.yuv
.\build\test_solo_av2_dec.exe out.obu 0 --discard
.\build\test_solo_av2_dec.exe out.obu 0 queued.yuv --async
python tools/solo_av2_phase4.py standalone edges tools
python tools/solo_av2_phase4.py quality speed pipe merge
```

GPU 復号の照合では `build/ffmpeg-solo` の `anygpu_solo_av2_dec` を使い、CPU 切替を禁止する。AV2-4 の比較には NumPy、libvmaf 付き FFmpeg、dav2d、captureA/B、GPU 2 台と AV2-2、AV2-3、AV1 Phase 11 の測定 JSON を使う。画質検証は AV2-3 と同じ 7 素材を使い、厳格復号画から求めた 4 点の曲線を比較する。速度と締切は他の計測と同時に実行しない。単体符号化では比較元のデータは不要。追加の未調整素材は `holdout --phase2 旧版2の実行ファイル --phase3 旧版3の実行ファイル`、復号順序の照合は `timeline --stream player.obu` で実行する。後者は AV2-3 の再生試験（ローカルの `results/solo-av2-phase3/experiments.md`） と同じ 600 枚を使う。両バージョンを交互に測る場合は `speed` の後に `paired --phase3 旧版3の実行ファイル` を使う。各結果は `merge` で比較 JSON に含める。

### AV2-5 の比較手順

ビルド済みの AV2 対応 FFmpeg と dav2d、libvmaf 付き FFmpeg、2 台の GPU、従来の測定用 I420 と比較 JSON が必要。比較元の実行ファイルを別フォルダーに作る。測定用の `build/av25` には既存の点を再利用する仕組みがあるため、異なる版の再測定には空のフォルダーを使う。

```powershell
New-Item -ItemType Directory -Force build/av25/base
git archive --format=zip -o build/av25/base.zip 8881f11 "src/solo_av2*" "tools/*solo_av2*"
Expand-Archive build/av25/base.zip build/av25/base
pwsh -File build/av25/base/tools/build_solo_av2.ps1 --snapshot-only
pwsh -File build/av25/base/tools/build_solo_av2_core.ps1
build/av25/base/build/solo_av2.exe build/real/captureB.yuv build/av25/player.obu 1920 1080 600 --kbps 8000
python tools/solo_av2_phase5.py standalone edges tools additions odd_dimensions legacy
python tools/solo_av2_phase5.py dev 191 447 703 959 1471 1983
python tools/solo_av2_phase5.py holdout blind-191 blind-447 blind-1983
python tools/solo_av2_phase5.py replay
python tools/solo_av2_phase5.py paired pipe_speed baseline_deadlines deadlines decode_speed synchronous timeline merge
```

`decode_speed` は AV2-4 のプレーヤー一式を `build/av25/old-player` に保存してから実行する。速度と締切は他の試験と重ねない。ホールドアウトの生成は設定を固定した後に行う。再測定時にはこれら 2 本は既知の素材となる。

実画面の測定には Windows の `python tools/bench_av2_playback.py build/av2-player build/av25/player.obu 600 --threads 4 --codec anygpu_solo_av2_dec` を使う。旧版はプレーヤーのパスを `build/av25/old-player` に替える。CPU 復号は `--codec libdav2d` を使う。初回の JSON は順に `build/av25/gpu.json`、`gpu4.json`、`cpu.json` に保存する。追加の測定は同じディレクトリに `display-av24-2.json` や `display-av25-2.json` のような名前で保存し、最後に `merge` を実行する。

### AV2-6 の比較手順

測定を始める前に、AV2-5 の `solo_av2.exe`、`solo_av2.spv`、`av2_tables.bin` を空の `build/av26/base/build` に保存する。AV2-6 の CLI、コア、プレーヤー、FFmpeg、OBS と AviUtl2 のプラグインをビルドする。AV2-5 と同じ測定用 I420、過去の比較 JSON、dav2d、libvmaf 付き FFmpeg、NumPy と両 GPU が必要。下記の `staged` は検証子プロセスの ProgramData を `build/av26/staged` に変更して `verify_av2_integrations.py --skip-av1` を実行する。

```powershell
python tools/solo_av2_phase6.py standalone edges tools additions phase6 switches
python tools/solo_av2_phase6.py dev freeze holdout blind replay scored
python tools/solo_av2_phase6.py stream synchronous timeline
python tools/solo_av2_phase6.py paired deadlines decode_speed
python tools/solo_av2_phase6.py staged merge
```

`freeze` は開発用 8 設定の 4 点測定がそろった後、候補とシェーダー、表のハッシュを記録し、上書きを拒否する。未見素材を生成する `holdout` は記録と照合する。再実行時にはこの 2 本は既知の素材となる。別の実験では古い測定点を引き継がないよう、新しい作業ディレクトリを使う。速度・締切・統合試験は他の試験と重ねない。`merge` は過去の 109 条件と 28 個の基準点の OBU ハッシュも照合する。

## 1 フレームの流れ

1. 入力を 64×64 境界まで広げ、1/4・1/8 の縮小画像を作る。粗探索後に場面転換と Q を決める。通常の原寸探索では市松模様の先行側で ±3、後続側で ±2 と上下左右の先行候補を試し、分割と 1/4 画素精度までの再探索を行う。
2. キー直後は参照スロット 0 だけを使う。P はスロット 1 を毎回更新し、キーから 16 枚ごとに両方を更新する。従来設定の第 2 参照は同位置の GLOBAL。2048 を指定すると、同位置、整数に丸めた LAST、LAST を参照距離に応じて伸ばした位置の周囲 3×3 を調べる。LAST がゼロのときは同位置だけを試す。4096 では両参照を補間し、内部精度のまま加算してから丸める。単独参照では GLOBAL、NEAR、NEW、複合予測では GLOBAL_GLOBAL、NEAR_NEAR、NEAR_NEW、NEW_NEW を送る。複合予測の DRL は 0 に限定する。
3. インター予測の残差を DCT で変換する。512 を指定した場合は、輝度のみ IDTX の再構成誤差と推定符号量も比較する。RD 量子化では輝度と色差で有意係数の推定コストを分ける。色差の弱い係数を減らすため、素材によって色差 PSNR が低下する。各係数について最寄りのレベルと絶対値を 1 下げた候補を比較する。走査順の累積利得から EOB の推定コストを引き、全ゼロも含めて最大の位置を選ぶ。実際の適応 CDF に対する厳密な最小符号量は保証しない。逆変換し、残差のない隣接ブロックは同じ参照とベクトルなら最大 64×64 まで結合する。
4. タイル内のイントラを斜めの波で処理する。キーと P 内イントラは 4×4 のウォルシュ・アダマール変換による SATD で 7 モードを比較する。64 レーンを 2 組に分け、片方で DC・Paeth・垂直・水平、もう片方で 3 種類のスムーズ予測を計算する。CfL では輝度の再構成後に 2×2 の輝度を集約し、隣接画素の平均からの差に対して U・V の傾きを別々に求める。通常予測より誤差が十分に小さければ、傾きを符号化してから色差の残差を送る。キーでは 16×16 と 8×8 を比較する。P 内イントラは 8×8 または 16×16 でインター符号化した領域のうち推定コストの高い 16×16 単位を対象にする。上と左の確定済み再構成画素で予測し、逆変換後の誤差と推定符号量を合わせて比較する。採用時にレベル、再構成、モード、MV をまとめて置き換える。
5. デブロックと CDEF の後、8192 が有効なら CCSO を施してから次の参照にする。輝度の分類には CDEF 前の 2×2 の左上画素を使う。色差の誤差と画素数を 64×64 ごとに集計し、フレーム単位で U・V 各 8 個の補正値を 0、±1、±3 から選ぶ。推定符号量を考慮して各 64×64 で適用を判断する。CCSO 有効時には判定後にタイル構文を生成する。無効時にはフィルタと構文生成・レンジ符号化の独立した処理を同じバリアの前に置く。実際の重なりはドライバによる。
6. 構文と係数のトークンを SB ごとに連続化する。MSAC は 128 個を 1 回分とし、取得、CDF 更新、区間幅の正規化、下限への加算、桁上がりの 5 段を重ねる。各段に 32 レーンを割り当て、共有メモリの 1 ワードに 16 bit の値を 2 つ格納する。ワークグループ内のバリアで同期し、ハードウェアのサブグループ幅には依存しない。出力バイト数が最大のタイルの CDF を次のフレームが引き継ぐ。最後にヘッダとタイルを連結する。

キーの Q は基準より 27 小さい。P は 16 枚ごとに −12、それ以外の 4 の倍数で −6、その他の偶数番で 0、奇数番で +6。RD 量子化が有効な P で、1/4 解像度の探索後 SAD が同じ領域の平均値からの絶対偏差和の 1/4 を超えた場合、これらの P の補正を 2/3 に縮小し、輝度 CDEF も弱める。これは予測の外れやすさの指標で、ノイズと動きを区別する分類器ではない。範囲は 1～255 に制限する。固定 Q でも適用する。レート制御時は場面転換でテクスチャが急増したら、新しいキーの Q にビット密度に応じた下限を設け、後続のサイズモデルを再学習する。静止区間でも直近のキーを基準に過度な再量子化を抑える。`--key-budget-pct` は定期キーに対する推定とサイズ制限に使う目標レートを抑え、残りの予算を後続フレームに配分する。実際のキーのバイト数や GPU 処理時間を保証する値ではない。場面転換で追加されるキーには適用しない。短時間のバーストや厳密な CBR 上限の保証はない。

## 制約

- 8 bit I420、正方形分割、DCT とインター輝度 IDTX、過去方向の最大 2 参照。CfL は一様ダウンサンプリングの明示型のみ。CCSO は色差の帯域分類のみ。長方形分割、ADST、重みの異なる複合予測、SEF は未実装。
- 段ごとのプロファイル時間とパイプの締め切りは異なる。特にRadeon 2 CU の 720p60（197、5 Mbps）では 1,198 枚中 77 枚が期限を超えた。
- 起動直後や解像度変更時にシェーダコンパイルに数秒かかることがある。繰り返し測定には `--cache` を使える。
- OBS と AviUtl2 は符号化に対応。復号の切り替えは同梱の FFmpeg と ffplay が対象。
