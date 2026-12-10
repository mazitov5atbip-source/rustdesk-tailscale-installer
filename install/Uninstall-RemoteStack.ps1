#Requires -Version 5.1
<#
  Удаление стека RustDesk + Tailscale:
    - службы hbbs/hbbr и папка сервера (если ставились)
    - служба и программа RustDesk
    - правила брандмауэра
    - Tailscale (выход из tailnet + удаление)

  Запуск: Uninstall-RemoteStack.bat (сам запросит UAC)
  Без вопросов: powershell -ExecutionPolicy Bypass -File .\Uninstall-RemoteStack.ps1 -Force
#>
param([switch]$Force)

$ErrorActionPreference = 'Continue'
try { [Console]::OutputEncoding = [Text.Encoding]::UTF8 } catch {}

$log = Join-Path $PSScriptRoot 'uninstall.log'
function L($s) {
    $line = "{0}  {1}" -f (Get-Date -Format 'HH:mm:ss'), $s
    Write-Host $line
    Add-Content -Path $log -Value $line -Encoding UTF8
}
Set-Content -Path $log -Value ("start " + (Get-Date -Format s)) -Encoding UTF8

$id = [Security.Principal.WindowsIdentity]::GetCurrent()
if (-not ([Security.Principal.WindowsPrincipal]$id).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
    Write-Host 'Нужны права администратора.' -ForegroundColor Red
    exit 1
}

L ("host: " + $env:COMPUTERNAME)

if (-not $Force) {
    Write-Host ''
    Write-Host 'Будет удалено:' -ForegroundColor Yellow
    Write-Host '  - RustDesk (служба + программа)'
    Write-Host '  - RustDesk Server hbbs/hbbr (если ставились)'
    Write-Host '  - правила брандмауэра'
    Write-Host '  - Tailscale (выход из tailnet + удаление)'
    Write-Host ''
    $answer = Read-Host 'Напишите yes для продолжения'
    if ($answer -ne 'yes') { L 'отменено пользователем'; exit 0 }
}

function Run-Tool {
    param([string]$File, [string]$ArgList, [int]$TimeoutSec = 180)
    try {
        $p = Start-Process -FilePath $File -ArgumentList $ArgList -PassThru
        $deadline = (Get-Date).AddSeconds($TimeoutSec)
        while (-not $p.HasExited -and (Get-Date) -lt $deadline) { Start-Sleep -Seconds 2 }
        if (-not $p.HasExited) { try { $p.Kill() } catch {}; return 'timeout' }
        return ("exit=" + $p.ExitCode)
    } catch { return ("error: " + $_.Exception.Message) }
}

# ---------------------------------------------------------------- 1. RustDesk Server
$nssm = Join-Path $PSScriptRoot 'nssm.exe'
foreach ($svc in @('hbbs', 'hbbr')) {
    if (Get-Service $svc -ErrorAction SilentlyContinue) {
        if (Test-Path $nssm) {
            L ("{0}: nssm stop/remove" -f $svc)
            & $nssm stop $svc 2>$null | Out-Null
            Start-Sleep -Seconds 1
            & $nssm remove $svc confirm 2>$null | Out-Null
        }
        Start-Sleep -Seconds 2
        if (Get-Service $svc -ErrorAction SilentlyContinue) {
            L ("{0}: sc delete" -f $svc)
            sc.exe delete $svc | Out-Null
        }
    }
}
$serverDir = Join-Path $env:ProgramData 'RustDeskServer'
if (Test-Path $serverDir) {
    Remove-Item $serverDir -Recurse -Force -ErrorAction SilentlyContinue
    L 'папка сервера удалена'
}

# ---------------------------------------------------------------- 2. RustDesk
$rd = "$env:ProgramFiles\RustDesk\rustdesk.exe"
if (Test-Path $rd) {
    Get-Process RustDesk -ErrorAction SilentlyContinue | Stop-Process -Force -ErrorAction SilentlyContinue
    Start-Sleep -Seconds 2
    L 'RustDesk: удаление (--uninstall, до 3 минут)'
    L ("  " + (Run-Tool $rd '--uninstall' 180))
    Start-Sleep -Seconds 3
} else {
    L 'RustDesk: не установлен'
}
if (Get-Service rustdesk -ErrorAction SilentlyContinue) {
    try { Stop-Service rustdesk -Force -ErrorAction SilentlyContinue; sc.exe delete rustdesk | Out-Null; L 'служба rustdesk удалена' }
    catch { L ("служба rustdesk: " + $_.Exception.Message) }
}

# ---------------------------------------------------------------- 3. брандмауэр
foreach ($name in @(
    'RustDesk Direct IP TCP', 'RustDesk Direct IP UDP',
    'RustDesk Server hbbs TCP', 'RustDesk Server hbbs UDP', 'RustDesk Server hbbr TCP'
)) {
    $rule = Get-NetFirewallRule -DisplayName $name -ErrorAction SilentlyContinue
    if ($rule) {
        try { $rule | Remove-NetFirewallRule -ErrorAction Stop; L "правило удалено: $name" }
        catch { L ("правило $name : " + $_.Exception.Message) }
    }
}

# ---------------------------------------------------------------- 4. Tailscale
$ts = "$env:ProgramFiles\Tailscale\tailscale.exe"
if (Test-Path $ts) {
    L ("tailscale logout: " + (Run-Tool $ts 'logout' 60))
}

$uninstallKeys = @(
    'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*',
    'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\*'
)
$tsEntry = Get-ItemProperty $uninstallKeys -ErrorAction SilentlyContinue |
    Where-Object { $_.DisplayName -eq 'Tailscale' -and $_.UninstallString -match '/X\{' } |
    Select-Object -First 1

if ($tsEntry) {
    $guid = [regex]::Match($tsEntry.UninstallString, '\{[0-9A-Fa-f\-]{36}\}').Value
    if ($guid) {
        L "Tailscale: msiexec /x $guid /qn (до 5 минут)"
        L ("  " + (Run-Tool 'msiexec.exe' "/x $guid /qn /norestart" 300))
    }
} else {
    $quiet = Get-ItemProperty $uninstallKeys -ErrorAction SilentlyContinue |
        Where-Object { $_.DisplayName -eq 'Tailscale' -and $_.QuietUninstallString } |
        Select-Object -First 1
    if ($quiet) {
        L 'Tailscale: запуск QuietUninstallString'
        L ("  " + (Run-Tool 'cmd.exe' ('/c "' + $quiet.QuietUninstallString + '"') 300))
    } else {
        L 'Tailscale: установщик не найден, пропускаю'
    }
}

# ---------------------------------------------------------------- 5. итог
$left = @()
if (Get-Service rustdesk -ErrorAction SilentlyContinue) { $left += 'служба rustdesk' }
if (Get-Service hbbs -ErrorAction SilentlyContinue) { $left += 'служба hbbs' }
if (Get-Service hbbr -ErrorAction SilentlyContinue) { $left += 'служба hbbr' }
if (Test-Path $rd) { $left += 'папка RustDesk' }
if (Test-Path $serverDir) { $left += 'папка сервера' }
if (Test-Path "$env:ProgramFiles\Tailscale\tailscale.exe") { $left += 'Tailscale' }
if (Get-NetFirewallRule -DisplayName 'RustDesk*' -ErrorAction SilentlyContinue) { $left += 'правила брандмауэра' }

if ($left.Count -eq 0) { L 'готово: всё удалено' }
else { L ('осталось: ' + ($left -join ', ')) }
L 'done'
