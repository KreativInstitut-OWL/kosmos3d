# Builds KOSMOS3D.exe (needs Python 3.10+). Output: dist\
param([string]$Venv = "$env:LOCALAPPDATA\KOSMOS3D\desktop-venv")
$ErrorActionPreference = 'Stop'
Set-Location $PSScriptRoot
if (-not (Test-Path "$Venv\Scripts\python.exe")) { python -m venv $Venv }
& "$Venv\Scripts\python.exe" -m pip install -q -r requirements.txt pyinstaller
if ($LASTEXITCODE) { throw 'Installing the packages failed' }
# With the Insta360 SDK (build_insta.ps1) the exe is for own use only.
$insta = if (Test-Path insta\bin\insta_copy.exe) { '--add-data', 'insta\bin;insta\bin' } else { @() }
& "$Venv\Scripts\python.exe" -m PyInstaller --noconfirm --clean --onefile --windowed `
    --name KOSMOS3D --icon logo.ico --add-data 'logo.ico;.' --add-data 'ui;ui' @insta `
    --collect-submodules winrt --collect-submodules bleak app.py
if ($LASTEXITCODE) { throw 'Build failed' }
