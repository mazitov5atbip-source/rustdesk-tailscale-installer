#Requires -Version 5.1
<#
.SYNOPSIS
    Установка удалённого доступа: Tailscale + RustDesk.
    Два режима:
      Client  - обычный ПК: Tailscale, RustDesk, служба, пароль, доступ по IP,
                подключение к своему RustDesk-серверу.
      Server  - ПК-сервер: Tailscale, RustDesk, hbbs/hbbr службами,
                этот же ПК становится RustDesk-сервером.

.DESCRIPTION
    Запускать ОТ ИМЕНИ АДМИНИСТРАТОРА (батники сами запрашивают UAC).
    Настройки можно передать параметрами или файлом config.ps1
    (см. config.example.ps1 в корне проекта).

    Все компоненты (Tailscale, RustDesk, RustDesk Server, NSSM) уже лежат
    рядом со скриптом или внутри EXE. Во время установки ничего не скачивается.

.PARAMETER Mode
    Client (по умолчанию) или Server.

.PARAMETER TailscaleAuthKey
    Ключ tskey-auth-... из admin console Tailscale.
    Если не указан, установщик предложит создать аккаунт и откроет
    инструкцию со скриншотами (help\tailscale-help.html).

.PARAMETER RustDeskPassword
    Постоянный пароль RustDesk (только Client). Если не указан — спросит.

.PARAMETER Hostname
    Имя машины в tailnet. По умолчанию — имя компьютера.

.PARAMETER RendezvousServer
    Адрес RustDesk-сервера (Tailscale IP, LAN IP или DNS-имя).
    В режиме Server определяется автоматически.

.PARAMETER RustDeskKey
    Публичный ключ сервера (id_ed25519.pub).

.PARAMETER ConfigPath
    Путь к config.ps1, который возвращает хэш-таблицу настроек.

.EXAMPLE
    .\Install-RemoteStack.ps1 -Mode Client -ConfigPath .\config.ps1
