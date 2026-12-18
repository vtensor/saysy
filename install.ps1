# Saysy installer for Windows.
#   irm https://raw.githubusercontent.com/vtensor/saysy/main/install.ps1 | iex
$ErrorActionPreference = 'Stop'
$repo = if ($env:SAYSY_REPO) { $env:SAYSY_REPO } else { 'vtensor/saysy' }
$url = "https://github.com/$repo/releases/latest/download/Saysy-windows-x64-setup.exe"
$tmp = Join-Path $env:TEMP 'Saysy-setup.exe'
Write-Host "Downloading Saysy..."
Invoke-WebRequest -Uri $url -OutFile $tmp -UseBasicParsing
Write-Host "Installing..."
Start-Process -FilePath $tmp -ArgumentList '/S' -Wait
Remove-Item $tmp -ErrorAction SilentlyContinue
$exe = Join-Path $env:LOCALAPPDATA 'Saysy\Saysy.exe'
if (-not (Test-Path $exe)) { $exe = (Get-ChildItem "$env:LOCALAPPDATA\Saysy" -Filter *.exe -Recurse | Where-Object Name -notmatch 'uninstall' | Select-Object -First 1).FullName }
if (-not (Get-Command ffmpeg -ErrorAction SilentlyContinue)) {
  Write-Host "Optional: screen recording needs ffmpeg. Install it with: winget install Gyan.FFmpeg"
}
Start-Process $exe
Write-Host ""
Write-Host "Saysy is installed and running. Look for the waves icon in the system tray."
Write-Host "Just talk: each sentence is typed where your cursor is. Ctrl+Alt+D pauses and resumes."
