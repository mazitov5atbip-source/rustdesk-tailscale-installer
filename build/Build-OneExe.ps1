#requires -Version 5.1
<#
  Собирает один самораспаковывающийся EXE.

  Примеры:
    .\Build-OneExe.ps1 -Profile Client -ConfigPath ..\config.ps1 -ExePassword 'пароль'
    .\Build-OneExe.ps1 -Profile Server -ConfigPath ..\config.ps1 -ExePassword 'пароль'

  Что внутри:
    Client: скрипты, rustdesk-setup.exe, tailscale-setup.msi, config.ps1
    Server: то же + rustdesk-server-windows-x86_64.zip + nssm.exe

  В конце файл подписывается самоподписанным сертификатом (Sign-Exe.ps1).
  Секреты (auth key, адрес сервера, ключ) берутся из config.ps1 и попадают
  только в собранный EXE. config.ps1 в git не добавляется.
#>
param(
    [ValidateSet('Client', 'Server')]
    [string]$Profile = 'Client',
    [string]$ConfigPath,
    [string]$ExePassword,
    [switch]$SkipSign
)

$ErrorActionPreference = 'Stop'
try { [Console]::OutputEncoding = [Text.Encoding]::UTF8 } catch {}

$here   = $PSScriptRoot
$repo   = Split-Path $here -Parent
$vendor = Join-Path $repo 'vendor'
$stage  = Join-Path $env:TEMP ('rs-stage-' + [guid]::NewGuid().ToString('N'))
$zip    = Join-Path $env:TEMP ('rs-payload-' + [guid]::NewGuid().ToString('N') + '.zip')
$outName = if ($Profile -eq 'Server') { 'RustDesk Server от BaGG.exe' } else { 'RustDesk Client от BaGG.exe' }
$out    = Join-Path $repo $outName

if (-not $ConfigPath) { $ConfigPath = Join-Path $repo 'config.ps1' }

function Assert-File([string]$Path) {
    if (-not (Test-Path $Path)) { throw "нет файла: $Path (запустите tools\Get-Vendor.ps1)" }
}

# ---------------------------------------------------------------- vendor
Assert-File (Join-Path $vendor 'rustdesk-setup.exe')

$tsVendor = $null
foreach ($n in @('tailscale-setup.msi', 'tailscale-setup.exe')) {
    $p = Join-Path $vendor $n
    if (Test-Path $p) { $tsVendor = $p; break }
}
if (-not $tsVendor) { throw "нет tailscale-setup.msi/exe в $vendor (запустите tools\Get-Vendor.ps1)" }

$files = @(
    @{ Src = (Join-Path $repo 'install\Install-RemoteStack.ps1'); Dst = 'Install-RemoteStack.ps1' },
    @{ Src = (Join-Path $repo 'install\Install-Client.bat');      Dst = 'Install-Client.bat' },
    @{ Src = (Join-Path $repo 'install\Install-Server.bat');      Dst = 'Install-Server.bat' },
    @{ Src = (Join-Path $repo 'install\Uninstall-RemoteStack.ps1'); Dst = 'Uninstall-RemoteStack.ps1' },
    @{ Src = (Join-Path $repo 'install\Uninstall-RemoteStack.bat'); Dst = 'Uninstall-RemoteStack.bat' },
    @{ Src = (Join-Path $vendor 'rustdesk-setup.exe');            Dst = 'rustdesk-setup.exe' },
    @{ Src = $tsVendor;                                            Dst = (Split-Path $tsVendor -Leaf) }
)

if ($Profile -eq 'Server') {
    Assert-File (Join-Path $vendor 'rustdesk-server-windows-x86_64.zip')
    Assert-File (Join-Path $vendor 'nssm.exe')
    $files += @{ Src = (Join-Path $vendor 'rustdesk-server-windows-x86_64.zip'); Dst = 'rustdesk-server-windows-x86_64.zip' }
    $files += @{ Src = (Join-Path $vendor 'nssm.exe'); Dst = 'nssm.exe' }
}

New-Item -ItemType Directory -Path $stage -Force | Out-Null
foreach ($f in $files) {
    if (-not (Test-Path $f.Src)) { throw "нет файла: $($f.Src)" }
    Copy-Item -Path $f.Src -Destination (Join-Path $stage $f.Dst) -Force
}

if (Test-Path (Join-Path $repo 'README.md')) {
    Copy-Item (Join-Path $repo 'README.md') (Join-Path $stage 'README.md') -Force
}

# инструкция со скриншотами (открывается установщиком)
$helpSrc = Join-Path $repo 'install\help'
if (-not (Test-Path (Join-Path $helpSrc 'tailscale-help.html'))) {
    throw "нет инструкции: $helpSrc\tailscale-help.html"
}
$helpDst = Join-Path $stage 'help'
New-Item -ItemType Directory -Path $helpDst -Force | Out-Null
Copy-Item -Path (Join-Path $helpSrc '*') -Destination $helpDst -Recurse -Force