#>
[CmdletBinding()]
param(
    [ValidateSet('Client', 'Server')]
    [string]$Mode = 'Client',
    [string]$TailscaleAuthKey,
    [string]$RustDeskPassword,
    [string]$Hostname,
    [string]$RendezvousServer,
    [string]$RustDeskKey,
    [string]$ConfigPath,
    [switch]$NoCustomServer,
    [switch]$EnableRdp,
    [switch]$NoTailscale,
    [switch]$NoRustDesk,
    [switch]$NoBrowser,
    [switch]$Force
)

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
try { [Console]::OutputEncoding = [Text.Encoding]::UTF8 } catch {}
try { [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12 } catch {}

# ---------------------------------------------------------------- конфиг
if ($ConfigPath -and (Test-Path $ConfigPath)) {
    try {
        $cfg = & $ConfigPath
        if ($cfg -is [hashtable]) {
            if (-not $TailscaleAuthKey -and $cfg.TailscaleAuthKey) { $TailscaleAuthKey = [string]$cfg.TailscaleAuthKey }
            if (-not $Hostname         -and $cfg.Hostname)         { $Hostname         = [string]$cfg.Hostname }
            if (-not $RendezvousServer -and $cfg.RendezvousServer) { $RendezvousServer = [string]$cfg.RendezvousServer }
            if (-not $RustDeskKey      -and $cfg.RustDeskKey)      { $RustDeskKey      = [string]$cfg.RustDeskKey }
        }
    } catch {
        Write-Host ("   [!]  не удалось прочитать конфиг {0}: {1}" -f $ConfigPath, $_.Exception.Message) -ForegroundColor Yellow
    }
}

$RendezvousServer = ($RendezvousServer -replace '^https?://', '').Trim()
if ($RendezvousServer -match '^(.+?):\d+$') { $RendezvousServer = $Matches[1] }

$LogFile = Join-Path $PSScriptRoot ("install-{0}.log" -f $env:COMPUTERNAME)
$HelpFile = Join-Path $PSScriptRoot 'help\tailscale-help.html'
$passwordState = 'не задан'
$rdIdFinal = ''
$tsIp = ''
$serverDir = Join-Path $env:ProgramData 'RustDeskServer'
$serverAddr = $RendezvousServer
$serverKeyOut = $RustDeskKey
try { Start-Transcript -Path $LogFile -Append | Out-Null } catch {}

function Step($t) { Write-Host "`n== $t" -ForegroundColor Cyan }
function Ok($t)   { Write-Host "   [OK] $t"   -ForegroundColor Green }
function Warn($t) { Write-Host "   [!]  $t"   -ForegroundColor Yellow }
function Die($t)  { Write-Host "   [X]  $t"   -ForegroundColor Red; Stop-Transcript | Out-Null; exit 1 }

function Test-Admin {
    $id = [Security.Principal.WindowsIdentity]::GetCurrent()
    ([Security.Principal.WindowsPrincipal]$id).IsInRole(
        [Security.Principal.WindowsBuiltInRole]::Administrator)
}

function Wait-Proc {
    param($Proc, [int]$TimeoutSec = 300)
    $deadline = (Get-Date).AddSeconds($TimeoutSec)
    $tick = 0
    while (-not $Proc.HasExited -and (Get-Date) -lt $deadline) {
        Start-Sleep -Seconds 2
        $tick++
        if ($tick % 15 -eq 0) { Write-Host -NoNewline '.' }
    }
    if ($Proc.HasExited) { return $true }
    try { $Proc.Kill() } catch {}
    Write-Host ''
    return $false
}

function Read-PlainSecret {
    param([string]$Prompt)
    $sec = Read-Host $Prompt -AsSecureString
    $bstr = [Runtime.InteropServices.Marshal]::SecureStringToBSTR($sec)
    try { return [Runtime.InteropServices.Marshal]::PtrToStringBSTR($bstr) }
    finally { [Runtime.InteropServices.Marshal]::ZeroFreeBSTR($bstr) }
}

# direct-server = 'Y' — галочка "Разрешить доступ по IP"
function Set-DirectServer {
    param([string]$Path)
    $dir = Split-Path $Path -Parent
    if (-not (Test-Path $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
    $lines = @()
    if (Test-Path $Path) { $lines = @(Get-Content $Path) }
    $lines = @($lines | Where-Object { $_ -notmatch '^\s*direct-server\s*=' })
    if (-not ($lines -contains '[options]')) { $lines += ''; $lines += '[options]' }
    $idx  = [Array]::IndexOf($lines, '[options]')
    $head = @($lines[0..$idx])
    $tail = @()
    if ($idx -lt ($lines.Count - 1)) { $tail = @($lines[($idx + 1)..($lines.Count - 1)]) }
    $lines = @($head) + "direct-server = 'Y'" + @($tail)
    [IO.File]::WriteAllLines($Path, [string[]]$lines, (New-Object Text.UTF8Encoding($false)))
}

# Ставит/заменяет ключ в TOML: пустая Section = верхний уровень
function Set-TomlValue {
    param($Lines, [string]$Name, [string]$Value, [string]$Section = '')

    $start = 0
    $end = $Lines.Count

    if ($Section) {
        $s = -1
        for ($i = 0; $i -lt $Lines.Count; $i++) {
            if ($Lines[$i] -match ('^\s*\[' + [regex]::Escape($Section) + '\]\s*$')) { $s = $i; break }
        }
        if ($s -lt 0) {
            if ($Lines.Count -gt 0 -and $Lines[$Lines.Count - 1].Trim() -ne '') { $Lines.Add('') }
            $Lines.Add('[' + $Section + ']')
            $s = $Lines.Count - 1
        }
        $start = $s + 1
        $end = $Lines.Count
        for ($i = $start; $i -lt $Lines.Count; $i++) {
            if ($Lines[$i] -match '^\s*\[') { $end = $i; break }
        }
    } else {
        for ($i = 0; $i -lt $Lines.Count; $i++) {
            if ($Lines[$i] -match '^\s*\[') { $end = $i; break }
        }
    }

    for ($i = $start; $i -lt $end; $i++) {
        if ($Lines[$i] -match ('^\s*' + [regex]::Escape($Name) + '\s*=')) {
            $Lines[$i] = "$Name = '$Value'"
            return
        }
    }
    $Lines.Insert($end, "$Name = '$Value'")
}

# Переключает RustDesk на свой ID/relay-сервер (hbbs/hbbr)
function Set-RustDeskServer {
    param([string]$Path, [string]$Server, [string]$Key)

    $dir = Split-Path $Path -Parent
    if (-not (Test-Path $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }

    $lines = New-Object System.Collections.Generic.List[string]
    if (Test-Path $Path) { foreach ($l in (Get-Content $Path)) { $lines.Add($l) } }

    $idAddr = '{0}:21116' -f $Server
    $relay  = '{0}:21117' -f $Server

    Set-TomlValue -Lines $lines -Name 'rendezvous_server'        -Value $idAddr
    Set-TomlValue -Lines $lines -Name 'custom-rendezvous-server' -Value $idAddr -Section 'options'
    Set-TomlValue -Lines $lines -Name 'relay-server'             -Value $relay  -Section 'options'
    if ($Key) { Set-TomlValue -Lines $lines -Name 'key' -Value $Key -Section 'options' }

    [IO.File]::WriteAllLines($Path, [string[]]$lines, (New-Object Text.UTF8Encoding($false)))
}

function Get-BundledFile {
    param([string]$Name)
    $local = Join-Path $PSScriptRoot $Name
    if (Test-Path $local) { return $local }
    $vendor = Join-Path (Split-Path $PSScriptRoot -Parent) ('vendor\' + $Name)
    if (Test-Path $vendor) { return $vendor }
    return ''
}

# ID через CLI с таймаутом: GUI-процесс может не завершиться сам
function Get-RdId {
    $tmp = [IO.Path]::GetTempFileName()
    try {
        $p = Start-Process -FilePath $rdExe -ArgumentList '--get-id' -PassThru -WindowStyle Hidden -RedirectStandardOutput $tmp
        if (-not $p.WaitForExit(15000)) { try { $p.Kill() } catch {} }
        $out = Get-Content $tmp -Raw -ErrorAction SilentlyContinue
        if ($out) { return $out.Trim() }
        return ''
    } catch {
        return ''
    } finally {
        Remove-Item $tmp -Force -ErrorAction SilentlyContinue
    }
}

function Wait-ServiceState {
    param([string]$Name, [string]$Desired = 'Running', [int]$TimeoutSec = 120)
    $deadline = (Get-Date).AddSeconds($TimeoutSec)
    while ((Get-Date) -lt $deadline) {
        $svc = Get-Service -Name $Name -ErrorAction SilentlyContinue
        if ($svc -and $svc.Status -eq $Desired) { return $true }
        Start-Sleep -Seconds 2
    }
    return $false
}

# Вызов rustdesk.exe с таймаутом: CLI может «зависнуть», если рядом работает UI
function Invoke-RdCli {
    param([string]$Arguments, [int]$TimeoutSec = 40)
    try {
        $p = Start-Process -FilePath $rdExe -ArgumentList $Arguments -PassThru -WindowStyle Hidden
        if (-not $p.WaitForExit($TimeoutSec * 1000)) {
            try { $p.Kill() } catch {}
            return $false
        }
        return ($p.ExitCode -eq 0)
    } catch {
        return $false
    }
}

function Get-LanIPv4 {
    try {
        $cfg = Get-NetIPConfiguration -ErrorAction SilentlyContinue |
            Where-Object { $_.IPv4DefaultGateway -and $_.IPv4Address } |
            Select-Object -First 1
        if ($cfg) { return ($cfg.IPv4Address | Select-Object -First 1).IPAddress }
    } catch {}
    return ''
}

function Open-Url {
    param([string]$Url)
    if ($NoBrowser) {
        Write-Host "   ссылка: $Url" -ForegroundColor Gray
        return $false
    }
    try {
        Start-Process $Url | Out-Null
        return $true
    } catch {
        Warn "не удалось открыть браузер: $($_.Exception.Message)"
        Write-Host "   откройте вручную: $Url" -ForegroundColor Yellow
        return $false
    }
}

function Show-TailscaleHelp {
    if (-not (Test-Path $script:HelpFile)) {
        Warn 'инструкция help\tailscale-help.html не найдена'
        return
    }
    if ($NoBrowser) {
        Ok "инструкция: $script:HelpFile"
        return
    }
    try {
        Start-Process $script:HelpFile | Out-Null
        Ok 'открыл инструкцию со скриншотами'
    } catch {
        Warn "не удалось открыть инструкцию: $script:HelpFile"
    }
}

# Мастер для тех, у кого ещё нет аккаунта Tailscale
function Start-TailscaleAccountWizard {
    Write-Host ''
    Write-Host '   ── Создание аккаунта и ключа Tailscale ──' -ForegroundColor Cyan
    Write-Host '   1. Откроется сайт Tailscale. Войдите через Google, Microsoft, GitHub или Apple.'
    Write-Host '   2. Если аккаунта нет, он создастся автоматически при первом входе.'
    Write-Host '   3. В админке: Settings -> Keys -> Generate auth key...'
    Write-Host '   4. Reusable: ON, затем Generate key и скопируйте ключ tskey-auth-...'
    Write-Host ''
    Show-TailscaleHelp
    if (Open-Url 'https://login.tailscale.com/start') {
        Ok 'открыл страницу входа Tailscale'
    }
    Write-Host ''
    Read-Host '   Нажмите Enter, когда войдёте в аккаунт' | Out-Null
    if (Open-Url 'https://login.tailscale.com/admin/settings/keys') {
        Ok 'открыл страницу ключей'
    }
    Write-Host '   Инструкция со скриншотами: help\tailscale-help.html' -ForegroundColor DarkGray
}

# ---------------------------------------------------------------- 0. проверки
Step 'Проверка окружения'
if (-not (Test-Admin)) { Die 'Запустите от имени администратора (или через .bat).' }
if (-not $Hostname) { $Hostname = $env:COMPUTERNAME }
Ok "режим: $Mode"
Ok "ПК: $env:COMPUTERNAME, tailnet-имя: $Hostname"
Ok "ОС: $((Get-CimInstance Win32_OperatingSystem).Caption)"

# ---------------------------------------------------------------- 1. Tailscale
if (-not $NoTailscale) {
    Step 'Tailscale'

    $tsExe = "$env:ProgramFiles\Tailscale\tailscale.exe"
    if (-not (Test-Path $tsExe)) {
        $tsMsi   = Get-BundledFile 'tailscale-setup.msi'
        $tsSetup = Get-BundledFile 'tailscale-setup.exe'
        if (-not $tsMsi -and -not $tsSetup) {
            Die 'Не найден tailscale-setup.msi/exe рядом со скриптом. Запустите полный установщик (EXE).'
        }
        if ($tsMsi) {
            Write-Host '   установка из локального tailscale-setup.msi (до 10 минут)...'
            $tsInst = Start-Process -FilePath 'msiexec.exe' -PassThru `
                -ArgumentList @('/i', ('"' + $tsMsi + '"'), '/qn', '/norestart')
            if (-not (Wait-Proc $tsInst 600)) { Warn 'Установщик Tailscale не завершился за 10 минут — остановлен' }
            else { Write-Host ''; Ok ("msiexec код " + $tsInst.ExitCode) }
        } else {
            Write-Host '   установка из локального tailscale-setup.exe (silent)...'
            $tsInst = Start-Process -FilePath $tsSetup -ArgumentList '/quiet', '/norestart' -PassThru
            if (-not (Wait-Proc $tsInst 600)) { Warn 'Установщик Tailscale не завершился за 10 минут — остановлен' }
            else { Write-Host '' }
        }
        Start-Sleep -Seconds 3
        if (-not (Wait-ServiceState -Name 'Tailscale' -TimeoutSec 120)) {
            Die 'Служба Tailscale не поднялась. Проверьте установку вручную.'
        }
        Ok 'Tailscale установлен'
    } else {
        Ok 'Tailscale уже установлен'
    }

    $state = ''
    try {
        $json = & $tsExe status --json 2>$null | ConvertFrom-Json
        $state = $json.BackendState
    } catch { $state = 'Unknown' }

    if ($state -ne 'Running' -or $Force) {
        if (-not $TailscaleAuthKey) {
            Write-Host ''
            if ($Mode -eq 'Server') {
                Write-Host '   Для сервера нужен ключ доступа Tailscale.' -ForegroundColor Yellow
                $hasAccount = Read-Host '   У вас уже есть аккаунт Tailscale? (y/n)'
                if ($hasAccount -notmatch '^(y|Y|д|Д)') {
                    Start-TailscaleAccountWizard
                } else {
                    Write-Host '   Где взять ключ: Settings -> Keys -> Generate auth key...' -ForegroundColor Yellow
                    $openKeys = Read-Host '   Открыть инструкцию и страницу ключей? (y/n)'
                    if ($openKeys -match '^(y|Y|д|Д)') {
                        Show-TailscaleHelp
                        if (Open-Url 'https://login.tailscale.com/admin/settings/keys') {
                            Ok 'открыл страницу ключей'
                        }
                    }
                }
            } else {
                Write-Host '   Нужен auth key от владельца tailnet.' -ForegroundColor Yellow
                Write-Host '   Если аккаунта нет: создайте его на сайте Tailscale или попросите ключ у администратора.' -ForegroundColor Yellow
                $openKeys = Read-Host '   Открыть инструкцию и страницу ключей? (y/n)'
                if ($openKeys -match '^(y|Y|д|Д)') {
                    Show-TailscaleHelp
                    if (Open-Url 'https://login.tailscale.com/admin/settings/keys') {
                        Ok 'открыл страницу ключей'
                    }
                }
            }
            while ($true) {
                $TailscaleAuthKey = (Read-Host '   Вставьте tskey-auth-...').Trim()
                if ($TailscaleAuthKey -match '^tskey-auth-') { break }
                Warn 'Ключ должен начинаться с tskey-auth-... Попробуйте ещё раз.'
            }
        }
        if ($TailscaleAuthKey -notmatch '^tskey-auth-') { Die 'Ключ не похож на tskey-auth-...' }

        Write-Host '   авторизация в tailnet (до 3 минут)...'
        $tsUpLog = Join-Path $env:TEMP 'ts-up.log'
        $tsUp = Start-Process -FilePath $tsExe -PassThru -WindowStyle Hidden -RedirectStandardOutput $tsUpLog `
            -ArgumentList @('up', "--auth-key=$TailscaleAuthKey", "--hostname=$Hostname",
                            '--accept-routes', '--accept-dns', '--unattended', '--reset')
        if (-not $tsUp.WaitForExit(180000)) { try { $tsUp.Kill() } catch {}; Warn 'tailscale up не завершился за 3 минуты' }
        Get-Content $tsUpLog -ErrorAction SilentlyContinue | Where-Object { $_ } | Write-Host
        Start-Sleep -Seconds 5
        $state = (& $tsExe status --json 2>$null | ConvertFrom-Json).BackendState
        if ($state -ne 'Running') { Die "Tailscale не авторизовался (state=$state). Проверьте ключ." }
        Ok 'Авторизация выполнена'
    } else {
        Ok 'Tailscale уже подключён'
    }

    $tsIp = (& $tsExe ip -4 2>$null | Select-Object -First 1)
    if ($tsIp) { Ok "Tailscale IP: $tsIp" } else { Warn 'Tailscale IP не получен' }
} else {
    Step 'Tailscale: пропущено (-NoTailscale)'
}

# ---------------------------------------------------------------- 2. сервер hbbs/hbbr
if ($Mode -eq 'Server') {
    Step 'RustDesk Server (hbbs + hbbr)'

    $serverAddr = if ($tsIp) { $tsIp } else { Get-LanIPv4 }
    if (-not $serverAddr) { Die 'Не удалось определить адрес сервера (нет Tailscale IP и LAN IP).' }
    if (-not $tsIp) { Warn 'Tailscale IP не получен: клиенты смогут подключиться только из локальной сети' }
    Ok "адрес сервера: $serverAddr"

    New-Item -ItemType Directory -Path $serverDir -Force | Out-Null

    # бинарники сервера (уже внутри установщика)
    $srvZip = Get-BundledFile 'rustdesk-server-windows-x86_64.zip'
    if (-not $srvZip) {
        Die 'Не найден rustdesk-server-windows-x86_64.zip. Запустите полный Server-установщик (EXE).'
    }
    $tmpDir = Join-Path $env:TEMP ('rds-' + [guid]::NewGuid().ToString('N'))
    try {
        Expand-Archive -Path $srvZip -DestinationPath $tmpDir -Force
        foreach ($exe in @('hbbs.exe', 'hbbr.exe')) {
            $found = Get-ChildItem $tmpDir -Recurse -Filter $exe -ErrorAction SilentlyContinue | Select-Object -First 1
            if (-not $found) { throw "в архиве сервера нет $exe" }
            Copy-Item $found.FullName (Join-Path $serverDir $exe) -Force
        }
    } finally {
        Remove-Item $tmpDir -Recurse -Force -ErrorAction SilentlyContinue
    }
    Ok "файлы сервера: $serverDir"

    # nssm (уже внутри установщика)
    $nssm = Get-BundledFile 'nssm.exe'
    if (-not $nssm) {
        Die 'Не найден nssm.exe. Запустите полный Server-установщик (EXE).'
    }

    function Remove-ServerService {
        param([string]$Name)
        if (-not (Get-Service $Name -ErrorAction SilentlyContinue)) { return }
        & $nssm stop $Name 2>$null | Out-Null
        Start-Sleep -Seconds 1
        & $nssm remove $Name confirm 2>$null | Out-Null
        for ($i = 0; $i -lt 15 -and (Get-Service $Name -ErrorAction SilentlyContinue); $i++) {
            Start-Sleep -Seconds 1
        }
        if (Get-Service $Name -ErrorAction SilentlyContinue) {
            sc.exe delete $Name | Out-Null
            for ($i = 0; $i -lt 15 -and (Get-Service $Name -ErrorAction SilentlyContinue); $i++) {
                Start-Sleep -Seconds 1
            }
        }
    }

    function Install-ServerService {
        param([string]$Name, [string]$Exe, [string]$Params, [string]$Display)
        & $nssm install $Name $Exe | Out-Null
        if ($LASTEXITCODE -ne 0) { throw "nssm install $Name (код $LASTEXITCODE)" }
        & $nssm set $Name AppDirectory $serverDir | Out-Null
        if ($Params) { & $nssm set $Name AppParameters $Params | Out-Null }
        & $nssm set $Name Start SERVICE_AUTO_START | Out-Null
        & $nssm set $Name DisplayName $Display | Out-Null
        & $nssm set $Name AppExit Default Restart | Out-Null
        & $nssm set $Name AppRestartDelay 5000 | Out-Null
        & $nssm set $Name AppStdout (Join-Path $serverDir "$Name.log") | Out-Null
        & $nssm set $Name AppStderr (Join-Path $serverDir "$Name.err.log") | Out-Null
        & $nssm start $Name | Out-Null
    }

    # переустанавливаем службы, чтобы параметры точно совпали
    Remove-ServerService 'hbbs'
    Remove-ServerService 'hbbr'
    Install-ServerService -Name 'hbbs' -Exe (Join-Path $serverDir 'hbbs.exe') `
        -Params "-r ${serverAddr}:21117" -Display 'RustDesk ID Server (hbbs)'
    Start-Sleep -Seconds 2
    Install-ServerService -Name 'hbbr' -Exe (Join-Path $serverDir 'hbbr.exe') `
        -Params '' -Display 'RustDesk Relay Server (hbbr)'

    if (Wait-ServiceState -Name 'hbbs' -TimeoutSec 60) { Ok 'служба hbbs запущена' }
    else { Warn 'служба hbbs не запустилась — смотрите hbbs.err.log' }
    if (Wait-ServiceState -Name 'hbbr' -TimeoutSec 60) { Ok 'служба hbbr запущена' }
    else { Warn 'служба hbbr не запустилась — смотрите hbbr.err.log' }

    # ключ генерируется hbbs при первом старте
    $pubFile = Join-Path $serverDir 'id_ed25519.pub'
    for ($i = 0; $i -lt 45 -and -not (Test-Path $pubFile); $i++) { Start-Sleep -Seconds 1 }
    if (Test-Path $pubFile) {
        $serverKeyOut = (Get-Content $pubFile -Raw).Trim()
        Ok "публичный ключ: $serverKeyOut"
    } else {
        Warn 'ключ id_ed25519.pub не появился — проверьте hbbs.err.log'
    }

    # брандмауэр сервера
    $rules = @(
        @{ Name = 'RustDesk Server hbbs TCP'; Proto = 'TCP'; Ports = '21115,21116,21118,21119' },
        @{ Name = 'RustDesk Server hbbs UDP'; Proto = 'UDP'; Ports = '21116' },
        @{ Name = 'RustDesk Server hbbr TCP'; Proto = 'TCP'; Ports = '21117' }
    )
    foreach ($r in $rules) {
        if (-not (Get-NetFirewallRule -DisplayName $r.Name -ErrorAction SilentlyContinue)) {
            New-NetFirewallRule -DisplayName $r.Name -Direction Inbound -Protocol $r.Proto `
                -LocalPort $r.Ports -Action Allow -Profile Any | Out-Null
            Ok "правило брандмауэра: $($r.Name)"
        }
    }

    $listen = (Get-NetTCPConnection -LocalPort 21116 -State Listen -ErrorAction SilentlyContinue | Measure-Object).Count
    if ($listen -gt 0) { Ok 'hbbs слушает 21116' } else { Warn 'порт 21116 не слушается' }
}

# ---------------------------------------------------------------- 3. RustDesk
$rdExe = "$env:ProgramFiles\RustDesk\rustdesk.exe"

if (-not $NoRustDesk) {
    Step 'RustDesk'

    if (-not (Test-Path $rdExe)) {
        $rdSetup = Get-BundledFile 'rustdesk-setup.exe'
        if (-not $rdSetup) {
            Die 'Не найден rustdesk-setup.exe. Запустите полный установщик (EXE).'
        }
        Ok 'использую локальный rustdesk-setup.exe'

        Write-Host '   запуск установщика (до 5 минут)...'
        $inst = Start-Process -FilePath $rdSetup -ArgumentList '--silent-install' -PassThru
        if (Wait-Proc $inst 300) {
            Write-Host ''
            Ok ("установщик завершился, код " + $inst.ExitCode)
        } else {
            Warn 'Установщик не завершился за 5 минут — остановлен'
        }
        Start-Sleep -Seconds 5

        if (-not (Test-Path $rdExe)) {
            Warn 'rustdesk.exe не появился — вторая попытка (/S)'
            $inst2 = Start-Process -FilePath $rdSetup -ArgumentList '/S' -PassThru
            if (-not (Wait-Proc $inst2 180)) { Warn 'И вторая попытка не завершилась' } else { Write-Host '' }
            Start-Sleep -Seconds 5
        }

        if (-not (Test-Path $rdExe)) {
            Die 'RustDesk не установился. Запустите rustdesk-setup.exe вручную и повторите.'
        }
        Ok 'RustDesk установлен'
    } else {
        Ok 'RustDesk уже установлен'
    }

    if ($Mode -eq 'Client') {
        if (-not (Get-Service rustdesk -ErrorAction SilentlyContinue)) {
            Get-Process RustDesk -ErrorAction SilentlyContinue | Stop-Process -Force -ErrorAction SilentlyContinue
            Start-Sleep -Seconds 2
            Write-Host '   установка службы...'
            if (Invoke-RdCli '--install-service' 90) { Ok 'Служба установлена' }
            else { Warn 'Не удалось установить службу через CLI — включите вручную: Настройки -> Общие' }
        } else {
            Ok 'Служба уже установлена'
        }
        if (Wait-ServiceState -Name 'rustdesk' -TimeoutSec 60) { Ok 'Служба rustdesk запущена' }
        else { Warn 'Служба rustdesk не в состоянии Running' }

        if (-not $RustDeskPassword) {
            while ($true) {
                $p1 = Read-PlainSecret '   Постоянный пароль RustDesk (Enter — задать позже):'
                if (-not $p1) { break }
                if ($p1.Length -lt 8) {
                    Warn 'Короче 8 символов — слишком слабо. Попробуйте снова.'
                    continue
                }
                $p2 = Read-PlainSecret '   Повторите пароль:'
                if ($p1 -ceq $p2) { $RustDeskPassword = $p1; break }
                Warn 'Пароли не совпали. Попробуйте снова.'
            }
        }
        if ($RustDeskPassword) {
            $argLine = '--password "' + $RustDeskPassword.Replace('"', '\"') + '"'
            $pwFile = Join-Path $env:APPDATA 'RustDesk\config\RustDesk.toml'
            $before = ''
            if (Test-Path $pwFile) { $before = (Get-Content $pwFile | Where-Object { $_ -match '^password\s*=' }) -join '' }
            if (Invoke-RdCli $argLine 30) {
                Start-Sleep -Seconds 3
                $after = ''
                if (Test-Path $pwFile) { $after = (Get-Content $pwFile | Where-Object { $_ -match '^password\s*=' }) -join '' }
                if ($after -and $after -ne $before) { Ok 'Постоянный пароль задан'; $passwordState = 'задан (подтверждён)' }
                else {
                    Warn 'CLI вернул успех, но пароль не сохранился — задайте вручную: Настройки -> Безопасность'
                    $passwordState = 'не подтверждён (задайте в UI)'
                }
            } else {
                Warn 'Не удалось задать пароль через CLI. Задайте вручную: Настройки -> Безопасность'
                $passwordState = 'не подтверждён (задайте в UI)'
            }
        } else {
            Warn 'Пароль не задан — задайте вручную в интерфейсе RustDesk'
            $passwordState = 'не задан'
        }
    }
} else {
    Step 'RustDesk: пропущено (-NoRustDesk)'
}

# ---------------------------------------------------------------- 4. настройка клиента RustDesk
if (-not $NoRustDesk) {
    if ($Mode -eq 'Server') {
        Step 'RustDesk: подключение к локальному серверу'
        if (-not $serverKeyOut) { Warn 'Ключ сервера неизвестен — RustDesk может не подключиться' }
        $cfgPaths = @((Join-Path $env:APPDATA 'RustDesk\config\RustDesk2.toml'))
        foreach ($p in @(
            'C:\Windows\System32\config\systemprofile\AppData\Roaming\RustDesk\config\RustDesk2.toml',
            'C:\Windows\ServiceProfiles\LocalService\AppData\Roaming\RustDesk\config\RustDesk2.toml'
        )) {
            if (Test-Path (Split-Path $p -Parent)) { $cfgPaths += $p }
        }
        foreach ($cfg in $cfgPaths) {
            try {
                Set-RustDeskServer -Path $cfg -Server $serverAddr -Key $serverKeyOut
                Ok "конфиг: $cfg"
            } catch { Warn "не удалось обновить $cfg : $($_.Exception.Message)" }
        }
    } elseif ($Mode -eq 'Client') {
        Step 'RustDesk: свой сервер'
        if (-not $NoCustomServer) {
            if (-not $RendezvousServer) {
                $RendezvousServer = (Read-Host '   Адрес RustDesk-сервера (100.x.x.x / IP / DNS)').Trim()
            }
            if (-not $RustDeskKey) {
                $RustDeskKey = (Read-Host '   Публичный ключ сервера (id_ed25519.pub)').Trim()
            }
            if (-not $RendezvousServer) { Die 'Не задан адрес RustDesk-сервера.' }
            if (-not $RustDeskKey) { Die 'Не задан публичный ключ сервера (RustDeskKey).' }
        }

        $cfgPaths = @((Join-Path $env:APPDATA 'RustDesk\config\RustDesk2.toml'))
        foreach ($p in @(
            'C:\Windows\System32\config\systemprofile\AppData\Roaming\RustDesk\config\RustDesk2.toml',
            'C:\Windows\ServiceProfiles\LocalService\AppData\Roaming\RustDesk\config\RustDesk2.toml'
        )) {
            if (Test-Path (Split-Path $p -Parent)) { $cfgPaths += $p }
        }

        # брандмауэр прямого доступа
        foreach ($proto in @('TCP', 'UDP')) {
            $name = "RustDesk Direct IP $proto"
            if (-not (Get-NetFirewallRule -DisplayName $name -ErrorAction SilentlyContinue)) {
                New-NetFirewallRule -DisplayName $name -Direction Inbound -Protocol $proto `
                    -LocalPort 21118 -Action Allow -Profile Any | Out-Null
                Ok "правило брандмауэра: $proto 21118"
            }
        }

        $listenOk = $false
        for ($attempt = 1; $attempt -le 2 -and -not $listenOk; $attempt++) {
            if ($attempt -gt 1) { Warn 'Повторяю настройку прямого доступа (попытка 2)...' }
            Get-Process RustDesk -ErrorAction SilentlyContinue | Stop-Process -Force -ErrorAction SilentlyContinue
            Start-Sleep -Seconds 2

            foreach ($cfg in $cfgPaths) {
                try {
                    Set-DirectServer -Path $cfg
                    if (-not $NoCustomServer) { Set-RustDeskServer -Path $cfg -Server $RendezvousServer -Key $RustDeskKey }
                    Ok "прямой доступ + сервер: $cfg"
                } catch { Warn "не удалось обновить $cfg : $($_.Exception.Message)" }
            }

            Restart-Service rustdesk -ErrorAction SilentlyContinue
            Start-Sleep -Seconds 3
            if (-not (Get-Process RustDesk -ErrorAction SilentlyContinue)) {
                Start-Process -FilePath $rdExe -ErrorAction SilentlyContinue | Out-Null
            }

            for ($i = 0; $i -lt 23; $i++) {
                if (Get-NetTCPConnection -LocalPort 21118 -State Listen -ErrorAction SilentlyContinue) { $listenOk = $true; break }
                Start-Sleep -Seconds 2
            }
            if (-not $listenOk) { Warn "Попытка $attempt : порт 21118 не слушается" }
        }

        if ($listenOk) {
            Ok 'Прямой доступ по IP включён, порт 21118 слушается'
        } else {
            Warn 'Порт 21118 не слушается: включите "Разрешить доступ по IP" в UI и перезапустите RustDesk.'
        }

        $userCfg = Join-Path $env:APPDATA 'RustDesk\config\RustDesk2.toml'
        if ((Test-Path $userCfg) -and -not (Get-Content $userCfg | Where-Object { $_ -match "^\s*direct-server\s*=\s*'Y'" })) {
            Warn 'Конфиг перезаписан: direct-server не сохранился — включите галочку в UI'
        }
        if (-not $NoCustomServer) {
            $pattern = "^\s*rendezvous_server\s*=\s*'" + [regex]::Escape($RendezvousServer) + ":"
            if ((Test-Path $userCfg) -and (Get-Content $userCfg | Where-Object { $_ -match $pattern })) {
                Ok "ID/relay-сервер RustDesk: $RendezvousServer"
            } else {
                Warn "Сервер RustDesk ($RendezvousServer) не сохранился — проверьте Настройки -> Сеть"
            }
        }
    }
}

# ---------------------------------------------------------------- 5. RDP
if ($EnableRdp) {
    Step 'RDP'
    $os = (Get-CimInstance Win32_OperatingSystem).Caption
    if ($os -notmatch 'Pro|Enterprise|Education') {
        Warn 'Это Home — RDP-сервер недоступен'
    } else {
        Set-ItemProperty 'HKLM:\System\CurrentControlSet\Control\Terminal Server' -Name fDenyTSConnections -Value 0 -Type DWord
        Set-NetFirewallRule -Group '@FirewallAPI.dll,-28752' -Enabled True -ErrorAction SilentlyContinue
        Ok 'RDP включён'
    }
}

# ---------------------------------------------------------------- 6. питание
Step 'Питание'
powercfg /change standby-timeout-ac 0   | Out-Null
powercfg /change hibernate-timeout-ac 0 | Out-Null
powercfg /change disk-timeout-ac 0      | Out-Null
Ok 'Сон отключён'

# ---------------------------------------------------------------- 7. итог
Step 'Готово'
Write-Host "   ПК            : $env:COMPUTERNAME"
Write-Host "   режим         : $Mode"
Write-Host "   tailnet-имя   : $Hostname"
$tsExe = "$env:ProgramFiles\Tailscale\tailscale.exe"
if (Test-Path $tsExe) {
    $tsIp = (& $tsExe ip -4 2>$null | Select-Object -First 1)
    Write-Host "   Tailscale IP  : $tsIp"
}
if ($Mode -eq 'Server') {
    Write-Host "   сервер        : $serverAddr"
    Write-Host "   ключ сервера  : $serverKeyOut"
}
if (Test-Path $rdExe) {
    $rdIdFinal = Get-RdId
    Write-Host "   RustDesk ID   : $rdIdFinal"
}

# ---------------------------------------------------------------- отчёт
try {
    $listenNow = (Get-NetTCPConnection -LocalPort 21118 -State Listen -ErrorAction SilentlyContinue | Measure-Object).Count
    $tsVer = ''
    if (Test-Path $tsExe) { $tsVer = (& $tsExe version 2>$null | Select-Object -First 1) }
    $rdVer = ''
    if (Test-Path $rdExe) { $rdVer = (Get-Item $rdExe).VersionInfo.FileVersion }

    $report = @(
        'RustDesk + Tailscale — отчёт об установке',
        ('Дата            : ' + (Get-Date -Format 'yyyy-MM-dd HH:mm')),
        ('Режим           : ' + $Mode),
        ('ПК (Windows)    : ' + $env:COMPUTERNAME),
        ('tailnet-имя     : ' + $Hostname),
        ('Tailscale IP    : ' + $tsIp)
    )
    if ($Mode -eq 'Server') {
        $report += ('Сервер          : ' + $serverAddr)
        $report += ('Ключ сервера    : ' + $serverKeyOut)
        $report += ('hbbs / hbbr     : ' + $(
            $s1 = (Get-Service hbbs -ErrorAction SilentlyContinue).Status
            $s2 = (Get-Service hbbr -ErrorAction SilentlyContinue).Status
            "{0} / {1}" -f $s1, $s2))
    }
    $report += ('RustDesk ID     : ' + $rdIdFinal)
    if ($Mode -eq 'Client') {
        $report += ('Порт 21118      : ' + $(if ($listenNow -gt 0) { 'слушается' } else { 'НЕ слушается' }))
        $report += ('RustDesk сервер : ' + $(if ($NoCustomServer) { 'не менялся' } else { $RendezvousServer }))
        $report += ('Постоянный пароль: ' + $passwordState)
    }
    $report += ('RustDesk версия : ' + $rdVer)
    $report += ('Tailscale       : ' + $tsVer)
    $report += ('Лог установки   : ' + $LogFile)

    $outFile = Join-Path $PSScriptRoot 'result.txt'
    $report | Out-File -FilePath $outFile -Encoding UTF8

    $exedirFile = Join-Path $PSScriptRoot 'exedir.txt'
    if (Test-Path $exedirFile) {
        $exeDir = (Get-Content $exedirFile -Raw).Trim()
        if ($exeDir -and (Test-Path $exeDir)) {
            $copy = Join-Path $exeDir ("result-{0}.txt" -f $env:COMPUTERNAME)
            try { Copy-Item $outFile $copy -Force; Ok "отчёт: $copy" } catch { }
        }
    }
    Ok "отчёт: $outFile"
} catch {
    Warn "не удалось создать result.txt: $($_.Exception.Message)"
}

Write-Host ''
Write-Host '   Дальше в админке Tailscale: Machines -> ... -> Disable key expiry' -ForegroundColor Yellow
Write-Host '   Лог: ' -NoNewline; Write-Host $LogFile -ForegroundColor DarkGray

Stop-Transcript | Out-Null
