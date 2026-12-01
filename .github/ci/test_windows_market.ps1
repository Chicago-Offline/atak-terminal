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
function UpdateRow([string]$package, [string]$label, [string]$version) {
    return "Android,plugin,$package,$label,$version,1,$url,icon,description,$sha,21,com.atakmap.app@5.8.0.CIV,100"
}
function Get-AtakVersion { return '5.8.0.5' }
function Invoke-WebRequest {
    if ($script:textResponse) { return @{ Content = $script:catalog } }
    return @{ Content = [System.Text.Encoding]::UTF8.GetBytes($script:catalog) }
}
function Step([string]$message) { }
function Die([string]$message) { throw $message }
function Get-Download([string]$url, [string]$path, [string]$sha, [string]$from) {
    $script:downloaded = "$url $sha"
    if ($script:rejectDownload) { throw 'download rejected' }
}
function Install-Plugin([string]$apk) { $script:installed = $true }
function Enable-Plugins { $script:enabled = $true }
function AdbSh {
    if (($args -join ' ') -eq 'pm list packages') { return $script:packages }
    if ($args[0] -eq 'dumpsys') { return "    versionName=$script:version" }
    throw "Unexpected AdbSh call: $args"
}
function Adb {
    $script:installs += ,@($args)
    if ($args -contains $script:rejectPackage) { return 'Failure: rejected' }
    return 'Success'
}
function Test-AtakRunning { return $script:running }
function Stop-Atak { $script:stops++; $script:running = $false }
function Start-Atak { $script:starts++ }
function Start-Background { }
function Warn([string]$message) { Write-Host $message }
function Say([string]$message) { Write-Host $message }
function Ok([string]$message) { Write-Host $message }
function Reset-Result { $script:downloaded = ''; $script:installed = $false; $script:enabled = $false; $script:rejectDownload = $false }
function Reset-Update {
    Reset-Result
    $script:installs = @(); $script:stops = 0; $script:starts = 0; $script:running = $true
    $script:packages = "package:com.atakmap.android.atmosphere.plugin`npackage:com.atakmap.android.traffic.plugin"
    $script:version = '0.9'; $script:rejectPackage = 'no-such-package'
}
function Assert([bool]$condition, [string]$name) { if (-not $condition) { throw "FAIL $name" }; Write-Host "ok   $name" }
function Assert-Refused([string]$name, [string]$message) {
    $failure = ''
    try { Install-MarketPlugin $name } catch { $failure = $_.Exception.Message }
    Assert ($failure -like "*$message*" -and -not $script:installed) $message
}

Reset-Result
$script:catalog = (Row $url $sha) + "`n" + (Row $url ('a' * 64) 'com.atakmap.app@5.7.0.CIV')
$listing = @(Show-MarketPlugins 6>&1) -join "`n"
Assert ($listing -match 'com\.atakmap\.android\.atmosphere\.plugin' -and [regex]::Matches($listing, '(?m)^\s*Atmosphere\s+').Count -eq 1) 'list matching plugins from binary catalog'
Install-MarketPlugin 'atmosphere'
Assert ($script:downloaded -eq "$url $sha" -and $script:installed -and $script:enabled) 'version selection and install'
Reset-Result
Install-MarketPlugin 'com.atakmap.android.atmosphere.plugin'
Assert $script:installed 'package name lookup'
Reset-Result
$script:textResponse = $true
Install-MarketPlugin 'atmosphere'
Assert $script:installed 'text catalog response'
$script:textResponse = $false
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

Assert ((Compare-MarketVersion '1.10' '1.9') -gt 0) 'numeric version ordering'
Assert ((Compare-MarketVersion '1.2' '1.2.0') -eq 0) 'equal trailing zero versions'
Assert ($null -eq (Compare-MarketVersion '1.2-beta' '1.2')) 'unknown versions are refused'
Assert ((Compare-MarketVersion '99999999999999999999' '99999999999999999998') -gt 0) 'long numeric versions'
Reset-Update
$script:catalog = (UpdateRow 'com.atakmap.android.atmosphere.plugin' 'Atmosphere' '1.0') + "`n" + (UpdateRow 'com.atakmap.android.traffic.plugin' 'Traffic' '1.0') + "`n" + (UpdateRow 'com.atakmap.android.other.plugin' 'Other' '1.0')
Update-MarketPlugins 'all'
Assert ($script:installs.Count -eq 2 -and $script:stops -eq 1 -and $script:starts -eq 1 -and $script:installs[0] -contains '--pkg') 'updates installed plugins with one restart and expected package'
Reset-Update
$script:version = '1.0'
Update-MarketPlugins 'atmosphere'
Assert ($script:installs.Count -eq 0 -and $script:starts -eq 0) 'current plugin is skipped'
Reset-Update
$script:version = '1.1'
Update-MarketPlugins 'atmosphere'
Assert ($script:installs.Count -eq 0) 'downgrade is skipped'
Reset-Update
$script:version = '1.0-beta'; $failure = ''
try { Update-MarketPlugins 'atmosphere' } catch { $failure = $_.Exception.Message }
Assert ($failure -like '*could not be updated*' -and $script:installs.Count -eq 0) 'unknown installed version is refused'
Reset-Update
$script:rejectPackage = 'com.atakmap.android.traffic.plugin'; $failure = ''
try { Update-MarketPlugins 'all' } catch { $failure = $_.Exception.Message }
Assert ($failure -like '*could not be updated*' -and $script:stops -eq 1 -and $script:starts -eq 1) 'failed batch still restarts ATAK once'
Reset-Update
$script:catalog = UpdateRow 'com.atakmap.app.civ' 'ATAK' '99.0'; $failure = ''
try { Update-MarketPlugins 'all' } catch { $failure = $_.Exception.Message }
Assert ($failure -like '*Refusing to update ATAK*' -and $script:installs.Count -eq 0) 'ATAK is excluded'
Write-Host 'all Windows Market checks passed'