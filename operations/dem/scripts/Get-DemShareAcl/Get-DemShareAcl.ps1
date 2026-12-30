<#
.SYNOPSIS
    Read-only: enumerates and documents the NTFS permissions on the DEM shares
    (and any other share roots you give it). Writes an HTML and a CSV report.

.DESCRIPTION
    For each share root it walks the folders down to -MaxDepth and records, per folder:
      - owner, and whether inheritance from the parent is turned off
      - every access entry: who, rights, allow/deny, inherited or explicit, and what it applies to
        ("This folder only", "Subfolders and files only", ...) in the same words as the Windows
        Advanced Security dialog
    It also lists the server's shares (net view /all) and adds a few findings:
      - folders where no entitlement group (matching -GroupPattern) has access
      - broad groups (Everyone, Authenticated Users, Domain Users, Users) with more than read
      - SIDs that don't resolve (deleted accounts/groups)
      - profile folders (depth 1 under the profile share) without CREATOR OWNER
      - user folders (depth 2 under the profile share) not owned by that user

    Changes nothing. Run as an account that can read the permissions on the shares.

.EXAMPLE
    .\Get-DemShareAcl.ps1 -Server fs01.example.com
    HTML + CSV in Documents\DemShareAcl-<time>.*
.EXAMPLE
    .\Get-DemShareAcl.ps1 -Server fs01.example.com -MaxDepth 1 -Roots '\\fs01.example.com\demcfg$'

.NOTES
    Author: bjosoren - https://tech.iot-it.no
    Provided as is, without warranty.
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$Server,
    [string[]]$Roots,                       # default: demcfg$, demprf$, hzredir$ on $Server
    [string]  $ProfileShare = 'demprf$',    # share where user folders should be owned by the user
    [int]     $MaxDepth     = 2,            # 0 = share root, 1 = pool folder, 2 = user folder
    [string]  $GroupPattern = '^(.*\\)?(GU|GG|GS)_',  # entitlement / access groups
    [string]  $OutDir
)

$ErrorActionPreference = 'Continue'
if (-not $Roots) { $Roots = 'demcfg$', 'demprf$', 'hzredir$' | ForEach-Object { "\\$Server\$_" } }
if (-not $OutDir) {
    $OutDir = [Environment]::GetFolderPath('MyDocuments')
    if (-not $OutDir -or -not (Test-Path $OutDir)) { $OutDir = $env:TEMP }
}
$stamp = Get-Date -Format 'yyyyMMdd-HHmmss'

# ------------------------------------------------------------------ helpers
function Get-AppliesTo([System.Security.AccessControl.InheritanceFlags]$i, [System.Security.AccessControl.PropagationFlags]$p) {
    $ci = $i -band [System.Security.AccessControl.InheritanceFlags]::ContainerInherit
    $oi = $i -band [System.Security.AccessControl.InheritanceFlags]::ObjectInherit
    $io = $p -band [System.Security.AccessControl.PropagationFlags]::InheritOnly
    $np = $p -band [System.Security.AccessControl.PropagationFlags]::NoPropagateInherit
    $t = if (-not $ci -and -not $oi) { 'This folder only' }
         elseif ($ci -and $oi -and -not $io) { 'This folder, subfolders and files' }
         elseif ($ci -and -not $oi -and -not $io) { 'This folder and subfolders' }
         elseif ($oi -and -not $ci -and -not $io) { 'This folder and files' }
         elseif ($ci -and $oi -and $io) { 'Subfolders and files only' }
         elseif ($ci -and $io) { 'Subfolders only' }
         else { 'Files only' }
    if ($np) { $t += ' (one level only)' }
    $t
}

function Format-Rights([System.Security.AccessControl.FileSystemRights]$r) {
    # Named sets first (ignore the Synchronize bit, it is always there)
    $v = [int64]$r -band (-bnot [int64][System.Security.AccessControl.FileSystemRights]::Synchronize)
    switch ($v) {
        ([int64][System.Security.AccessControl.FileSystemRights]::FullControl -band -bnot 0x100000) { return 'Full control' }
        ([int64][System.Security.AccessControl.FileSystemRights]::Modify -band -bnot 0x100000)      { return 'Modify' }
        ([int64][System.Security.AccessControl.FileSystemRights]::ReadAndExecute -band -bnot 0x100000) { return 'Read & execute' }
        ([int64][System.Security.AccessControl.FileSystemRights]::Read -band -bnot 0x100000)        { return 'Read' }
    }
    if ($v -eq 268435456) { return 'Full control (generic)' }
    if ($v -eq -1610612736) { return 'Read & execute (generic)' }
    if ($v -eq -536805376) { return 'Modify (generic)' }
    "Special: $r"
}

