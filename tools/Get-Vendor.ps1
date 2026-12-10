#requires -Version 5.1
<#
  Скачивает всё стороннее в vendor\ (в git не попадает):
    rustdesk-setup.exe
    tailscale-setup.exe
    rustdesk-server-windows-x86_64.zip
    nssm.exe

  Запуск: powershell -ExecutionPolicy Bypass -File .\tools\Get-Vendor.ps1
#>
param(
    [string]$RustDeskServerVersion = '1.1.16',
    [switch]$Force
)

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
try { [Console]::OutputEncoding = [Text.Encoding]::UTF8 } catch {}
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12

$repo   = Split-Path $PSScriptRoot -Parent
$vendor = Join-Path $repo 'vendor'
New-Item -ItemType Directory -Path $vendor -Force | Out-Null

function Get-File([string]$Url, [string]$Path) {
    if ((Test-Path $Path) -and -not $Force) { Write-Host "уже есть: $(Split-Path $Path -Leaf)"; return }
    Write-Host "скачивание: $Url"
    Invoke-WebRequest -Uri $Url -OutFile $Path -UseBasicParsing -TimeoutSec 900
}

# RustDesk
$rdPath = Join-Path $vendor 'rustdesk-setup.exe'
if ((Test-Path $rdPath) -and -not $Force) {
    Write-Host 'уже есть: rustdesk-setup.exe'
} else {
    $rel = Invoke-RestMethod 'https://api.github.com/repos/rustdesk/rustdesk/releases/latest' `
        -Headers @{ 'User-Agent' = 'Get-Vendor' } -TimeoutSec 60
    $asset = $rel.assets | Where-Object { $_.name -like '*x86_64.exe' } | Select-Object -First 1
    if (-not $asset) { throw 'не найден rustdesk x86_64.exe в последнем релизе' }
    Get-File $asset.browser_download_url $rdPath
}

# Tailscale
Get-File 'https://pkgs.tailscale.com/stable/tailscale-setup-latest.exe' (Join-Path $vendor 'tailscale-setup.exe')

# RustDesk Server
$srvPath = Join-Path $vendor 'rustdesk-server-windows-x86_64.zip'
Get-File ("https://github.com/rustdesk/rustdesk-server/releases/download/{0}/rustdesk-server-windows-x86_64-unsigned.zip" -f $RustDeskServerVersion) $srvPath

# NSSM (public domain)
$nssmExe = Join-Path $vendor 'nssm.exe'
if (-not (Test-Path $nssmExe) -or $Force) {
    $nssmZip = Join-Path $env:TEMP 'nssm-2.24.zip'
    Get-File 'https://nssm.cc/release/nssm-2.24.zip' $nssmZip
    $tmp = Join-Path $env:TEMP ('nssm-' + [guid]::NewGuid().ToString('N'))
    try {
        Expand-Archive -Path $nssmZip -DestinationPath $tmp -Force
        $found = Get-ChildItem $tmp -Recurse -Filter nssm.exe | Where-Object { $_.FullName -match 'win64' } | Select-Object -First 1
        if (-not $found) { $found = Get-ChildItem $tmp -Recurse -Filter nssm.exe | Select-Object -First 1 }
        if (-not $found) { throw 'nssm.exe не найден в архиве' }
        Copy-Item $found.FullName $nssmExe -Force
    } finally {
        Remove-Item $tmp -Recurse -Force -ErrorAction SilentlyContinue
        Remove-Item $nssmZip -Force -ErrorAction SilentlyContinue
    }
}

Write-Host ''
Get-ChildItem $vendor | Select-Object Name, @{n='МБ';e={[math]::Round($_.Length/1MB,2)}} | Format-Table -AutoSize
