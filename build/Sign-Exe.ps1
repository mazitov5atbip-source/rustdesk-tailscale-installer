#requires -Version 5.1
<#
  Подпись собранного EXE самоподписанным сертификатом.

  Первый запуск создаёт сертификат CN=BaGG (Code Signing) в хранилище
  текущего пользователя и экспортирует публичную часть в BaGG-CodeSigning.cer.
  Дальше сертификат переиспользуется.

  Самоподписанный сертификат не убирает SmartScreen на чужих ПК, пока там
  не выполнен Trust-Certificate.bat (см. README).

  Запуск: powershell -ExecutionPolicy Bypass -File .\Sign-Exe.ps1 -Exe "..\RustDesk Client от BaGG.exe"
#>
param(
    [string]$Exe,
    [string]$Subject = 'CN=BaGG'
)

$ErrorActionPreference = 'Stop'
try { [Console]::OutputEncoding = [Text.Encoding]::UTF8 } catch {}

$here = $PSScriptRoot
if (-not $Exe) {
    $client = Join-Path (Split-Path $here -Parent) 'RustDesk Client от BaGG.exe'
    $server = Join-Path (Split-Path $here -Parent) 'RustDesk Server от BaGG.exe'
    if (Test-Path $client) { $Exe = $client } elseif (Test-Path $server) { $Exe = $server }
}
if (-not $Exe -or -not (Test-Path $Exe)) { throw "нет файла для подписи: $Exe" }

$cerPath = Join-Path $here 'BaGG-CodeSigning.cer'

$cert = Get-ChildItem Cert:\CurrentUser\My -CodeSigningCert -ErrorAction SilentlyContinue |
    Where-Object { $_.Subject -eq $Subject -and $_.NotAfter -gt (Get-Date).AddDays(30) } |
    Sort-Object NotAfter -Descending | Select-Object -First 1

if (-not $cert) {
    Write-Host "создаю сертификат $Subject ..."
    $cert = New-SelfSignedCertificate `
        -Type CodeSigningCert `
        -Subject $Subject `
        -FriendlyName 'BaGG code signing' `
        -CertStoreLocation 'Cert:\CurrentUser\My' `
        -KeyUsage DigitalSignature `
        -KeyExportPolicy Exportable `
        -NotAfter (Get-Date).AddYears(5)
    Write-Host ("сертификат: {0}" -f $cert.Thumbprint)
} else {
    Write-Host ("сертификат: {0} (годен до {1:yyyy-MM-dd})" -f $cert.Thumbprint, $cert.NotAfter)
}

Export-Certificate -Cert $cert -FilePath $cerPath -Force | Out-Null
Write-Host ("публичная часть: {0}" -f $cerPath)

$sigArgs = @{
    FilePath      = $Exe
    Certificate   = $cert
    HashAlgorithm = 'SHA256'
}
Write-Host 'подписываю...'
try {
    $sig = Set-AuthenticodeSignature @sigArgs -TimestampServer 'http://timestamp.digicert.com' -ErrorAction Stop
} catch {
    Write-Host ("тайм-сервер недоступен ({0}), подписываю без отметки времени" -f $_.Exception.Message)
    $sig = Set-AuthenticodeSignature @sigArgs
}

$check = Get-AuthenticodeSignature -FilePath $Exe
Write-Host ("статус подписи: {0}" -f $check.Status)
Write-Host ("издатель       : {0}" -f $check.SignerCertificate.Subject)
if ($check.Status -ne 'Valid') {
    Write-Host ''
    Write-Host 'Подпись на месте. Статус не "Valid" потому, что сертификат самоподписанный'
    Write-Host 'и не установлен в доверенные на этой машине — это ожидаемо.'
    Write-Host 'На целевых ПК один раз выполните Trust-Certificate.bat (от администратора).'
}