function Resolve-Identity([string]$id) {
    if ($id -match '^(O:)?S-1-22-') { return "$($id -replace '^O:','') (Samba Unix user/group)" }   # e.g. S-1-22-1-0 = root
    if ($id -match '^S-1-') {
        try { return (New-Object System.Security.Principal.SecurityIdentifier($id)).Translate([System.Security.Principal.NTAccount]).Value }
        catch { return "$id (unresolved)" }
    }
    $id
}

# ------------------------------------------------------------------ share list
$shareList = (& net.exe view "\\$Server" /all 2>&1 | Out-String).Trim()

# ------------------------------------------------------------------ walk
$rows     = New-Object System.Collections.Generic.List[object]
$folders  = New-Object System.Collections.Generic.List[object]
$findings = New-Object System.Collections.Generic.List[object]

function Add-Finding($Level, $Path, $Text) {
    $findings.Add([pscustomobject]@{ Level = $Level; Path = $Path; Finding = $Text })
}

function Read-Folder([string]$Path, [int]$Depth, [string]$Root) {
    try {
        $acl = Get-Acl -LiteralPath $Path -ErrorAction Stop
    } catch {
        $folders.Add([pscustomobject]@{ Path = $Path; Depth = $Depth; Owner = ''; Protected = ''; Error = $_.Exception.Message })
        Add-Finding 'WARN' $Path "Can't read permissions: $($_.Exception.Message)"
        return
    }
    $owner = Resolve-Identity $acl.Owner
    $folders.Add([pscustomobject]@{ Path = $Path; Depth = $Depth; Owner = $owner; Protected = $acl.AreAccessRulesProtected; Error = '' })

    $aces = $acl.GetAccessRules($true, $true, [System.Security.Principal.SecurityIdentifier])  # SIDs, resolved one by one so a deleted account cannot break the read
    foreach ($a in $aces) {
        $who = Resolve-Identity $a.IdentityReference.Value
        $rows.Add([pscustomobject]@{
            Share     = $Root
            Path      = $Path
            Depth     = $Depth
            Owner     = $owner
            InheritanceOff = $acl.AreAccessRulesProtected
            Identity  = $who
            Type      = "$($a.AccessControlType)"
            Rights    = Format-Rights $a.FileSystemRights
            AppliesTo = Get-AppliesTo $a.InheritanceFlags $a.PropagationFlags
            Inherited = $a.IsInherited
        })
        if ($who -match '\(unresolved\)') { Add-Finding 'WARN' $Path "Unresolved SID: $who" }
        if ($who -match '\\(Everyone|Authenticated Users|Domain Users|Users)$|^Everyone$' -and
            $a.AccessControlType -eq 'Allow' -and (Format-Rights $a.FileSystemRights) -match 'Full|Modify|Special') {
            Add-Finding 'WARN' $Path "$who has $((Format-Rights $a.FileSystemRights)) ($(Get-AppliesTo $a.InheritanceFlags $a.PropagationFlags))"
        }
    }

    $ids = @($aces | ForEach-Object { Resolve-Identity $_.IdentityReference.Value })
    if ($Depth -eq 1 -and $Root -match '\\dem(cfg|prf)\$$' -and -not ($ids | Where-Object { $_ -match $GroupPattern })) {
        Add-Finding 'INFO' $Path 'No GU_/GG_/GS_ group has access - only admins/system can use this folder'
    }
    if ($Root -like "*\$ProfileShare" -and $Depth -eq 1 -and -not ($ids -contains 'CREATOR OWNER')) {
        Add-Finding 'WARN' $Path 'Profile folder without CREATOR OWNER - users may not get full control of their own folder'
    }
    if ($Root -like "*\$ProfileShare" -and $Depth -eq 2) {
        $leaf = Split-Path $Path -Leaf
        if ($owner -notmatch "\\$([regex]::Escape($leaf))$") {
            Add-Finding 'INFO' $Path "User folder owned by $owner, not by $leaf"
        }
    }

    if ($Depth -lt $MaxDepth) {
        Get-ChildItem -LiteralPath $Path -Directory -Force -ErrorAction SilentlyContinue -ErrorVariable listErr |
            Sort-Object Name | ForEach-Object { Read-Folder $_.FullName ($Depth + 1) $Root }
        if ($listErr) { Add-Finding 'WARN' $Path "Can't list subfolders: $($listErr[0].Exception.Message)" }
    }
}

foreach ($r in $Roots) {
    if (Test-Path -LiteralPath $r) { Read-Folder $r 0 $r }
    else { Add-Finding 'FAIL' $r 'Share root not reachable' }
}

