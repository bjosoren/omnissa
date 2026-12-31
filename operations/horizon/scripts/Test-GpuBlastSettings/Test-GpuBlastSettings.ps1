<#
.SYNOPSIS
    Checks inside a GPU passthrough desktop that the GPU and the Blast settings from the
    DEM Horizon Smart Policy are active in the current session.

.DESCRIPTION
    Read-only. Runs as a standard user (no admin rights needed) in the Horizon session you want
    to check, in Windows PowerShell 5.1 or PowerShell 7. Anything a standard user can't read is
    reported as WARN, not as an error.
    Always writes a report: HTML (default) or CSV, by default to your Documents folder.
    Checks:
      1. Session   - connected over Blast, which client (ViewClient_* in HKCU\Volatile Environment)
      2. GPU       - the NVIDIA card is present, driver version, and nvidia-smi works
      3. Encoder   - Blast encodes on NVENC right now (nvidia-smi encodersessions): codec, resolution, FPS
      0. AD        - the computer's OU (DEM's GPO only applies if the computer is in the right OU)
      4. Policy    - the Smart Policy Blast values DEM wrote for this session in
                     HKCU\SOFTWARE\Policies\Omnissa\Horizon\Blast\Config\<session id>
      5. Effective - what Blast really uses, from this session's Blast worker log:
                     max frame rate, encoder (NVENC or software), H.264/HEVC, 4:4:4 high colour
      6. DEM log   - optional: the Smart Policy lines in FlexEngine.log (-FlexEngineLog)

    Exit code 0 = no FAIL, 1 = at least one FAIL.

.EXAMPLE
    powershell -ExecutionPolicy Bypass -File .\Test-GpuBlastSettings.ps1
    HTML report in Documents\GpuBlastCheck-<computer>-<time>.html
.EXAMPLE
    .\Test-GpuBlastSettings.ps1 -ReportFormat Csv -ReportPath $env:TEMP\blast.csv
.EXAMPLE
    .\Test-GpuBlastSettings.ps1 -FlexEngineLog '\\<server>\<share>\<user>\Logs\FlexEngine.log'

.NOTES
    Author: bjosoren - https://tech.iot-it.no
    Tested with Horizon Agent 2609, DEM 2609, NVIDIA GeForce and RTX Enterprise drivers in DirectPath I/O.
    Provided as is, without warranty.
#>
[CmdletBinding()]
param(
    [ValidateSet('Auto','Rtx','Quadro','None')]
    [string]$Desktop          = 'Auto',   # Auto = pick the expected GPU/driver/OU from the computer name
    [string]$ExpectedGpu      = 'RTX 3090 Ti',
    [string]$ExpectedDriver   = '621.47',
    [int]   $ExpectedMaxFps   = 60,
    [bool]  $ExpectH264       = $true,
    [bool]  $ExpectHevc       = $true,
    [bool]  $ExpectHighColor  = $true,
    [bool]  $ExpectBlastCodec = $true,
    [int]   $ExpectedJpgMid   = 35,
    [int]   $SampleSeconds    = 6,
    [string]$ExpectedOu,          # e.g. 'OU=GPU,OU=Desktops,DC=example,DC=com' - empty = only show the OU
    [string]$FlexEngineLog,
    [ValidateSet('Html','Csv')]
    [string]$ReportFormat = 'Html',
    [string]$ReportPath
)

# ---------------------------------------------------------------- expected values per GPU desktop
# EXAMPLE values - change them to your own desktops. Only fills in parameters you didn't give on the command line. Update the driver when a desktop is rebuilt with a newer one.
$desktopProfiles = @{
    Rtx    = @{ Gpu = 'RTX 3090 Ti';  Driver = '621.47'; Ou = 'OU=GPU-RTX,OU=Desktops,DC=example,DC=com' }
    Quadro = @{ Gpu = 'RTX 4000 Ada'; Driver = '621.47'; Ou = 'OU=GPU-QUADRO,OU=Desktops,DC=example,DC=com' }
}
$profileName = $Desktop
if ($profileName -eq 'Auto') {
    if     ($env:COMPUTERNAME -match 'QUADRO') { $profileName = 'Quadro' }
    elseif ($env:COMPUTERNAME -match 'RTX')    { $profileName = 'Rtx' }
    else                                       { $profileName = 'None' }
}
if ($profileName -ne 'None') {
    $prof = $desktopProfiles[$profileName]
    if (-not $PSBoundParameters.ContainsKey('ExpectedGpu'))    { $ExpectedGpu    = $prof.Gpu }
    if (-not $PSBoundParameters.ContainsKey('ExpectedDriver')) { $ExpectedDriver = $prof.Driver }
    if (-not $PSBoundParameters.ContainsKey('ExpectedOu'))     { $ExpectedOu     = $prof.Ou }
}