# ---------------------------------------------------------------- config
$cfg = @{ TailscaleAuthKey = ''; Hostname = ''; RendezvousServer = ''; RustDeskKey = '' }
if (Test-Path $ConfigPath) {
    $loaded = & $ConfigPath
    if ($loaded -is [hashtable] -or $loaded -is [System.Collections.Specialized.OrderedDictionary]) {
        foreach ($k in @('TailscaleAuthKey', 'Hostname', 'RendezvousServer', 'RustDeskKey')) {
            if ($loaded[$k]) { $cfg[$k] = [string]$loaded[$k] }
        }
        Write-Host "конфиг: $ConfigPath"
    } else {
        throw "config.ps1 должен возвращать хэш-таблицу @{ ... }"
    }
} else {
    Write-Host "конфиг не найден ($ConfigPath) — установщик спросит значения при запуске"
}

function Q([string]$s) { if ($null -eq $s) { return '' } return ($s -replace "'", "''") }
$cfgText = @"
@{
    TailscaleAuthKey = '$(Q $cfg.TailscaleAuthKey)'
    Hostname         = '$(Q $cfg.Hostname)'
    RendezvousServer = '$(Q $cfg.RendezvousServer)'
    RustDeskKey      = '$(Q $cfg.RustDeskKey)'
}
"@
[IO.File]::WriteAllText((Join-Path $stage 'config.ps1'), $cfgText, (New-Object Text.UTF8Encoding($true)))

# ---------------------------------------------------------------- payload
Write-Host "упаковка $Profile (это занимает 1-3 минуты)..."
if (Test-Path $zip) { Remove-Item $zip -Force }
Compress-Archive -Path (Join-Path $stage '*') -DestinationPath $zip -CompressionLevel Optimal
Write-Host ("payload: {0} МБ" -f [math]::Round((Get-Item $zip).Length / 1MB, 1))

# ---------------------------------------------------------------- launcher
$csc = "$env:WINDIR\Microsoft.NET\Framework64\v4.0.30319\csc.exe"
if (-not (Test-Path $csc)) { $csc = "$env:WINDIR\Microsoft.NET\Framework\v4.0.30319\csc.exe" }
if (-not (Test-Path $csc)) { throw 'не найден csc.exe (.NET Framework)' }

if (Test-Path $out) { Remove-Item $out -Force }

$ico = Join-Path $here 'app.ico'
$iconArg = @()
if (Test-Path $ico) { $iconArg = @("/win32icon:$ico") }

$launcherTmp = Join-Path $env:TEMP ('Launcher-' + [guid]::NewGuid().ToString('N') + '.cs')
$launcherSrc = [IO.File]::ReadAllText((Join-Path $here 'Launcher.cs'), [Text.Encoding]::UTF8)
if ($ExePassword) {
    $sha = [Security.Cryptography.SHA256]::Create()
    try {
        $bytes = [Text.Encoding]::UTF8.GetBytes($ExePassword)
        $hash = -join ($sha.ComputeHash($bytes) | ForEach-Object { $_.ToString('x2') })
    } finally { $sha.Dispose() }
    $launcherSrc = $launcherSrc.Replace('__PASSWORD_SHA256__', $hash)
    Write-Host 'пароль на запуск: включён'
} else {
    $launcherSrc = $launcherSrc.Replace('__PASSWORD_SHA256__', '')
    Write-Host 'пароль на запуск: выключен'
}
$defaultBat = if ($Profile -eq 'Server') { 'Install-Server.bat' } else { 'Install-Client.bat' }
$launcherSrc = $launcherSrc.Replace('__DEFAULT_BAT__', $defaultBat)
[IO.File]::WriteAllText($launcherTmp, $launcherSrc, (New-Object Text.UTF8Encoding($true)))

& $csc /nologo /target:winexe /optimize+ /codepage:65001 /out:"$out" @iconArg `
    /r:System.dll /r:System.Windows.Forms.dll /r:System.Drawing.dll `
    /r:System.IO.Compression.dll /r:System.IO.Compression.FileSystem.dll `
    /resource:"$zip",payload.zip $launcherTmp

if ($LASTEXITCODE -ne 0) { throw "csc завершился с кодом $LASTEXITCODE" }

Remove-Item $launcherTmp -Force -ErrorAction SilentlyContinue
Remove-Item $stage -Recurse -Force -ErrorAction SilentlyContinue
Remove-Item $zip -Force -ErrorAction SilentlyContinue

$e = Get-Item $out
Write-Host ("готово: {0} ({1} МБ)" -f $e.FullName, [math]::Round($e.Length / 1MB, 1))

if (-not $SkipSign) {
    $sign = Join-Path $here 'Sign-Exe.ps1'
    if (Test-Path $sign) {
        Write-Host 'подпись...'
        try { & $sign -Exe $out } catch { Write-Warning ("подпись не выполнена: " + $_.Exception.Message) }
    }
}
