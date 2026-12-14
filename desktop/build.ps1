# Builds KOSMOS3D-Transfer.exe (needs Python 3.10+). Output: dist\
param([string]$Venv = "$env:LOCALAPPDATA\KOSMOS3D\desktop-venv")
$ErrorActionPreference = 'Stop'
Set-Location $PSScriptRoot
if (-not (Test-Path "$Venv\Scripts\python.exe")) { python -m venv $Venv }
& "$Venv\Scripts\python.exe" -m pip install -q -r requirements.txt pyinstaller
if ($LASTEXITCODE) { throw 'Installing the packages failed' }
& "$Venv\Scripts\python.exe" -m PyInstaller --noconfirm --clean --onefile --windowed `
    --name KOSMOS3D-Transfer --icon logo.ico --add-data 'logo.png;.' `
    --collect-submodules winrt --collect-submodules bleak app.py
if ($LASTEXITCODE) { throw 'Build failed' }