# 'Continue' on purpose: in Windows PowerShell 5.1, 'Stop' turns nvidia-smi stderr output into a terminating error.
$ErrorActionPreference = 'Continue'
$results = New-Object System.Collections.Generic.List[object]

function Add-Result {
    param([string]$Area, [string]$Check, [ValidateSet('PASS','WARN','FAIL','INFO')][string]$Status, [string]$Detail)
    $results.Add([pscustomobject]@{ Area = $Area; Check = $Check; Status = $Status; Detail = $Detail })
}

function ConvertTo-IntOrNull([object]$Value) {
    $n = 0
    if ([int]::TryParse("$Value".Trim(), [ref]$n)) { return $n } else { return $null }
}

function Test-Enabled([object]$Value) {
    # Registry values for on/off settings may be 1/0, "1"/"0", "true"/"false" or "Enable"/"Disable".
    $s = "$Value".Trim().ToLowerInvariant()
    return ($s -in @('1','true','enable','enabled','yes'))
}

# ---------------------------------------------------------------- 0. Who runs the check
$identity = [Security.Principal.WindowsIdentity]::GetCurrent()
$isAdmin  = ([Security.Principal.WindowsPrincipal]$identity).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
$runAs = 'standard user'
if ($isAdmin) { $runAs = 'administrator (elevated)' }
Add-Result 'Run' 'User' 'INFO' "$($identity.Name), $runAs, PowerShell $($PSVersionTable.PSVersion)"
Add-Result 'Run' 'Expected values' 'INFO' "desktop profile $profileName (-Desktop $Desktop): GPU '$ExpectedGpu', driver $ExpectedDriver, max FPS $ExpectedMaxFps"
$sessionId = (Get-Process -Id $PID).SessionId

# ---------------------------------------------------------------- 0b. Computer object in AD (DEM's GPO is linked to an OU)
try {
    $searcher = [adsisearcher]"(&(objectCategory=computer)(sAMAccountName=$($env:COMPUTERNAME)`$))"
    $dn = $searcher.FindOne().Properties['distinguishedname'] | Select-Object -First 1
    if (-not $dn) {
        Add-Result 'AD' 'Computer OU' 'WARN' "Computer object $env:COMPUTERNAME not found in AD"
    } elseif ($ExpectedOu -and ($dn -notlike "*,$ExpectedOu")) {
        Add-Result 'AD' 'Computer OU' 'FAIL' "$dn (expected under $ExpectedOu) - DEM's GPO may not reach this computer"
    } elseif ($ExpectedOu) {
        Add-Result 'AD' 'Computer OU' 'PASS' $dn
    } else {
        Add-Result 'AD' 'Computer OU' 'INFO' $dn
    }
} catch {
    Add-Result 'AD' 'Computer OU' 'WARN' "AD lookup failed: $($_.Exception.Message)"
}

# ---------------------------------------------------------------- 1. Session
try {
    $ve = Get-ItemProperty -Path 'HKCU:\Volatile Environment' -ErrorAction Stop
    $vc = $ve.PSObject.Properties | Where-Object { $_.Name -like 'ViewClient_*' }
    if (-not $vc) {
        Add-Result 'Session' 'Horizon session' 'FAIL' 'No ViewClient_* values - not running inside a Horizon session?'
    } else {
        $proto = ($vc | Where-Object Name -eq 'ViewClient_Protocol').Value
        if ($proto -match 'BLAST') { Add-Result 'Session' 'Protocol' 'PASS' "ViewClient_Protocol = $proto" }
        else                       { Add-Result 'Session' 'Protocol' 'FAIL' "ViewClient_Protocol = '$proto' (expected BLAST)" }
        foreach ($n in 'ViewClient_Type','ViewClient_Machine_Name','ViewClient_Broker_DNS_Name','ViewClient_Displays.Number','ViewClient_Displays.TopologyLayout') {
            $v = ($vc | Where-Object Name -eq $n).Value
            if ($v) { Add-Result 'Session' $n 'INFO' "$v" }
        }
    }
} catch {
    Add-Result 'Session' 'Horizon session' 'WARN' "Could not read HKCU\Volatile Environment: $($_.Exception.Message)"
}

