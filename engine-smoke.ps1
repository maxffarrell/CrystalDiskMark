$ErrorActionPreference = 'Stop'
$zip = Join-Path $env:RUNNER_TEMP CrystalDiskMark9_0_3.zip
& curl.exe --fail --location --retry 2 --max-time 30 -o $zip 'https://downloads.sourceforge.net/project/crystaldiskmark/9.0.3/CrystalDiskMark9_0_3.zip'
if ($LASTEXITCODE) { throw 'Could not download the upstream benchmark resources' }
if ((Get-FileHash $zip).Hash -ne 'E0C1E76A8CA5DF524FFB83B4553CC8F27E539FEB3C2A692CC41189783C494B78') {
    throw 'Unexpected portable release checksum'
}
$release = Join-Path $env:RUNNER_TEMP CrystalDiskMarkRelease
Expand-Archive $zip $release
$diskspd = Join-Path $release 'CdmResource/DiskSpd/DiskSpd64.exe'
$test = New-Item (Join-Path $env:RUNNER_TEMP native-engine) -ItemType Directory
Copy-Item 'src/WinUI/DiskMarkWinUI/BenchmarkEngine.*' $test
Copy-Item 'validation/engine-smoke.cpp' $test
@'
#include <windows.h>
#include <mmsystem.h>
#include <cstdarg>
#include <utility>
'@ | Set-Content (Join-Path $test pch.h)
$vswhere = Join-Path ${env:ProgramFiles(x86)} 'Microsoft Visual Studio/Installer/vswhere.exe'
$vs = & $vswhere -latest -requires Microsoft.VisualStudio.Component.VC.Tools.x86.x64 -property installationPath
Push-Location $test
try {
    @"
@echo off
call "$vs\VC\Auxiliary\Build\vcvars64.bat" || exit /b 1
cl /nologo /std:c++20 /EHsc engine-smoke.cpp BenchmarkEngine.cpp /link winmm.lib
"@ | Set-Content build-engine.cmd -Encoding ASCII
    & cmd.exe /c build-engine.cmd
    if ($LASTEXITCODE) { exit $LASTEXITCODE }
    & ./engine-smoke.exe $diskspd (Join-Path $env:RUNNER_TEMP engine-scratch)
    if ($LASTEXITCODE) { exit $LASTEXITCODE }
} finally {
    Pop-Location
}
