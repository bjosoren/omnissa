# Get-DemShareAcl.ps1

A read-only PowerShell script that documents the NTFS permissions on the **Omnissa DEM** config and profile shares (and any other share roots you give it) as an HTML and a CSV report.

![PowerShell 5.1+](https://img.shields.io/badge/PowerShell-5.1%2B-blue)
![Read-only](https://img.shields.io/badge/changes-none-green)
![License: MIT](https://img.shields.io/badge/License-MIT-yellow)

Blog post: [Omnissa Horizon – GPU passthrough desktops with automated builds](https://tech.iot-it.no/?p=26945)

---

## What it does

- Walks each share root down to `-MaxDepth` (0 = share root, 1 = pool folder, 2 = user folder)
- Per folder: owner, whether inheritance is turned off, and every access entry with **who, rights, allow/deny, inherited or explicit, and "Applies to"** in the same words as the Windows Advanced Security dialog
- Findings:
  - folders where no entitlement group (`-GroupPattern`) has access
  - broad groups (Everyone, Authenticated Users, Domain Users, Users) with more than read
  - SIDs that don't resolve (deleted accounts, or Samba Unix SIDs like `S-1-22-1-0` = Unix root)
  - profile folders without CREATOR OWNER, user folders not owned by that user
- Works against Windows file servers and Samba shares that store Windows ACLs

---

## Usage

```powershell
# demcfg$, demprf$ and hzredir$ on the server
.\Get-DemShareAcl.ps1 -Server fs01.example.com

# Only the pool folders of one share
.\Get-DemShareAcl.ps1 -Server fs01.example.com -MaxDepth 1 -Roots '\\fs01.example.com\demcfg$'
```

| Parameter | Default | Description |
|-----------|---------|-------------|
| `-Server` | required | File server with the DEM shares |
| `-Roots` | `demcfg$`, `demprf$`, `hzredir$` on `-Server` | Share roots to walk |
| `-ProfileShare` | `demprf$` | Share where user folders should be owned by the user |
| `-MaxDepth` | `2` | How deep to walk |
| `-GroupPattern` | `^(.*\\)?(GU\|GG\|GS)_` | Regex for entitlement/access groups |
| `-OutDir` | Documents | Where the HTML and CSV go |

Changes nothing. Run as an account that can read the permissions. Use [Set-DemFolderAcl.ps1](../Set-DemFolderAcl) to fix new pool folders.

---

## License

MIT - see [LICENSE](LICENSE)

## Author

bjosoren - [tech.iot-it.no](https://tech.iot-it.no)