# ---------------------------------------------------------------- 2. GPU
$adapters = Get-CimInstance Win32_VideoController | Select-Object Name, DriverVersion, Status
Add-Result 'GPU' 'Display adapters' 'INFO' (($adapters | ForEach-Object { "$($_.Name) [$($_.Status)]" }) -join '; ')

$nvsmi = Get-Command nvidia-smi.exe -ErrorAction SilentlyContinue
if (-not $nvsmi) {
    foreach ($p in "$env:SystemRoot\System32\nvidia-smi.exe", "$env:ProgramFiles\NVIDIA Corporation\NVSMI\nvidia-smi.exe") {
        if (Test-Path $p) { $nvsmi = Get-Command $p; break }
    }
}
if (-not $nvsmi) {
    Add-Result 'GPU' 'nvidia-smi' 'FAIL' 'nvidia-smi.exe not found - the NVIDIA driver is missing or broken'
} else {
    $q = & $nvsmi.Source '--query-gpu=name,driver_version,memory.total,utilization.gpu,encoder.stats.sessionCount,encoder.stats.averageFps,encoder.stats.averageLatency' '--format=csv,noheader,nounits' 2>&1
    if ($LASTEXITCODE -ne 0) {
        # Fall back to the basic fields if this driver doesn't know the encoder.stats fields.
        $q = & $nvsmi.Source '--query-gpu=name,driver_version,memory.total,utilization.gpu' '--format=csv,noheader,nounits' 2>&1
    }
    if ($LASTEXITCODE -ne 0) {
        Add-Result 'GPU' 'nvidia-smi' 'FAIL' "nvidia-smi failed: $q"
    } else {
        $f = ($q | Select-Object -First 1) -split '\s*,\s*'
        $name, $drv, $mem, $util, $encSessions, $encFps, $encLat = $f
        if ($name -match [regex]::Escape($ExpectedGpu)) { Add-Result 'GPU' 'GPU model' 'PASS' "$name, $mem MiB" }
        else { Add-Result 'GPU' 'GPU model' 'FAIL' "$name (expected '$ExpectedGpu')" }
        if ($drv -eq $ExpectedDriver) { Add-Result 'GPU' 'Driver version' 'PASS' $drv }
        else { Add-Result 'GPU' 'Driver version' 'WARN' "$drv (expected $ExpectedDriver)" }
        Add-Result 'GPU' 'GPU utilisation' 'INFO' "$util %"
        if ($encSessions) { Add-Result 'Encoder' 'NVENC stats' 'INFO' "sessions $encSessions, average FPS $encFps, average latency $encLat us" }
    }

    # ------------------------------------------------------------ 3. Encoder sessions (codec)
    # 'nvidia-smi encodersessions' keeps printing until stopped, so sample it for a few seconds.
    $tmp = Join-Path $env:TEMP ("encsessions-{0}.txt" -f [guid]::NewGuid())
    try {
        $p = Start-Process -FilePath $nvsmi.Source -ArgumentList 'encodersessions' -RedirectStandardOutput $tmp -NoNewWindow -PassThru
        Start-Sleep -Seconds $SampleSeconds
        if (-not $p.HasExited) { Stop-Process -Id $p.Id -Force -ErrorAction SilentlyContinue }
        Start-Sleep -Milliseconds 300
        $rows = Get-Content $tmp -ErrorAction SilentlyContinue | ForEach-Object {
            if ($_ -match '^\s*(\d+)\s+(\d+)\s+(\d+)\s+(\S+)\s+(\d+)\s+(\d+)\s+(\d+)\s+(\d+)\s*$') {
                [pscustomobject]@{ Pid = [int]$Matches[3]; Codec = $Matches[4]; W = [int]$Matches[5]; H = [int]$Matches[6]; Fps = [int]$Matches[7]; LatUs = [int]$Matches[8] }
            }
        }
        if (-not $rows) {
            Add-Result 'Encoder' 'Hardware encoding (NVENC)' 'FAIL' 'No encoder session - Blast is not encoding on the GPU (software encoder such as BlastCodec, or no Blast session)'
        } else {
            $last  = $rows | Select-Object -Last 1
            $proc  = (Get-Process -Id $last.Pid -ErrorAction SilentlyContinue).ProcessName
            $codecs = ($rows.Codec | Sort-Object -Unique) -join ', '
            $maxFps = ($rows | Measure-Object Fps -Maximum).Maximum
            Add-Result 'Encoder' 'Hardware encoding (NVENC)' 'PASS' "codec $codecs, $($last.W)x$($last.H), process $($last.Pid) $proc"
            Add-Result 'Encoder' 'Sampled FPS' 'INFO' "max $maxFps encoder FPS over $SampleSeconds s (NVENC's own count; the frame rate Blast sends is in the Blast log stats line)"
            if ($ExpectHevc -and $codecs -notmatch 'HEVC|H\.?265') {
                Add-Result 'Encoder' 'HEVC in use' 'INFO' "Codec is $codecs (see Effective below)"
            }
        }
    } finally {
        Remove-Item $tmp -Force -ErrorAction SilentlyContinue
    }
}

