# Solo GPU AV2 を再生・出力する / Playback and export

## 再生 / Player

**`build\av2-player\play_av2.cmd` をダブルクリックして動画を選択**します。動画をこのファイルにドラッグしても再生できます。プロジェクトの `tools\play_av2.cmd` からも起動できます。Escで終了、スペースで一時停止します。

Double-click `play_av2.cmd` to choose a file, or drop an AV2 file onto it. Keep the executables, DLLs and shader assets together. There is no need to add MSYS2 to PATH. This installation leaves VLC, MPC-HC and `C:\FFMPEG\BIN` unchanged.

| 入力 / Input | 映像と音声 / Video and audio |
|---|---|
| `.obu` | Solo AV2 Section 5、映像のみ。時刻情報がないため既定60 fps |
| `.ivf` | `AV02`、映像のみ。ヘッダーのフレームレートを使用 |
| `.mkv` | `V_AV2` とAAC。今回のビルド向けのマッピング |
| `.mp4` | `av02` と `av2C`、AAC。単層のSolo AV2を検証 |

```powershell
.\tools\play_av2.cmd "D:\Videos\capture.mp4"
.\build\av2-player\ffplay.exe -autoexit -f av2 -framerate 30 -i capture.obu
```

AV1にも `.obu` ファイルがあります。ランチャーはAV2用です。関連付けを希望する場合だけ `pwsh -File tools/register_av2_player.ps1` を実行します。現在のユーザーの `.obu` に限って登録します。既定のアプリがある場合は「プログラムから開く」で選択してください。導入時には関連付けを変更していません。

## 復号の選択

既定は NASM 版 dav2d の 4 スレッド。AV2-4 で同じ 1080p60、8 Mbps、600 枚の映像を実際に ffplay で表示したとき、平均 CPU 使用率は既定で 3.61%、RTX 5070 Ti の Vulkan 復号で 4.84% だった。250 ms 区間での最大はそれぞれ 10.15%、8.18%。平均 CPU が低い既定を維持した。Vulkan 版も同じランチャーで選べる。設定は現在の PowerShell セッション内で有効。

```powershell
$env:SOLO_AV2_DEC = "gpu"
$env:SOLO_AV2_GPU = "0"   # この環境では RTX。1 は Radeon
.\build\av2-player\play_av2.cmd "D:\Videos\capture.mp4"
$env:SOLO_AV2_DEC = "cpu"
$env:SOLO_AV2_THREADS = "4"
.\build\av2-player\play_av2.cmd "D:\Videos\capture.mp4"
```

AV2-4 の Vulkan 版は最大 2 枚を順に投入し、古い順に I420 を取り出す。キーフレーム境界とファイル末尾では残った画像を回収する。エラー時に CPU で再復号する場合も、表示済みの画像だけを飛ばす。初回のパイプライン作成には時間がかかる。連続計測でキャッシュを再利用する場合は `SOLO_AV2_DEC_CACHE` に書き込み可能なローカルの専用ファイルを指定する。複数プロセス間で同じファイルに同時に書き込まないこと。SDL が対応していれば YUV テクスチャで表示する。色指定のない映像はリミテッドレンジ、720 ライン以上は BT.709、それ未満は SMPTE 170M として扱う。

FFmpeg からは入力の前に `-c:v anygpu_solo_av2_dec`、ffplay からは `-vcodec anygpu_solo_av2_dec` を指定する。Solo の範囲外の構文や Vulkan 初期化失敗では dav2d に自動で切り替わる。検証専用の `SOLO_AV2_REQUIRE_GPU=1` は切り替えを禁止し、`SOLO_AV2_FORCE_FALLBACK=17` は 0 起算の 17 枚目に切り替えを要求する。通常の再生ではどちらも環境変数から削除する。

## FFmpeg / FFprobe

`build\ffmpeg-solo` と `build\av2-player` の3本は同一です。ローカルファイルとパイプ用のビルドで、AV1エンコーダーも含みます。H.264/HEVC入力やネットワーク配信には対応していません。AV2の復号はdav2dとVulkan Computeから選択できます。符号化はVulkan Computeで行います。

Run these commands from the project root. Raw input is 8-bit planar 4:2:0. Use `-pix_fmt nv12` for NV12 and `-b:v 0` for a fixed quantizer.

