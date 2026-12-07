# Adobe Maintenance for ConfigMgr

Removes outdated Adobe Creative Cloud apps with the **Adobe uninstall tool**, then installs updates with
**Adobe Remote Update Manager (RUM)**. Runs as SYSTEM from a ConfigMgr Application.
**Acrobat and Reader are excluded**: the tool never updates or removes them.

| File | Purpose |
|---|---|
| `Invoke-AdobeMaintenance.ps1` | The tool (install program) |
| `AdobeMaintenance.config.xml` | Policy: which versions are "old", running-app behaviour, revision. Plain XML read as data, so it can be edited without re-signing the scripts |
| `Detect-AdobeMaintenance.ps1` | ConfigMgr detection script |
| `AdobeUninstaller.exe` | **You add this.** Admin Console > Packages > Tools > Adobe uninstall tool |
| `RemoteUpdateManager.exe` | **You add this.** Admin Console > Packages > Tools > Remote Update Manager (Windows). Used in preference to the copy Adobe packages install, which is only a fallback |

## What a run does

1. Lists installed CC apps (`AdobeUninstaller.exe --list --format=XML`), ignoring Acrobat (APRO) and Reader (RDR).
2. Marks a version as old when its base major version is below the `MinimumMajorVersion` on that app's `<App>`
   entry. Only apps with that attribute are ever removed. Defaults keep Adobe's N and N-1 base versions (table dated 15 Apr 2026).
3. With `RequireNewerInstalled = $true` (default), an old version is removed only when a newer kept version
   of the same app is installed. **Deploy the new major version first**: RUM only installs patches and minor
   updates, not major upgrades.
4. Runs `AdobeUninstaller.exe --products=SAP#Base,... --skipNotInstalled`, then lists again to confirm removal
   (Adobe does not document the tool's exit codes).
5. Runs `RemoteUpdateManager.exe --productVersions=<CC SAP codes> --action=list` (logged), then the same without
   `--action` to install. RUM updates Acrobat by default, so the tool always passes an explicit list: the installed
   Creative Cloud SAP codes, or the configured `<ProductVersion>` filter with APRO/RDR removed.
6. Writes `HKLM\SOFTWARE\AdobeMaintenance` (Revision, Result, LastExitCode, LastRunUtc, RemovedProducts, Detail).

## Exit codes

| Code | Meaning | ConfigMgr default |
|---|---|---|
| 0 | Done, or nothing to do | Success |
| 1618 | An Adobe app was running, so some work was skipped (RUM returned 2 or an uninstall didn't finish) | Fast Retry |
| 1603 | Failure (RUM returned 1, uninstall failed, tool missing, not elevated) | Failure |

## Logs

Both logs are in `C:\Windows\Temp`, kept out of the ConfigMgr client logs:

- `AdobeMaintenance.log`: this tool's log, CMTrace format, rolls over at 2 MB to `AdobeMaintenance.lo_`.
  RUM `[ERROR]` lines from each run are copied into it. If another process has the log locked, the run carries
  on in `AdobeMaintenance_<yyyyMMdd-HHmmss>_<PID>.log` in the same folder and says so on its first line.
- `RemoteUpdateManager.log`: RUM's own log. RUM writes it to `%TEMP%`, which is `C:\Windows\Temp` under SYSTEM.

Set `LogDirectory` in the config file to use a different folder for `AdobeMaintenance.log`.

## ConfigMgr Application

- **Deployment type:** Script Installer, content = this folder plus `AdobeUninstaller.exe` and `RemoteUpdateManager.exe`.
- **Installation program:**
  `powershell.exe -NoProfile -ExecutionPolicy Bypass -Command "& '.\Invoke-AdobeMaintenance.ps1'; exit $LASTEXITCODE"`

  Don't use `-File`. Where WDAC or AppLocker puts PowerShell in Constrained Language Mode, `-File` fails with
  "Cannot dot-source this command because it was defined in a different language mode" (exit code 1, shown as
  0x1 in Software Center). `& '...'` runs the signed script in its own scope, and `exit $LASTEXITCODE` passes
  its 0 / 1618 / 1603 back to ConfigMgr.
- **Detection method:** Script, PowerShell, paste `Detect-AdobeMaintenance.ps1`.
- **User experience:** Install for system, whether or not a user is logged on, Hidden. Max run time 120 minutes
  (RUM downloads can be large).
- **Return codes:** defaults already treat 1618 as Fast Retry.
- **Icon:** `ConfigMgr/AdobeMaintenance.ico` (16 to 256 px), or `ConfigMgr/AdobeMaintenance.png` (512 px, the
  largest ConfigMgr accepts) on the application's General Information / Software Center page.
- **Re-running:** bump `Revision` in both the config file and the detection script, then update content.
  To have a required deployment run again on a schedule without bumping the revision, set `$MaxAgeDays`
  in the detection script (e.g. 30).

### Target collection

[`ConfigMgr/AdobeProducts-Collection.wql`](ConfigMgr/AdobeProducts-Collection.wql) is a query-based device
collection of clients with any Creative Cloud app this tool manages installed (Acrobat/Reader alone don't qualify). It reads hardware
inventory (Add/Remove Programs, 32-bit and 64-bit), so a newly installed app shows up after the next inventory
cycle and collection evaluation. Photoshop Elements and Premiere Elements are excluded.

```powershell
$query = Get-Content .\ConfigMgr\AdobeProducts-Collection.wql -Raw
New-CMDeviceCollection -Name 'Adobe Maintenance - Adobe products installed' -LimitingCollectionName 'All Desktop and Server Clients' -RefreshType Both
Add-CMDeviceCollectionQueryMembershipRule -CollectionName 'Adobe Maintenance - Adobe products installed' -RuleName 'Adobe products in ARP' -QueryExpression $query
```

### Pilot first

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -Command "& '.\Invoke-AdobeMaintenance.ps1' -ReportOnly; exit $LASTEXITCODE"
```

This logs the inventory, what would be removed and what RUM reports as applicable. It changes nothing and writes no stamp.

## Things to check in your environment

- **Uninstaller XML format.** Adobe doesn't document the layout of `--list --format=XML`. The parser accepts any
  element with `SAPCode` and `BaseVersion` children or attributes, and falls back to the `--list` table. Run
  `AdobeUninstaller.exe --list --format=XML` on a test machine and check that the log's product list matches.
- **Process names** in the config are best effort. Check them against your builds.
- **Base versions** move every year. Review the `MinimumMajorVersion` values in `AdobeMaintenance.config.xml`
  when Adobe updates the base version table.
- **Config errors stop the run.** An invalid value (e.g. `Enabled="yes"` or an unknown `RunningAppAction`) fails
  with exit code 1603 and names the bad setting in the log. Check `-ReportOnly` after editing the XML.
- Plug-ins are not removed by the uninstall tool, and UWP apps (Fresco, Aero) can't be removed with it.
