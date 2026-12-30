# Test-GpuBlastSettings.ps1

A read-only PowerShell check that runs **inside a Horizon desktop with an NVIDIA GPU in passthrough** and reports whether the GPU and the Blast settings from a **DEM Horizon Smart Policy** are really active in the current session.

![PowerShell 5.1+](https://img.shields.io/badge/PowerShell-5.1%2B-blue)
![No admin rights](https://img.shields.io/badge/admin-not%20needed-green)
![License: MIT](https://img.shields.io/badge/License-MIT-yellow)

Blog post: [Omnissa Horizon – GPU passthrough desktops with automated builds](https://tech.iot-it.no/?p=26945)

---

## What it checks

| Area | Check |
|------|-------|
| Session | Connected over Blast, which client (`ViewClient_*` in `HKCU\Volatile Environment`) |
| AD | The computer's OU (the DEM GPO only applies when the computer is in the right OU) |
| GPU | NVIDIA card present, model, driver version, `nvidia-smi` works |
| Encoder | Blast encodes on NVENC right now (`nvidia-smi encodersessions`): codec, resolution, FPS, latency |
| Policy | The Smart Policy values DEM wrote for this session in `HKCU\SOFTWARE\Policies\Omnissa\Horizon\Blast\Config\<session id>` |
| Effective | What Blast actually uses, from the session's `Blast-Worker-SessionId<n>.log`: max FPS, encoder (NVENC or software), H.264/HEVC, 4:4:4 |
| DEM | DEM agent settings from `HKCU\SOFTWARE\Policies\Immidio\Flex Profiles\Arguments`, optional Smart Policy lines from `FlexEngine.log` |

Writes an HTML (default) or CSV report to your Documents folder. Exit code `0` = no FAIL, `1` = at least one FAIL.

---

## Requirements

- Windows PowerShell 5.1 or PowerShell 7, as a **standard user** in the session you want to check
- NVIDIA driver installed (`nvidia-smi` in `C:\Windows\System32`)
- Tested with Horizon Agent 2609, DEM 2609, GeForce and NVIDIA RTX Enterprise drivers in DirectPath I/O

---

## Usage

```powershell
# Expected values picked from the computer name (RTX / QUADRO profile in the script)
powershell -ExecutionPolicy Bypass -File .\Test-GpuBlastSettings.ps1

# Give the expected values yourself
.\Test-GpuBlastSettings.ps1 -Desktop None -ExpectedGpu 'RTX 4000 Ada' -ExpectedDriver 621.47 `
    -ExpectedOu 'OU=GPU,OU=Desktops,DC=example,DC=com'

# CSV instead of HTML
.\Test-GpuBlastSettings.ps1 -ReportFormat Csv -ReportPath $env:TEMP\blast.csv
```

Edit the `$desktopProfiles` table at the top of the script to match your own desktops.

| Parameter | Default | Description |
|-----------|---------|-------------|
| `-Desktop` | `Auto` | `Auto` (from the computer name), `Rtx`, `Quadro` or `None` |
| `-ExpectedGpu` / `-ExpectedDriver` / `-ExpectedOu` | from the profile | Expected GPU name, driver version and OU |
| `-ExpectedMaxFps` | `60` | Max frame rate the Smart Policy sets |
| `-ExpectH264` / `-ExpectHevc` / `-ExpectHighColor` / `-ExpectBlastCodec` | `$true` | Expected Smart Policy codec settings |
| `-ExpectedJpgMid` | `35` | Expected JPG/PNG mid quality |
| `-SampleSeconds` | `6` | How long to sample `nvidia-smi encodersessions` |
| `-FlexEngineLog` | – | Path to the user's `FlexEngine.log` |
| `-ReportFormat` / `-ReportPath` | `Html` / Documents | Report format and path |

---

## Reading the result

| You see | Meaning |
|---------|---------|
| Policy FAIL "No Blast Smart Policy key" | DEM didn't apply the Smart Policy: check that the DEM GPO reaches the computer's OU, the policy conditions, then reconnect |
| Effective max FPS 30 while the policy says 60 | Same cause - Blast runs with its defaults |
| Encoder shows software instead of NVIDIA NvEnc | Blast doesn't use the GPU: check the driver and that the NVIDIA card is the active adapter |
| HEVC allowed but H.264 in use | Normal when the client doesn't allow or can't decode HEVC |

---

## License

MIT - see [LICENSE](LICENSE)

## Author

bjosoren - [tech.iot-it.no](https://tech.iot-it.no)