# ------------------------------------------------------------------ CSV
$csv = Join-Path $OutDir "DemShareAcl-$stamp.csv"
$rows | Export-Csv -Path $csv -NoTypeInformation -Encoding UTF8 -Delimiter ';'

# ------------------------------------------------------------------ HTML
$e = { param($t) [System.Net.WebUtility]::HtmlEncode("$t") }
$lvlColour = @{ FAIL = '#833C0B'; WARN = '#805AF7'; INFO = '#4F6193' }

$sb = New-Object System.Text.StringBuilder
[void]$sb.Append(@"
<!DOCTYPE html><html lang="en"><head><meta charset="utf-8"><title>DEM share permissions - $(& $e $Server)</title>
<style>
body{margin:0;background:#F2F2F2;font-family:'Segoe UI',system-ui,sans-serif;font-size:13px;color:#222}
.wrap{max-width:1500px;margin:0 auto;padding:24px 32px}
h1{margin:0 0 4px;font-size:22px;color:#001E60} h2{font-size:16px;color:#001E60;margin:22px 0 8px}
h3{font-size:13px;margin:16px 0 6px;color:#001E60;font-family:Consolas,monospace}
.sub{color:#4F6193;margin-bottom:14px}
table{width:100%;border-collapse:collapse;background:#fff;border:1px solid #DBDFEB;margin-bottom:6px}
th{background:#4F6193;color:#fff;text-align:left;padding:6px 9px;font-size:12px}
td{padding:5px 9px;border-top:1px solid #DBDFEB;vertical-align:top}
tr.inh td{color:#8390B3} .meta{color:#4F6193;font-size:12px;margin-bottom:4px}
.lv{color:#fff;border-radius:10px;padding:1px 8px;font-size:11px;font-weight:700}
pre{background:#fff;border:1px solid #DBDFEB;padding:10px;font-size:12px;overflow-x:auto}
.d1{margin-left:24px}.d2{margin-left:48px}.d3{margin-left:72px}
</style></head><body><div class="wrap">
<h1>DEM share permissions</h1>
<div class="sub">$(& $e $Server) &middot; $(Get-Date -Format 'yyyy-MM-dd HH:mm:ss') &middot; read by $(& $e ([Security.Principal.WindowsIdentity]::GetCurrent().Name)) &middot; depth $MaxDepth &middot; grey rows = inherited</div>
<h2>Findings ($($findings.Count))</h2>
<table><tr><th>Level</th><th>Path</th><th>Finding</th></tr>
"@)
foreach ($f in $findings | Sort-Object Level, Path) {
    [void]$sb.Append("<tr><td><span class='lv' style='background:$($lvlColour[$f.Level])'>$($f.Level)</span></td><td>$(& $e $f.Path)</td><td>$(& $e $f.Finding)</td></tr>")
}
if ($findings.Count -eq 0) { [void]$sb.Append("<tr><td colspan='3'>None</td></tr>") }
[void]$sb.Append('</table><h2>Folders</h2>')

foreach ($fo in $folders) {
    $cls = "d$([Math]::Min($fo.Depth,3))"
    [void]$sb.Append("<div class='$cls'><h3>$(& $e $fo.Path)</h3>")
    if ($fo.Error) { [void]$sb.Append("<div class='meta'>Error: $(& $e $fo.Error)</div></div>"); continue }
    $inh = if ($fo.Protected) { 'off (explicit only)' } else { 'on' }
    [void]$sb.Append("<div class='meta'>Owner: $(& $e $fo.Owner) &middot; inheritance from parent: $inh</div>")
    [void]$sb.Append('<table><tr><th>Identity</th><th>Type</th><th>Rights</th><th>Applies to</th><th>Inherited</th></tr>')
    foreach ($r in $rows | Where-Object Path -eq $fo.Path) {
        $c = if ($r.Inherited) { " class='inh'" } else { '' }
        [void]$sb.Append("<tr$c><td>$(& $e $r.Identity)</td><td>$($r.Type)</td><td>$(& $e $r.Rights)</td><td>$(& $e $r.AppliesTo)</td><td>$($r.Inherited)</td></tr>")
    }
    [void]$sb.Append('</table></div>')
}
[void]$sb.Append("<h2>Shares on $(& $e $Server) (net view /all)</h2><pre>$(& $e $shareList)</pre>")
[void]$sb.Append('</div></body></html>')

$html = Join-Path $OutDir "DemShareAcl-$stamp.html"
Set-Content -Path $html -Value $sb.ToString() -Encoding UTF8

Write-Host "Folders read: $($folders.Count)   ACEs: $($rows.Count)   Findings: $($findings.Count)"
Write-Host "HTML: $html"
Write-Host "CSV : $csv"
