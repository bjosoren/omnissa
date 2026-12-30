# Set-DemFolderAcl.ps1

A PowerShell script that sets explicit NTFS permissions on the **Omnissa DEM** config and profile archive folders of one or more desktop pools, with inheritance from the share root turned off.

![PowerShell 5.1+](https://img.shields.io/badge/PowerShell-5.1%2B-blue)
![WhatIf](https://img.shields.io/badge/-WhatIf-supported-green)
![License: MIT](https://img.shields.io/badge/License-MIT-yellow)

Blog post: [Omnissa Horizon – GPU passthrough desktops with automated builds](https://tech.iot-it.no/?p=26945)

---

## Why

New folders on a DEM share inherit from the share root. On my file server that gave Domain Users full control of a new pool folder and left the pool's users without access to the profile folder. This script sets the same pattern on every pool folder:

| Folder | Who | Permission | Applies to |
|--------|-----|------------|------------|
| Config `\\<server>\demcfg$\<pool>` | SYSTEM, DEM admins | Full control | this folder, subfolders and files |
| | pool entitlement group | Read & execute | this folder, subfolders and files |
| Profile `\\<server>\demprf$\<pool>` | SYSTEM, DEM admins | Full control | this folder, subfolders and files |
| | CREATOR OWNER | Full control | subfolders and files only |
| | pool entitlement group | Read & execute + create folders | this folder only |

Content already copied into the config folder is reset to inherit only.

---

## Usage

```powershell
# Print the icacls commands only
.\Set-DemFolderAcl.ps1 -Server fs01.example.com -Domain CONTOSO -AdminGroup GG_DEM_Admins `
    -Targets 'pool-gpu1=GU_POOL_GPU1','pool-gpu2=GU_POOL_GPU2' -WhatIf

# Apply
.\Set-DemFolderAcl.ps1 -Server fs01.example.com -Domain CONTOSO -AdminGroup GG_DEM_Admins `
    -Targets 'pool-gpu1=GU_POOL_GPU1','pool-gpu2=GU_POOL_GPU2'
```

| Parameter | Default | Description |
|-----------|---------|-------------|
| `-Server` | required | File server with the DEM shares |
| `-Domain` | required | NetBIOS name of the domain |
| `-AdminGroup` | required | Group that administers DEM |
| `-Targets` | required | One `folder=entitlement group` per pool. The folder must exist on both shares |
| `-ConfigShare` / `-ProfileShare` | `demcfg$` / `demprf$` | Share names |
| `-WhatIf` | – | Print the commands, change nothing |

Run from a Windows machine as an account that may change ACLs on the shares. Works on Windows file servers and on Samba shares that store Windows ACLs (`icacls` against the UNC path). Check the result with [Get-DemShareAcl.ps1](../Get-DemShareAcl).

---

## License

MIT - see [LICENSE](LICENSE)

## Author

bjosoren - [tech.iot-it.no](https://tech.iot-it.no)
