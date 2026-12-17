# Builds the Insta360 bridge into insta\bin (git-ignored: the SDK is licensed
# and must not be published). Needs Visual Studio 2022 and the unpacked
# CameraSDK for Windows from Insta360.
param([Parameter(Mandatory)][string]$Sdk)
$ErrorActionPreference = 'Stop'
Set-Location $PSScriptRoot
if (-not (Test-Path "$Sdk\include\camera\camera.h")) { throw "No CameraSDK in $Sdk" }
$vs = & "${env:ProgramFiles(x86)}\Microsoft Visual Studio\Installer\vswhere.exe" -latest -property installationPath
New-Item -ItemType Directory -Force insta\bin | Out-Null
Copy-Item "$Sdk\bin\CameraSDK.dll", "$Sdk\bin\jsons" insta\bin -Recurse -Force
cmd /c "`"$vs\VC\Auxiliary\Build\vcvars64.bat`" >nul && cl /nologo /std:c++17 /utf-8 /EHsc /MD /O2 /I `"$Sdk\include`" insta\insta_copy.cpp /Fo:insta\bin\ /Fe:insta\bin\insta_copy.exe /link `"$Sdk\lib\CameraSDK.lib`""
if ($LASTEXITCODE) { throw 'Build failed' }
Remove-Item insta\bin\insta_copy.obj