# ---------------------------------------------------------------- 4. Smart Policy values in the registry
# DEM Horizon Smart Policies write the Blast settings per session to
#   HKCU\SOFTWARE\Policies\Omnissa\Horizon\Blast\Config\<session id>
# (confirmed on Horizon 2609). A missing key means the policy did not apply to this session.
$cfgPath = "HKCU:\SOFTWARE\Policies\Omnissa\Horizon\Blast\Config\$sessionId"
$expected = @(
    @{ Label = 'Max frame rate';          Name = 'EncoderMaxFPS';            Want = "$ExpectedMaxFps";   Ok = { param($v) (ConvertTo-IntOrNull $v) -eq $ExpectedMaxFps } }
    @{ Label = 'H.264';                   Name = 'EncoderH264Enabled';       Want = "$ExpectH264";       Ok = { param($v) (Test-Enabled $v) -eq $ExpectH264 } }
    @{ Label = 'HEVC/H.265';              Name = 'EncoderHEVCEnabled';       Want = "$ExpectHevc";       Ok = { param($v) (Test-Enabled $v) -eq $ExpectHevc } }
    @{ Label = 'H.264 high colour';       Name = 'EncoderH264YUV444';        Want = "$ExpectHighColor";  Ok = { param($v) (Test-Enabled $v) -eq $ExpectHighColor } }
    @{ Label = 'Blast codec';             Name = 'EncoderBlastCodecEnabled'; Want = "$ExpectBlastCodec"; Ok = { param($v) (Test-Enabled $v) -eq $ExpectBlastCodec } }
    @{ Label = 'JPG image quality - Mid'; Name = 'JpegQualityMid';           Want = "$ExpectedJpgMid";   Ok = { param($v) (ConvertTo-IntOrNull $v) -eq $ExpectedJpgMid } }
)

if (Test-Path $cfgPath) {
    $cfg = Get-ItemProperty -Path $cfgPath -ErrorAction SilentlyContinue
    foreach ($e in $expected) {
        $v = $cfg.($e.Name)
        if ($null -eq $v) {
            Add-Result 'Policy' $e.Label 'FAIL' "$($e.Name) not set in $cfgPath - the Smart Policy doesn't set it"
        } elseif (& $e.Ok $v) {
            Add-Result 'Policy' $e.Label 'PASS' "$($e.Name) = $v (want $($e.Want))"
        } else {
            Add-Result 'Policy' $e.Label 'FAIL' "$($e.Name) = $v (want $($e.Want))"
        }
    }
    $others = $cfg.PSObject.Properties | Where-Object { $_.Name -notlike 'PS*' -and $_.Name -notin $expected.Name }
    if ($others) { Add-Result 'Policy' 'Other values' 'INFO' (($others | ForEach-Object { "$($_.Name)=$($_.Value)" }) -join ', ') }
} else {
    $existing = @(Get-ChildItem 'HKCU:\SOFTWARE\Policies\Omnissa\Horizon\Blast\Config' -ErrorAction SilentlyContinue | ForEach-Object PSChildName)
    $note = ''
    if ($existing) { $note = " (keys exist for session(s) $($existing -join ', ') - left from earlier sessions)" }
    Add-Result 'Policy' 'Smart Policy applied' 'FAIL' ("No Blast Smart Policy key for session $sessionId$note. Check that the DEM GPO reaches this computer's OU, the policy's conditions, and reconnect.")
}

