param(
    [switch]$BuildTest
)
$ErrorActionPreference = 'Stop'
Set-Location -LiteralPath (Split-Path -Parent $PSScriptRoot)

function Import-MsvcEnv {
    if (Get-Command cl.exe -ErrorAction SilentlyContinue) { return }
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
        if ($line -match '^([^=]+)=(.*)$') {
            [Environment]::SetEnvironmentVariable($Matches[1], $Matches[2], 'Process')
        }
    }
}

Import-MsvcEnv
if (-not $env:VULKAN_SDK) {
    $sdk = Get-ChildItem 'C:\VulkanSDK' -Directory -ErrorAction SilentlyContinue | Sort-Object Name -Descending | Select-Object -First 1
    if ($sdk) { $env:VULKAN_SDK = $sdk.FullName }
}
if (-not $env:VULKAN_SDK) { throw 'VULKAN_SDK not set' }

New-Item -ItemType Directory -Force -Path 'build' | Out-Null

cl.exe /nologo /utf-8 /std:c++17 /EHsc /MD /O2 /W4 /WX /D_CRT_SECURE_NO_WARNINGS `
    /Isrc "/I$env:VULKAN_SDK\Include" `
    /c src/solo_core.cpp /Fo:build/solo_core.obj
if ($LASTEXITCODE) { exit $LASTEXITCODE }

lib.exe /nologo /OUT:build/solo_core.lib build/solo_core.obj
if ($LASTEXITCODE) { exit $LASTEXITCODE }

if ($BuildTest) {
    cl.exe /nologo /utf-8 /MD /O2 /W4 /WX /D_CRT_SECURE_NO_WARNINGS `
        /Isrc tools/test_solo_core.c build/solo_core.lib `
        /Fo:build/test_solo_core.obj /Fe:build/test_solo_core.exe `
        /link "/LIBPATH:$env:VULKAN_SDK\Lib" vulkan-1.lib
    if ($LASTEXITCODE) { exit $LASTEXITCODE }
}

Write-Host 'Built build/solo_core.lib successfully.'
