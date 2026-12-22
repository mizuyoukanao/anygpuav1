param(
    [string]$Bash = 'C:\msys64\usr\bin\bash.exe',
    [switch]$Configure,
    [switch]$KeepSrc
)
$ErrorActionPreference = 'Stop'
Set-Location -LiteralPath (Split-Path -Parent $PSScriptRoot)

if (git -C deps/FFmpeg status --porcelain) {
    throw 'deps/FFmpeg must be git-clean before building'
}

& .\tools\build_solo_core.ps1
if ($LASTEXITCODE) { exit $LASTEXITCODE }

if (-not (Get-Command cl.exe -ErrorAction SilentlyContinue)) {
    $vsRoot = "${env:ProgramFiles(x86)}\Microsoft Visual Studio"
    $vcvars = "$vsRoot\2019\BuildTools\VC\Auxiliary\Build\vcvars64.bat"
    $vswhere = "$vsRoot\Installer\vswhere.exe"
    if (!(Test-Path -LiteralPath $vcvars) -and (Test-Path -LiteralPath $vswhere)) {
        $install = & $vswhere -latest -products '*' -requires Microsoft.VisualStudio.Component.VC.Tools.x86.x64 -property installationPath
        $vcvars = "$install\VC\Auxiliary\Build\vcvars64.bat"
    }
    if (!(Test-Path -LiteralPath $vcvars)) { throw 'MSVC x64 Build Tools not found' }
    if (Test-Path -LiteralPath $vswhere) { $env:Path = "$vsRoot\Installer;$env:Path" }
    $vars = & $env:ComSpec /d /s /c "call `"$vcvars`" >nul && set"
    if ($LASTEXITCODE) { throw 'vcvars64.bat failed' }
    foreach ($line in $vars) {
        if ($line -match '^([^=]+)=(.*)$') { [Environment]::SetEnvironmentVariable($Matches[1], $Matches[2], 'Process') }
    }
}

if (-not $env:VULKAN_SDK) {
    $sdk = Get-ChildItem 'C:\VulkanSDK' -Directory -ErrorAction SilentlyContinue | Sort-Object Name -Descending | Select-Object -First 1
    if ($sdk) { $env:VULKAN_SDK = $sdk.FullName }
}

$srcCopy = 'build/ffmpeg-solo-src'
if (-not (Test-Path "$srcCopy/configure")) {
    Write-Host "Cloning clean FFmpeg working copy to $srcCopy..."
    git clone --quiet --shared --no-hardlinks deps/FFmpeg $srcCopy
    if ($LASTEXITCODE) { exit $LASTEXITCODE }
}

python integrations/ffmpeg/apply_ffmpeg_patch.py $srcCopy
if ($LASTEXITCODE) { exit $LASTEXITCODE }

$arg = if ($Configure) { 'configure' } else { 'build' }
& $Bash --noprofile --norc tools/ffmpeg_solo.sh $arg
if ($LASTEXITCODE) { exit $LASTEXITCODE }

if (-not $KeepSrc) {
    Remove-Item -Recurse -Force $srcCopy -ErrorAction SilentlyContinue
}
Write-Host 'Built build/ffmpeg-solo/ffmpeg.exe and ffprobe.exe successfully.'
