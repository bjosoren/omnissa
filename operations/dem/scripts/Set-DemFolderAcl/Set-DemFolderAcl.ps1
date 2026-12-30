<#
.SYNOPSIS
    Sets the NTFS permissions on DEM config and profile archive folders for one or more
    desktop pools (one config folder on the config share, one profile folder on the profile share).

.DESCRIPTION
    Sets this pattern on each pool folder:

    Config folder   \\<server>\<config share>\<folder>     inheritance from the share root OFF
        NT AUTHORITY\SYSTEM  Full control     this folder, subfolders and files
        <DEM admin group>    Full control     this folder, subfolders and files
        <entitlement group>  Read & execute   this folder, subfolders and files

    Profile folder  \\<server>\<profile share>\<folder>    inheritance from the share root OFF
        NT AUTHORITY\SYSTEM  Full control     this folder, subfolders and files
        <DEM admin group>    Full control     this folder, subfolders and files
        CREATOR OWNER        Full control     subfolders and files only
        <entitlement group>  Read & execute + create folders (AppendData)   this folder only

    Removing inheritance also removes what new folders pick up from the share roots
    (for example Domain Users full control through CREATOR GROUP, or Everyone read on the
    config share). Content already copied into the config folder is reset to inherit only.

    Works on Windows file servers and on Samba shares that store Windows ACLs.
    Run from a Windows machine as an account that may change ACLs on the shares.
    Use -WhatIf first: it only prints the icacls commands. Check the result with Get-DemShareAcl.ps1.

.PARAMETER Targets
    One entry per pool: 'folder=group', e.g. 'pool-gpu1=GU_POOL_GPU1'. The folder must already
    exist on both shares.

.EXAMPLE
    .\Set-DemFolderAcl.ps1 -Server fs01.example.com -Domain CONTOSO -AdminGroup GG_DEM_Admins `
        -Targets 'pool-gpu1=GU_POOL_GPU1','pool-gpu2=GU_POOL_GPU2' -WhatIf

.NOTES
    Author: bjosoren - https://tech.iot-it.no
    Provided as is, without warranty. Test in a lab first.
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]  $Server,
    [Parameter(Mandatory)][string]  $Domain,          # NetBIOS name of the domain
    [Parameter(Mandatory)][string]  $AdminGroup,      # group that administers DEM
    [Parameter(Mandatory)][string[]]$Targets,         # 'folder=entitlement group'
    [string]$ConfigShare  = 'demcfg$',
    [string]$ProfileShare = 'demprf$',
    [switch]$WhatIf
)

$targetList = foreach ($t in $Targets) {
    $folder, $group = $t -split '=', 2
    if (-not $folder -or -not $group) { throw "Target '$t' must look like 'folder=group'" }
    @{ Folder = $folder.Trim(); Group = $group.Trim() }
}

$admin = "$Domain\$AdminGroup"

function Invoke-Icacls {
    param([string]$Path, [string[]]$IcaclsArgs)
    $line = "icacls `"$Path`" " + ($IcaclsArgs -join ' ')
    if ($WhatIf) { Write-Host "WHATIF  $line" -ForegroundColor Yellow; return }
    Write-Host $line -ForegroundColor Gray
    & icacls.exe $Path @IcaclsArgs
    if ($LASTEXITCODE -ne 0) { throw "icacls failed ($LASTEXITCODE) on $Path" }
}

foreach ($t in $targetList) {
    $grp = "$Domain\$($t.Group)"
    $cfg = "\\$Server\$ConfigShare\$($t.Folder)"
    $prf = "\\$Server\$ProfileShare\$($t.Folder)"

    foreach ($p in $cfg, $prf) {
        if (-not (Test-Path $p)) { throw "Folder not found: $p" }
    }

    Write-Host "`n== $($t.Folder) ==" -ForegroundColor Cyan

    # ---- Config folder: admins full control, users read & execute (whole tree)
    # Grant first, then remove inheritance - the other order would lock the running account out in between.
    Invoke-Icacls $cfg @('/grant:r', 'NT AUTHORITY\SYSTEM:(OI)(CI)F', "${admin}:(OI)(CI)F", "${grp}:(OI)(CI)RX")
    Invoke-Icacls $cfg @('/inheritance:r')
    # Copied content: drop any explicit entries, inherit from the folder only
    Invoke-Icacls "$cfg\*" @('/reset', '/t', '/c', '/q')

    # ---- Profile archive folder
    #   RX = read & execute, AD = create folders / append data. No (OI)(CI) = this folder only.
    Invoke-Icacls $prf @('/grant:r', 'NT AUTHORITY\SYSTEM:(OI)(CI)F', "${admin}:(OI)(CI)F", 'CREATOR OWNER:(OI)(CI)(IO)F', "${grp}:(RX,AD)")
    Invoke-Icacls $prf @('/inheritance:r')

    if (-not $WhatIf) {
        Write-Host "`nResult:" -ForegroundColor Cyan
        & icacls.exe $cfg
        & icacls.exe $prf
    }
}
