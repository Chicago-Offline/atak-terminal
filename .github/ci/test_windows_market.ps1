$ErrorActionPreference = 'Stop'
Set-Location (git rev-parse --show-toplevel)
$script:Tools = [System.IO.Path]::GetTempPath()
$script:Cache = $Tools
. ./lib/windows/android.ps1

$script:sha = 'b' * 64
$script:url = 'https://github.com/takwerx/atmosphere/releases/download/v1/atmosphere.apk'
function Row([string]$url, [string]$sha, [string]$api = 'com.atakmap.app@5.8.0.CIV') {
    return "Android,plugin,com.atakmap.android.atmosphere.plugin,Atmosphere,1,1,$url,icon,description,$sha,21,$api,100"
}
function Get-AtakVersion { return '5.8.0.5' }
function Invoke-WebRequest { return @{ Content = $script:catalog } }
function Step([string]$message) { }
function Die([string]$message) { throw $message }
function Get-Download([string]$url, [string]$path, [string]$sha, [string]$from) {
    $script:downloaded = "$url $sha"
    if ($script:rejectDownload) { throw 'download rejected' }
}
function Install-Plugin([string]$apk) { $script:installed = $true }
function Enable-Plugins { $script:enabled = $true }
function Reset-Result { $script:downloaded = ''; $script:installed = $false; $script:enabled = $false; $script:rejectDownload = $false }
function Assert([bool]$condition, [string]$name) { if (-not $condition) { throw "FAIL $name" }; Write-Host "ok   $name" }
function Assert-Refused([string]$name, [string]$message) {
    $failure = ''
    try { Install-MarketPlugin $name } catch { $failure = $_.Exception.Message }
    Assert ($failure -like "*$message*" -and -not $script:installed) $message
}

Reset-Result
$script:catalog = (Row $url $sha) + "`n" + (Row $url ('a' * 64) 'com.atakmap.app@5.7.0.CIV')
Install-MarketPlugin 'atmosphere'
Assert ($script:downloaded -eq "$url $sha" -and $script:installed -and $script:enabled) 'version selection and install'
Reset-Result
Install-MarketPlugin 'com.atakmap.android.atmosphere.plugin'
Assert $script:installed 'package name lookup'
Reset-Result
Assert-Refused 'missing' 'No catalog plugin'
$script:catalog = (Row $url $sha) + "`n" + (Row $url $sha)
Assert-Refused 'atmosphere' 'More than one'
$script:catalog = Row 'https://evil.example/plugin.apk' $sha
Assert-Refused 'atmosphere' 'Untrusted APK URL'
$script:catalog = Row $url 'invalid'
Assert-Refused 'atmosphere' 'No valid SHA-256'
$script:catalog = Row $url $sha
$script:rejectDownload = $true
Assert-Refused 'atmosphere' 'download rejected'
Write-Host 'all Windows Market checks passed'