# ---------------------------------------------------------------- 5. Blast worker log = effective settings
# The Blast worker log shows what Blast actually uses in this session (readable as a standard user).
$logDirs = @("$env:ProgramData\Omnissa\Horizon\logs", "$env:ProgramData\Omnissa", "$env:ProgramData\VMware\VMware Blast") | Where-Object { Test-Path $_ }
$logErrs = $null
$allLogs = $logDirs | ForEach-Object { Get-ChildItem $_ -Recurse -Filter 'Blast-Worker*.log' -ErrorAction SilentlyContinue -ErrorVariable +logErrs }
$blastLog = $allLogs | Where-Object Name -match "SessionId$sessionId\.log$" | Sort-Object LastWriteTime -Descending | Select-Object -First 1
if (-not $blastLog) { $blastLog = $allLogs | Sort-Object LastWriteTime -Descending | Select-Object -First 1 }

if (-not $blastLog) {
    $why = "No Blast-Worker*.log found under $($logDirs -join ', ')"
    if ($logErrs -and -not $isAdmin) { $why += ' - the log folder may not be readable as a standard user' }
    Add-Result 'Blast log' 'Blast worker log' 'WARN' $why
} else {
    Add-Result 'Blast log' 'Blast worker log' 'INFO' "$($blastLog.FullName) (session $sessionId, written $($blastLog.LastWriteTime))"
    try {
        $log = Get-Content -Path $blastLog.FullName -ErrorAction Stop

        # Max frame rate in effect: the last 'maxFPS <n>' in the periodic stats lines.
        $fpsLine = $log | Where-Object { $_ -match 'maxFPS\s+([\d\.]+)' } | Select-Object -Last 1
        if ($fpsLine -and $fpsLine -match 'maxFPS\s+([\d\.]+)') {
            $effFps = [double]$Matches[1]
            if ([int]$effFps -eq $ExpectedMaxFps) { Add-Result 'Effective' 'Max frame rate' 'PASS' "maxFPS $effFps in the Blast log" }
            else { Add-Result 'Effective' 'Max frame rate' 'FAIL' "maxFPS $effFps in the Blast log (want $ExpectedMaxFps) - the Smart Policy value is not in effect. Disconnect and reconnect, then check the policy's conditions" }
        } else {
            Add-Result 'Effective' 'Max frame rate' 'WARN' 'No maxFPS line in the Blast log yet - move a window and run the check again'
        }

        # Encoder in use: the last 'Created region encoder ...' line.
        $encLine = $log | Where-Object { $_ -match 'Created region encoder (.+?)\. id' } | Select-Object -Last 1
        if ($encLine -and $encLine -match 'Created region encoder (.+?)\. id') {
            $enc = $Matches[1]
            $hw = $enc -match 'NvEnc|NVIDIA'
            $isHevc = $enc -match 'HEVC|H265'
            $is444 = $enc -match '4:4:4'
            if ($hw) { Add-Result 'Effective' 'Encoder' 'PASS' "$enc (hardware, NVENC)" }
            else     { Add-Result 'Effective' 'Encoder' 'FAIL' "$enc (not NVENC - software encoding)" }
            if ($isHevc) {
                if ($ExpectHevc) { Add-Result 'Effective' 'HEVC/H.265' 'PASS' 'HEVC in use' }
                else             { Add-Result 'Effective' 'HEVC/H.265' 'WARN' 'HEVC in use although the policy expects it off' }
            } elseif ($ExpectH264) {
                Add-Result 'Effective' 'H.264' 'PASS' 'H.264 in use'
                if ($ExpectHevc) { Add-Result 'Effective' 'HEVC/H.265' 'INFO' "Allowed by the policy, not used: the client ($($vc | Where-Object Name -eq 'ViewClient_Type' | ForEach-Object Value)) must allow HEVC in its Blast settings and decode it in hardware" }
            }
            if ($ExpectHighColor) {
                if ($is444) { Add-Result 'Effective' 'High colour accuracy' 'PASS' '4:4:4 encoding' }
                else        { Add-Result 'Effective' 'High colour accuracy' 'FAIL' '4:2:0 encoding - high colour accuracy is not in effect' }
            } else {
                if ($is444) { Add-Result 'Effective' 'High colour accuracy' 'WARN' '4:4:4 encoding although the policy expects it off' }
                else        { Add-Result 'Effective' 'High colour accuracy' 'PASS' '4:2:0 encoding' }
            }
        } else {
            Add-Result 'Effective' 'Encoder' 'WARN' "No 'Created region encoder' line in the Blast log"
        }

        $bc = $log | Where-Object { $_ -match 'blastCodec' } | Select-Object -Last 1
        if ($bc) { Add-Result 'Effective' 'Blast codec' 'INFO' (($bc -replace '^.*bora::Log:\s*', '').Trim()) }
        Add-Result 'Effective' 'JPG image quality - Mid' 'INFO' "Not shown in the Blast log; expected $ExpectedJpgMid from the policy"

        # Latest network/bandwidth stats line
        $net = $log | Where-Object { $_ -match 'rtt:' } | Select-Object -Last 1
        if ($net) { Add-Result 'Effective' 'Last stats line' 'INFO' (($net -replace '^.*VNCENCODE \d+\s*', '').Trim()) }
    } catch {
        Add-Result 'Blast log' 'Read log' 'WARN' "Found but can't read it as $runAs`: $($_.Exception.Message)"
    }
}

