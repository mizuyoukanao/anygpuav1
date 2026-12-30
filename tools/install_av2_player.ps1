param([switch]$Plugins, [switch]$ObsOnly)
$ErrorActionPreference = 'Stop'
Set-Location -LiteralPath (Split-Path -Parent $PSScriptRoot)
$ff = 'build\ffmpeg-solo'
$player = 'build\av2-player'
$dlls = 'libgcc_s_seh-1.dll','libstdc++-6.dll','libwinpthread-1.dll','SDL2.dll'
$assets = 'solo_av2.spv','av2_tables.bin'
if (!$ObsOnly) {
    $files = $dlls + $assets + @('solo_av2_dec.spv','ffmpeg.exe','ffprobe.exe','ffplay.exe','solo_v2.spv','solo_v2_dp4a.spv','solo_v2_ext.spv','av1_tables_v2_ext.bin','av1_tables_v2.bin')
    New-Item -ItemType Directory -Force -Path $player | Out-Null
    foreach ($file in $files) { Copy-Item -LiteralPath "$ff\$file" -Destination $player -Force }
    Copy-Item -LiteralPath 'tools\play_av2.cmd' -Destination $player -Force
    Copy-Item -LiteralPath 'deps\dav2d\COPYING' -Destination "$player\dav2d-COPYING.txt" -Force
    Copy-Item -LiteralPath 'deps\FFmpeg\COPYING.LGPLv2.1' -Destination "$player\FFmpeg-LGPL.txt" -Force
    Copy-Item -LiteralPath 'docs\solo-av2-integrations.md' -Destination "$player\README.md" -Force
    Copy-Item -LiteralPath 'docs\solo-notices.md' -Destination $player -Force
    Copy-Item -LiteralPath 'docs\solo-av2-notices.md' -Destination $player -Force
    Copy-Item -LiteralPath 'C:\msys64\mingw64\share\licenses\SDL2\LICENSE.txt' -Destination "$player\SDL2-LICENSE.txt" -Force
    Write-Host "Player ready in $player"
}
if ($Plugins -and !$ObsOnly) {
    $avi = Join-Path $env:ProgramData 'aviutl2\Plugin'
    $mux = Join-Path $avi 'anygpuav2_ffmpeg'
    New-Item -ItemType Directory -Path $avi,$mux -Force | Out-Null
    foreach ($file in $dlls + @('ffmpeg.exe')) { Copy-Item -LiteralPath "$ff\$file" -Destination $mux -Force }
    foreach ($file in $assets) {
        Copy-Item -LiteralPath "build\$file" -Destination $avi -Force
    }
    $module = Join-Path $avi 'anygpuav2_solo.auo2'
    $newModule = 'build\aviutl2-av2\anygpuav2_solo.auo2'
    if (!(Test-Path -LiteralPath $module) -or (Get-FileHash $module).Hash -ne (Get-FileHash $newModule).Hash) {
        try {
            Copy-Item -LiteralPath $newModule -Destination $module -Force
        } catch [System.IO.IOException] {
            # An open AviUtl2 process can keep the previous image mapped.
            $backup = $module + '.' + (Get-Date -Format yyyyMMddHHmmss) + '.bak'
            Move-Item -LiteralPath $module -Destination $backup -ErrorAction Stop
            try { Copy-Item -LiteralPath $newModule -Destination $module -ErrorAction Stop }
            catch { Move-Item -LiteralPath $backup -Destination $module -ErrorAction Stop; throw }
            Write-Host "Previous module retained at $backup. Restart AviUtl2 to load the update."
        }
    }
    Write-Host "Installed AV2 in $avi"
}
if ($Plugins -or $ObsOnly) {
    $obs = Join-Path $env:ProgramData 'obs-studio\plugins\anygpuav2_solo\bin\64bit'
    $mux = Join-Path $obs 'anygpuav2_ffmpeg'
    New-Item -ItemType Directory -Path $mux -Force | Out-Null
    foreach ($file in $dlls + @('ffmpeg.exe')) {
        Copy-Item -LiteralPath "$player\$file" -Destination $mux -Force
    }
    foreach ($file in $assets) { Copy-Item -LiteralPath "build\$file" -Destination $obs -Force }
    $module = Join-Path $obs 'anygpuav2_solo.dll'
    $newModule = 'build\obs-solo-av2\anygpuav2_solo.dll'
    if (!(Test-Path -LiteralPath $module) -or (Get-FileHash $module).Hash -ne (Get-FileHash $newModule).Hash) {
        try {
            Copy-Item -LiteralPath $newModule -Destination $module -Force
        } catch [System.IO.IOException] {
            $backup = $module + '.' + (Get-Date -Format yyyyMMddHHmmss) + '.bak'
            Move-Item -LiteralPath $module -Destination $backup -ErrorAction Stop
            try { Copy-Item -LiteralPath $newModule -Destination $module -ErrorAction Stop }
            catch { Move-Item -LiteralPath $backup -Destination $module -ErrorAction Stop; throw }
            Write-Host "Previous module retained at $backup. Restart OBS to load the update."
        }
    }
    Copy-Item -LiteralPath 'integrations\obs\record_av2.lua' -Destination $obs -Force
    Write-Host "Installed AV2 in $obs"
}
