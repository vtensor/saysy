# Saysy uninstaller for Windows.
#   irm https://vtensor.github.io/saysy/uninstall.ps1 | iex
# Removes the app, its settings, local models and startup entry. Your screen recordings are kept.
$ErrorActionPreference = 'SilentlyContinue'
Write-Host "Quitting Saysy..."
Get-Process -Name saysy | Stop-Process -Force
Start-Sleep -Milliseconds 500
$dir = Join-Path $env:LOCALAPPDATA 'Saysy'
$un = Get-ChildItem $dir -Filter 'uninstall*.exe' | Select-Object -First 1
if ($un) {
  Write-Host "Removing the app..."
  Start-Process -FilePath $un.FullName -ArgumentList '/S' -Wait
}
Remove-Item $dir -Recurse -Force
Write-Host "Removing settings and local models..."
Remove-Item (Join-Path $env:APPDATA 'Saysy') -Recurse -Force
Remove-ItemProperty -Path 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Run' -Name 'Saysy'
Write-Host ""
Write-Host "Saysy is uninstalled. Your screen recordings are still in your Videos folder."