# ---------------------------------------------------------------- 5b. DEM configuration this session got
# The DEM GPO writes its settings (config share, profile archive, log file) under the Immidio policy keys.
# Listed as-is so you can see which DEM config share this desktop reads its Smart Policies from.
$demLog = $null
$demLogLevel = $null
foreach ($demRoot in 'HKCU:\SOFTWARE\Policies\Immidio', 'HKLM:\SOFTWARE\Policies\Immidio') {
    if (-not (Test-Path $demRoot)) { continue }
    foreach ($k in @(Get-Item $demRoot -ErrorAction SilentlyContinue) + @(Get-ChildItem $demRoot -Recurse -ErrorAction SilentlyContinue)) {
        if ($k -isnot [Microsoft.Win32.RegistryKey]) { continue }
        foreach ($vn in $k.GetValueNames()) {
            $val = "$($k.GetValue($vn))"
            if ($vn -match 'pass|pwd|secret') { $val = '(hidden)' }
            Add-Result 'DEM' $vn 'INFO' ("{0}  [{1}]" -f $val, ($k.Name -replace '^HKEY_CURRENT_USER','HKCU' -replace '^HKEY_LOCAL_MACHINE','HKLM'))
            if (-not $demLog -and $val -match '\.log$') { $demLog = [Environment]::ExpandEnvironmentVariables($val) }
            if ($vn -eq 'LogLevel') { $demLogLevel = $val }
        }
    }
}
if (-not (Test-Path 'HKCU:\SOFTWARE\Policies\Immidio') -and -not (Test-Path 'HKLM:\SOFTWARE\Policies\Immidio')) {
    Add-Result 'DEM' 'DEM GPO' 'WARN' 'No Immidio policy keys - the DEM GPO did not reach this session (OU link, loopback, security filtering)'
}
if (-not $FlexEngineLog -and $demLog) { $FlexEngineLog = $demLog }

# ---------------------------------------------------------------- 6. DEM FlexEngine log (optional)
if ($FlexEngineLog) {
    if (Test-Path $FlexEngineLog) {
        $sp = Select-String -Path $FlexEngineLog -Pattern 'Smart Polic' -ErrorAction SilentlyContinue | Select-Object -Last 15
        if ($sp) { foreach ($l in $sp) { Add-Result 'DEM log' "line $($l.LineNumber)" 'INFO' ($l.Line.Trim()) } }
        else     { Add-Result 'DEM log' 'Smart Policies' 'INFO' "No Smart Policy lines in FlexEngine.log. With LogLevel $demLogLevel DEM may not log them - set Info/Debug in the DEM GPO to see them. The Policy section above is the real check." }
    } else {
        Add-Result 'DEM log' 'FlexEngine.log' 'WARN' "Not found: $FlexEngineLog"
    }
}