```powershell
$ff = ".\build\av2-player\ffmpeg.exe"
& $ff -f rawvideo -pix_fmt yuv420p -s 1920x1080 -framerate 60 -i input.yuv -c:v anygpu_solo_av2 -preset quality -b:v 8M -g 120 out.obu
& $ff -i input.y4m -c:v anygpu_solo_av2 -gpu 1 -preset fast -b:v 0 -qindex 126 out.ivf
& $ff -i input.y4m -i audio.wav -c:v anygpu_solo_av2 -preset balanced -b:v 8M -c:a aac -b:a 192k -shortest out.mkv
& $ff -i out.mkv -c copy -movflags +faststart out.mp4
& $ff -i out.mp4 -map 0:v:0 -c:v copy -f av2 extracted.obu
& $ff -i out.mkv -map 0:v:0 -c:v copy extracted.ivf
& $ff -c:v libdav2d -i out.mp4 -map 0:v:0 -fps_mode passthrough -f md5 -
.\build\av2-player\ffprobe.exe -v error -show_streams out.mp4
```

| Preset | CLI equivalent |
|---|---|
| `quality`（既定） | `--tools 191`、自動タイル |
| `balanced` / `quality-16x8` | `--tools 191 --tiles 16x8` |
| `fast` | dGPUは `--tools 199`、Vulkanのデバイス種別が内蔵GPUなら `--tools 197` |

既定は8,000 kbps、GOP 120、Q 110。幅と高さは16～8192の偶数でGPUのメモリ制限を受けます。レート制御には最も近い整数fpsを使い、コンテナ時刻には分数を保持します。CBRは目標値で、短い区間では変動します。

## AviUtl2

再起動後、出力プラグインの **AnyGPU Solo AV2 (Vulkan Compute)** を選択します。設定画面でGPU番号、プリセット、CBRまたは固定Q、ビットレート、Q、GOP、AACビットレートを変更できます。GOP 0は約2秒です。音声付きで保存するには音声のあるプロジェクトで `.mkv` または `.mp4` を指定します。

Choose the AV2 plugin after restarting AviUtl2. OBU and IVF are video-only. MKV and MP4 include optional AAC. The intermediate WAV must fit in a 32-bit RIFF file. Set `SOLO_AV2_FFMPEG` to the full path of an alternative AV2-enabled FFmpeg if needed.

- `C:\ProgramData\aviutl2\Plugin\anygpuav2_solo.auo2`
- 同じフォルダーに `solo_av2.spv` と `av2_tables.bin`
- 専用の `anygpuav2_ffmpeg\ffmpeg.exe` とランタイムDLL。通常のPATHは検索しません。失敗した場合はこのフォルダーと空き容量を確認してください。

## OBS Studio 33

**音声付き録画には MKV を推奨します。** OBS 標準の録画設定とは独立した専用出力です。OBS 標準の「録画開始」や配信には適用されません。

1. インストール後に OBS を再起動し、「ツール → スクリプト → ＋」から下記の Lua を追加します。すでに同じスクリプトがある場合は再読み込みしてください。
2. **Output folder** に保存先を設定し、**MKV (AV2 + AAC)**、**Enable audio**、**Audio track 1** を選びます。音声は既定で 192 kbps です。128、256、320 kbps も選べます。
3. OBS の「オーディオの詳細プロパティ」で、録音するマイクやデスクトップ音声に選択したトラック（1～6）のチェックがあることを確認します。選択したミックスが無音なら録音も無音です。
4. **Start AV2** で開始し、**Stop AV2** で終了します。保存先は OBS のログにも表示されます。「設定 → ホットキー」の **Start AV2 Recording**、**Stop AV2 Recording**、**Toggle AV2 Recording** にキーを割り当てれば、スクリプト画面を閉じて操作できます。
5. 保存したファイルを `build\av2-player\play_av2.cmd` にドラッグして再生します。

```text
C:\ProgramData\obs-studio\plugins\anygpuav2_solo\bin\64bit\record_av2.lua
```

映像は GPU 番号、quality / balanced / fast、CBR のビットレートまたは CQP の Qindex、キーフレーム間隔（0 なら約 2 秒）を指定できます。録画中に **Apply bitrate + force keyframe** を押すと CBR の目標値を更新し、次のフレームをキーにします。CQP ではキー要求のみ有効です。ほかの設定は次回の録画から反映されます。

| 形式 | 録画と停止時の動作 |
|---|---|
| MKV（既定） | AV2 と任意の AAC を直接書き込みます。異常終了時にも書き込み済みの完全なブロックを再生できます。正常停止時に索引と再生時間を追加します。 |
| MP4 | 同じフォルダーの `名前.mp4.tmp.mkv` に録画し、停止時に映像・音声を再圧縮せず MP4 にコピーします。処理が完了するまで待ってください。一時的に両方のファイル分の空き容量が必要です。 |
| OBU | 映像のみ。時刻情報はありません。60 fps 以外の場合は再生時にフレームレートを明示します。 |

