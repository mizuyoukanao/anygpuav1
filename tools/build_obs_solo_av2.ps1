param(
    [switch]$BuildTest = $true
)
$ErrorActionPreference = 'Stop'
Set-Location -LiteralPath (Split-Path -Parent $PSScriptRoot)

& .\tools\build_solo_av2_core.ps1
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
if (-not (Test-Path 'build/obs-dev/obs.lib')) {
    throw 'build/obs-dev/obs.lib not found (generate from OBS Studio obs.dll or build_obs.ps1)'
}

$outDir = 'build/obs-solo-av2'
New-Item -ItemType Directory -Force -Path $outDir | Out-Null

$inc = '/Isrc', '/external:W0', '/external:Ideps/obs-studio/libobs', '/Ibuild/obs-dev'

cl.exe /nologo /utf-8 /std:c++17 /EHsc /MD /O2 /W4 /WX /D_CRT_SECURE_NO_WARNINGS `
    @inc /LD integrations/obs/solo_av2_obs.cpp build/solo_av2_core.lib build/obs-dev/obs.lib `
    /Fo:$outDir/solo_av2_obs.obj /Fe:$outDir/anygpuav2_solo.dll `
    /link "/LIBPATH:$env:VULKAN_SDK\Lib" vulkan-1.lib
if ($LASTEXITCODE) { exit $LASTEXITCODE }

if ($BuildTest) {
    cl.exe /nologo /utf-8 /std:c++17 /EHsc /MD /O2 /W4 /WX /D_CRT_SECURE_NO_WARNINGS `
        @inc integrations/obs/solo_av2_obs.cpp integrations/obs/test_obs_solo_av2.cpp build/solo_av2_core.lib `
        /Fo:$outDir/ /Fe:$outDir/test_obs_solo_av2.exe `
        /link "/LIBPATH:$env:VULKAN_SDK\Lib" vulkan-1.lib
    if ($LASTEXITCODE) { exit $LASTEXITCODE }
    cl.exe /nologo /utf-8 /std:c++17 /EHsc /MD /O2 /W4 /WX /D_CRT_SECURE_NO_WARNINGS @inc `
        integrations/obs/test_libobs_av2.cpp build/obs-dev/obs.lib `
        /Fo:$outDir/test_libobs_av2.obj /Fe:$outDir/test_libobs_av2.exe
    if ($LASTEXITCODE) { exit $LASTEXITCODE }
}

Copy-Item build/solo_av2.spv,build/av2_tables.bin -Destination $outDir -Force
Copy-Item -LiteralPath integrations/obs/record_av2.lua -Destination $outDir -Force
if (Test-Path -LiteralPath 'C:\msys64\mingw64\bin\g++.exe') {
    $oldPath = $env:Path
    try {
        $env:Path = "C:\msys64\mingw64\bin;$oldPath"
        & 'C:\msys64\mingw64\bin\g++.exe' -std=c++17 -Wall -Wextra -Werror -Isrc -Ibuild/obs-dev `
            -isystem deps/obs-studio/libobs -fsyntax-only integrations/obs/solo_av2_obs.cpp
        if ($LASTEXITCODE) { throw 'MinGW plugin syntax check failed' }
    } finally { $env:Path = $oldPath }
}
Write-Host "Built $outDir/anygpuav2_solo.dll successfully."