# ---------------------------------------------------------------- Output
$colour = @{ PASS = 'Green'; WARN = 'Yellow'; FAIL = 'Red'; INFO = 'Gray' }
Write-Host ''
Write-Host ("GPU desktop check - {0} - {1}" -f $env:COMPUTERNAME, (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'))
Write-Host ('-' * 90)
foreach ($r in $results) {
    Write-Host ("{0,-5} {1,-9} {2,-26} {3}" -f $r.Status, $r.Area, $r.Check, $r.Detail) -ForegroundColor $colour[$r.Status]
}
$fail = @($results | Where-Object Status -eq 'FAIL').Count
$warn = @($results | Where-Object Status -eq 'WARN').Count
$pass = @($results | Where-Object Status -eq 'PASS').Count
Write-Host ('-' * 90)
Write-Host ("PASS {0}   WARN {1}   FAIL {2}" -f $pass, $warn, $fail)

# ---------------------------------------------------------------- Report (CSV or HTML)
$stamp = Get-Date -Format 'yyyyMMdd-HHmmss'
if (-not $ReportPath) {
    $docs = [Environment]::GetFolderPath('MyDocuments')
    if (-not $docs -or -not (Test-Path $docs)) { $docs = $env:TEMP }
    $ext = 'html'
    if ($ReportFormat -eq 'Csv') { $ext = 'csv' }
    $ReportPath = Join-Path $docs ("GpuBlastCheck-{0}-{1}.{2}" -f $env:COMPUTERNAME, $stamp, $ext)
}

try {
    if ($ReportFormat -eq 'Csv') {
        $results | Select-Object @{n='Computer';e={$env:COMPUTERNAME}}, @{n='Time';e={$stamp}}, Area, Check, Status, Detail |
            Export-Csv -Path $ReportPath -NoTypeInformation -Encoding UTF8 -Delimiter ';'
    } else {
        $enc = { param($t) [System.Net.WebUtility]::HtmlEncode("$t") }
        $statusColour = @{ PASS = '#1F756C'; WARN = '#805AF7'; FAIL = '#833C0B'; INFO = '#4F6193' }
        $rowsHtml = foreach ($r in $results) {
            "<tr><td>$(& $enc $r.Area)</td><td>$(& $enc $r.Check)</td>" +
            "<td><span class='st' style='background:$($statusColour[$r.Status])'>$($r.Status)</span></td>" +
            "<td class='d'>$(& $enc $r.Detail)</td></tr>"
        }
        $html = @"
<!DOCTYPE html>
<html lang="en"><head><meta charset="utf-8">
<title>GPU desktop check - $(& $enc $env:COMPUTERNAME)</title>
<style>
body { margin:0; background:#F2F2F2; font-family:'Segoe UI',system-ui,sans-serif; font-size:13px; color:#222; }
.wrap { max-width:1400px; margin:0 auto; padding:24px 32px; }
h1 { margin:0 0 4px; font-size:22px; color:#001E60; }
.sub { color:#4F6193; margin-bottom:14px; }
.sum { display:flex; gap:10px; margin-bottom:14px; }
.sum div { background:#fff; border:1px solid #DBDFEB; border-radius:8px; padding:8px 16px; font-weight:600; }
table { width:100%; border-collapse:collapse; background:#fff; border:1px solid #DBDFEB; }
th { background:#4F6193; color:#fff; text-align:left; padding:8px 10px; font-size:12px; }
td { padding:6px 10px; border-top:1px solid #DBDFEB; vertical-align:top; }
tr:nth-child(even) td { background:#F7F8FC; }
td.d { font-family:Consolas,monospace; font-size:12px; word-break:break-word; }
.st { color:#fff; border-radius:10px; padding:1px 9px; font-size:11px; font-weight:700; }
</style></head><body><div class="wrap">
<h1>GPU desktop check</h1>
<div class="sub">$(& $enc $env:COMPUTERNAME) &middot; $(Get-Date -Format 'yyyy-MM-dd HH:mm:ss') &middot; $(& $enc $identity.Name) ($runAs)</div>
<div class="sum"><div style="color:#1F756C">PASS $pass</div><div style="color:#805AF7">WARN $warn</div><div style="color:#833C0B">FAIL $fail</div></div>
<table><thead><tr><th>Area</th><th>Check</th><th>Status</th><th>Detail</th></tr></thead><tbody>
$($rowsHtml -join "`n")
</tbody></table></div></body></html>
"@
        Set-Content -Path $ReportPath -Value $html -Encoding UTF8
    }
    Write-Host "Report written to $ReportPath"
} catch {
    Write-Host "Could not write the report to $ReportPath`: $($_.Exception.Message)" -ForegroundColor Red
}

if ($fail -gt 0) { exit 1 } else { exit 0 }