MP4 変換が失敗したら、**残っている `.tmp.mkv` を保管**してください。そのまま再生できます。変換途中の MP4 があれば、復旧用に別のファイル名を指定します。録画時は既存ファイルを上書きしません。

```powershell
& .\build\av2-player\ffmpeg.exe -n -i "録画.mp4.tmp.mkv" -map 0 -c copy -movflags +faststart "復旧.mp4"
```

MP4 変換には環境変数 `SOLO_AV2_FFMPEG` で指定した実行ファイル、またはプラグインと同じ場所の `anygpuav2_ffmpeg\ffmpeg.exe` を使用します。開発用の `build\obs-solo-av2` から読み込んだ場合は `build\av2-player\ffmpeg.exe` も検索します。通常の PATH は検索しません。録画中は外部プログラムを起動しません。

The dedicated output `anygpuav2_file_output` takes the `anygpuav2_solo` video encoder and up to six AAC encoders. Set `path` to a new file. Optional `format` (mkv, mp4, obu) overrides its extension. The Lua script uses one OBS mix and the built-in `ffmpeg_aac` encoder. OBS 33 requires an audio encoder on an A/V output, so video-only callers get an internal timing source that writes no audio. Matroska stores the complete OBS AV2 configuration record as `V_AV2` CodecPrivate and AAC AudioSpecificConfig as `A_AAC` CodecPrivate. PTS values share one origin, including AAC priming, and are rounded to milliseconds individually. A 48 kHz AAC stream can begin about 21 ms before the first video frame.

## ビルドと検証 / Build and verification

Windows x64、Visual Studio Build Tools、Vulkan SDK、Python、Git、MSYS2 MinGW64のGCC/G++・Meson・Ninja・SDL2とMSYS make、NASMが必要です。リポジトリ直下の `deps/nasm-2.16.03/nasm.exe` または PATH 上の NASM を使用します。OBSはAV1と共通の `build/obs-dev/obs.lib` と `obsconfig.h` を使用します。検証には `build/real/captureB.yuv` と `build/dav2d/tools/dav2d.exe` が必要です。

```powershell
pwsh -File tools/build_solo_av2.ps1 --snapshot-only
pwsh -File tools/build_solo_av2_core.ps1
pwsh -File tools/build_ffmpeg_solo.ps1 -Configure -KeepSrc
pwsh -File tools/build_aviutl2_solo_av2.ps1
pwsh -File tools/build_obs_solo_av2.ps1
pwsh -File tools/install_av2_player.ps1 -Plugins
python tools/verify_av2_integrations.py
```

引数なしでプレーヤーのみ、`-Plugins` でプレーヤーと OBS・AviUtl2、`-ObsOnly` で OBS のみ配置します。`-ObsOnly` は既存の `build\av2-player` を使用します。使用中の旧 DLL は日時付きの `.bak` に退避します。OBS の検証先を変更する場合は `--obs-bin "C:\Program Files\obs-studio\bin\64bit"` を指定します。検証は OBS のプロファイルや実際のマイクに触れず、実際の libobs と合成したステレオ音声を使います。Linux 用は `bash tools/build_obs_solo_av2.sh` でビルドします。Linux での実行は未検証です。

The C API in `src/solo_av2_api.h` returns one complete temporal unit per frame. Copy the packet before the next encode. The `av2C` payload remains valid until destroy. Two zero bytes encode version and count-minus-one, followed by the length-prefixed sequence OBU. A private frame-zero submission obtains this header. The first real frame resets GPU state.

FFmpegのパッチは `build/ffmpeg-solo-src` に適用し、MinGW用オブジェクトを `build/ffmpeg-mingw`、静的dav2dを `build/dav2d-mingw` に作成します。MP4は[AOMediaのAV2バインディング草案](https://aomediacodec.github.io/av2-isobmff/main/index.html)を参照し、サンプル内の区切りを省略して読み出し時に復元します。検証範囲はSoloの単層8-bit 4:2:0とAACです。外部の任意のAV2ファイル、多層映像、他社プレーヤーとの互換性や規格適合認証は対象外です。

[AV2-4 の測定結果](../results/solo-av2-phase4/report.md) ・ [統合試験の手順](../results/solo-av2-integrations/report.md) ・ [AV2第三者表示](solo-av2-notices.md) ・ [AV1第三者表示](solo-notices.md)
