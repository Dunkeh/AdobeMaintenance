##############################################################
#DOC-AdobeMaintenanceTool
#V1.0.0
#Created by Ben Woods
#
##############################################################
# Description:
# This script finds installed Adobe Creative Cloud apps and Acrobat/Reader, removes outdated
# Creative Cloud versions with the Adobe uninstall tool, then installs updates with Adobe
# Remote Update Manager (RUM). Built to deploy as a ConfigMgr script application, with policy
# read from AdobeMaintenance.config.psd1. AdobeUninstaller.exe and RemoteUpdateManager.exe are
# shipped in the package next to this script. Switches can be combined:
#   -ReportOnly       Logs what would be removed and updated without changing anything
#   -SkipUninstall    Installs updates only
#   -SkipUpdate       Removes old versions only
#   -RunningAppAction Continue, Defer or Close when an Adobe app is running
#   -ProductVersions  Limits RUM to these products, e.g. PHSP,ILST#29.0
#   -Revision         Overrides the revision written to the registry stamp
##############################################################
# Changelog:
# 05/12/2026 - Created initial script
##############################################################

<#
.SYNOPSIS
    Finds installed Adobe products, removes outdated Creative Cloud versions with the Adobe uninstall
    tool, then installs updates with Adobe Remote Update Manager (RUM). Built to run from ConfigMgr.

.DESCRIPTION
    1. Lists installed Creative Cloud apps with "AdobeUninstaller.exe --list --format=XML" and finds
       Acrobat / Reader from the Windows uninstall registry.
    2. Marks a version as old when its base major version is below the minimum in the config file
       (and, optionally, when a newer side-by-side version is installed). By default an old version
       is only removed when a newer, kept version of the same app is installed.
    3. Removes old versions with "AdobeUninstaller.exe --products=SAP#Base,... --skipNotInstalled",
       then lists again to check that they are gone.
    4. Runs RemoteUpdateManager.exe from the package folder (falling back to the copy Adobe packages
       install) to install patches and minor updates (RUM does not do major
       upgrades). When the Creative Cloud desktop app is missing, Acrobat/Reader are updated with
       --productVersions=APRO, as Adobe requires.
    5. Writes a result stamp to the registry for the ConfigMgr detection script.

    Exit codes (for ConfigMgr):
        0     Success: nothing to do, or everything done.
        1618  Retry: an Adobe app was running, so some work could not be done (ConfigMgr Fast Retry).
        1603  Failure: see the log.

    Log: C:\Windows\CCM\Logs\AdobeMaintenance.log (CMTrace format), or C:\Windows\Logs\AdobeMaintenance.
    RUM's own log (%TEMP%\RemoteUpdateManager.log, C:\Windows\Temp when run as SYSTEM) is copied
    next to it after each run.

.PARAMETER ConfigPath
    Policy file. Defaults to AdobeMaintenance.config.psd1 next to this script.

.PARAMETER Revision
    Overrides the Revision in the config file. It is written to the registry stamp on success.

.PARAMETER RunningAppAction
    Overrides the config: Continue, Defer or Close.

.PARAMETER ProductVersions
    Overrides the config's RUM --productVersions filter, e.g. PHSP,ILST#29.0

.PARAMETER SkipUninstall
    Do not remove anything.

.PARAMETER SkipUpdate
    Do not run RUM.

.PARAMETER ReportOnly
    Find products and log what would be removed and updated, but change nothing.
    Runs RUM with --action=list only. Writes no registry stamp.

.EXAMPLE
    powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\Invoke-AdobeMaintenance.ps1

.EXAMPLE
    powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\Invoke-AdobeMaintenance.ps1 -ReportOnly
#>
[CmdletBinding()]
param(
    [string]$ConfigPath,
    [string]$Revision,
    [ValidateSet('Continue', 'Defer', 'Close')]
    [string]$RunningAppAction,
    [string[]]$ProductVersions,
    [switch]$SkipUninstall,
    [switch]$SkipUpdate,
    [switch]$ReportOnly
)

#region 64-bit relaunch -------------------------------------------------------------------------
# ConfigMgr can start scripts in 32-bit PowerShell. Relaunch in 64-bit so registry and
# Program Files paths are the native ones.
if ([Environment]::Is64BitOperatingSystem -and -not [Environment]::Is64BitProcess) {
    $ps64 = Join-Path $env:windir 'sysnative\WindowsPowerShell\v1.0\powershell.exe'
    $relaunchArgs = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', "`"$PSCommandPath`"")
    foreach ($kv in $PSBoundParameters.GetEnumerator()) {
        if ($kv.Value -is [System.Management.Automation.SwitchParameter]) {
            if ($kv.Value.IsPresent) { $relaunchArgs += "-$($kv.Key)" }
        }
        elseif ($kv.Value -is [array]) {
            $relaunchArgs += "-$($kv.Key)"
            $relaunchArgs += ($kv.Value -join ',')
        }
        else {
            $relaunchArgs += "-$($kv.Key)"
            $relaunchArgs += "`"$($kv.Value)`""
        }
    }
    $child = Start-Process -FilePath $ps64 -ArgumentList $relaunchArgs -Wait -PassThru -NoNewWindow
    exit $child.ExitCode
}
#endregion

$ErrorActionPreference = 'Stop'

# $PSScriptRoot is empty in param() defaults on Windows PowerShell 5.1, so resolve paths here.
$ScriptDir = if ($PSScriptRoot) { $PSScriptRoot } else { Split-Path -Parent $MyInvocation.MyCommand.Path }
if (-not $ConfigPath) { $ConfigPath = Join-Path $ScriptDir 'AdobeMaintenance.config.psd1' }

$ExitSuccess = 0
$ExitRetry   = 1618
$ExitFailure = 1603

$RumDefaultPath = Join-Path ${env:ProgramFiles(x86)} 'Common Files\Adobe\OOBE_Enterprise\RemoteUpdateManager\RemoteUpdateManager.exe'
$CcdPaths = @(
    (Join-Path $env:ProgramFiles 'Adobe\Adobe Creative Cloud\ACC\Creative Cloud.exe'),
    (Join-Path ${env:ProgramFiles(x86)} 'Adobe\Adobe Creative Cloud\ACC\Creative Cloud.exe')
)

#region Logging ---------------------------------------------------------------------------------
$script:LogFile = $null

function Initialize-Log {
    param([string]$Directory)
    if (-not $Directory) {
        $ccmLogs = Join-Path $env:windir 'CCM\Logs'
        $Directory = if (Test-Path $ccmLogs) { $ccmLogs } else { Join-Path $env:windir 'Logs\AdobeMaintenance' }
    }
    if (-not (Test-Path $Directory)) { New-Item -Path $Directory -ItemType Directory -Force | Out-Null }
    $script:LogDirectory = $Directory
    $script:LogFile = Join-Path $Directory 'AdobeMaintenance.log'

    # Roll over at 2 MB, keeping one previous file (CMTrace convention).
    if ((Test-Path $script:LogFile) -and (Get-Item $script:LogFile).Length -gt 2MB) {
        Move-Item -Path $script:LogFile -Destination ([IO.Path]::ChangeExtension($script:LogFile, '.lo_')) -Force
    }
}

function Write-Log {
    param(
        [Parameter(Mandatory)][AllowEmptyString()][string]$Message,
        [ValidateSet('Info', 'Warning', 'Error')][string]$Severity = 'Info'
    )
    $type = @{ Info = 1; Warning = 2; Error = 3 }[$Severity]
    $now = Get-Date
    $bias = [TimeZoneInfo]::Local.GetUtcOffset($now).TotalMinutes
    $biasText = if ($bias -ge 0) { "+$bias" } else { "$bias" }
    $line = '<![LOG[{0}]LOG]!><time="{1}{2}" date="{3}" component="AdobeMaintenance" context="" type="{4}" thread="{5}" file="">' -f `
        $Message, $now.ToString('HH:mm:ss.fff'), $biasText, $now.ToString('MM-dd-yyyy'), $type, $PID
    if ($script:LogFile) { Add-Content -Path $script:LogFile -Value $line -Encoding UTF8 }
    Write-Host "[$Severity] $Message"
}
#endregion

#region Helpers ---------------------------------------------------------------------------------
function Invoke-NativeCommand {
    param(
        [Parameter(Mandatory)][string]$FilePath,
        [string[]]$ArgumentList = @()
    )
    Write-Log "Running: `"$FilePath`" $($ArgumentList -join ' ')"
    # Windows PowerShell turns redirected stderr into errors; don't let that stop the script.
    $ErrorActionPreference = 'Continue'
    $output = & $FilePath @ArgumentList 2>&1 | ForEach-Object { "$_" }
    $code = $LASTEXITCODE
    [pscustomobject]@{ ExitCode = $code; Output = @($output) }
}

function ConvertTo-Version {
    param([string]$Text)
    if ($Text -match '(\d+(?:\.\d+){0,3})') {
        $v = $Matches[1]
        if ($v -notmatch '\.') { $v += '.0' }
        return [version]$v
    }
    return $null
}

function Get-XmlChildValue {
    param([System.Xml.XmlNode]$Node, [string[]]$Names)
    foreach ($name in $Names) {
        foreach ($child in $Node.ChildNodes) {
            if ($child.NodeType -eq 'Element' -and $child.LocalName -ieq $name) { return $child.InnerText.Trim() }
        }
        if ($Node.Attributes) {
            foreach ($attr in $Node.Attributes) {
                if ($attr.LocalName -ieq $name) { return $attr.Value.Trim() }
            }
        }
    }
    return $null
}

function New-ProductRecord {
    param([string]$SAPCode, [string]$BaseVersion, [string]$ProductVersion, [string]$Name)
    [pscustomobject]@{
        SAPCode        = $SAPCode.ToUpperInvariant()
        BaseVersion    = $BaseVersion
        Version        = ConvertTo-Version $BaseVersion
        ProductVersion = $ProductVersion
        Name           = $Name
    }
}

# Adobe does not document the XML layout of "--list --format=XML", so this accepts any element
# that has a SAPCode and a BaseVersion, as child elements or attributes.
function ConvertFrom-UninstallerXml {
    param([string]$Text)
    $start = $Text.IndexOf('<')
    $end = $Text.LastIndexOf('>')
    if ($start -lt 0 -or $end -le $start) { return @() }
    $xmlText = $Text.Substring($start, $end - $start + 1)

    $doc = $null
    try { $doc = [xml]$xmlText }
    catch {
        $body = $xmlText -replace '<\?xml[^>]*\?>', ''
        try { $doc = [xml]"<root>$body</root>" } catch { return @() }
    }

    $records = foreach ($node in $doc.SelectNodes('//*')) {
        $sap  = Get-XmlChildValue $node @('SAPCode', 'SAP')
        $base = Get-XmlChildValue $node @('BaseVersion')
        if ($sap -and $base) {
            New-ProductRecord -SAPCode $sap -BaseVersion $base `
                -ProductVersion (Get-XmlChildValue $node @('ProductVersion', 'prodVersion', 'Version')) `
                -Name (Get-XmlChildValue $node @('ProductName', 'DisplayName', 'Name'))
        }
    }
    return @($records)
}

# Fallback for the table that "--list" prints: find a known SAP code, then the first version after it.
function ConvertFrom-UninstallerTable {
    param([string[]]$Lines, [string[]]$KnownSapCodes)
    $records = foreach ($line in $Lines) {
        $tokens = @($line -split '[\s\|]+' | Where-Object { $_ })
        for ($i = 0; $i -lt $tokens.Count - 1; $i++) {
            if ($KnownSapCodes -contains $tokens[$i]) {
                $version = $tokens[($i + 1)..($tokens.Count - 1)] | Where-Object { $_ -match '^\d+(\.\d+)+$' } | Select-Object -First 1
                if ($version) { New-ProductRecord -SAPCode $tokens[$i] -BaseVersion $version -ProductVersion $null -Name $null }
                break
            }
        }
    }
    return @($records)
}

function Get-CreativeCloudProduct {
    param([string]$UninstallerPath, [string[]]$KnownSapCodes)
    $result = Invoke-NativeCommand -FilePath $UninstallerPath -ArgumentList @('--list', '--format=XML')
    $text = $result.Output -join "`n"
    $products = @(ConvertFrom-UninstallerXml -Text $text)

    if ($products.Count -eq 0) {
        $table = Invoke-NativeCommand -FilePath $UninstallerPath -ArgumentList @('--list')
        $products = @(ConvertFrom-UninstallerTable -Lines $table.Output -KnownSapCodes $KnownSapCodes)
        if ($products.Count -gt 0) {
            Write-Log 'XML list could not be read; product list taken from the table output instead. Check it below.' -Severity Warning
        }
        elseif ($result.ExitCode -ne 0 -and $table.ExitCode -ne 0) {
            $result.Output | ForEach-Object { Write-Log "  uninstaller: $_" -Severity Warning }
            throw "AdobeUninstaller.exe --list failed with exit code $($result.ExitCode)."
        }
    }

    # One record per SAP code + base version.
    $products | Sort-Object SAPCode, BaseVersion -Unique
}

function Get-AcrobatInstall {
    $keys = @(
        'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*',
        'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\*'
    )
    Get-ItemProperty -Path $keys -ErrorAction SilentlyContinue |
        Where-Object { $_.DisplayName -match '^Adobe Acrobat' -and $_.Publisher -match 'Adobe' } |
        Select-Object DisplayName, DisplayVersion
}

function Get-RunningAdobeProcess {
    param([string[]]$SapCodes)
    $names = @(foreach ($sap in $SapCodes) { if ($Config.Processes.ContainsKey($sap)) { $Config.Processes[$sap] } }) |
        Sort-Object -Unique
    if (-not $names) { return @() }
    @(Get-Process -Name $names -ErrorAction SilentlyContinue)
}

function Resolve-RunningApps {
    # Returns $true to go ahead, $false to defer.
    param([string[]]$SapCodes, [string]$Stage)
    $running = Get-RunningAdobeProcess -SapCodes $SapCodes
    if ($running.Count -eq 0) { return $true }

    $list = ($running | ForEach-Object { "$($_.ProcessName) (PID $($_.Id))" }) -join ', '
    if ($ReportOnly) {
        Write-Log "$Stage`: Adobe apps are running ($list). RunningAppAction=$script:AppAction would apply." -Severity Warning
        return $true
    }
    switch ($script:AppAction) {
        'Defer' {
            Write-Log "$Stage`: Adobe apps are running ($list). RunningAppAction=Defer, so nothing will change this run." -Severity Warning
            return $false
        }
        'Close' {
            Write-Log "$Stage`: closing running Adobe apps: $list" -Severity Warning
            if (-not $ReportOnly) {
                $running | Stop-Process -Force -ErrorAction SilentlyContinue
                Start-Sleep -Seconds 5
            }
            return $true
        }
        default {
            Write-Log "$Stage`: Adobe apps are running ($list). Work on them may fail; the run will ask ConfigMgr to retry." -Severity Warning
            return $true
        }
    }
}

function Set-ResultStamp {
    param([string]$Result, [int]$ExitCode, [string]$Removed, [string]$Detail)
    if ($ReportOnly) { return }
    try {
        $key = $Config.RegistryKey
        if (-not (Test-Path $key)) { New-Item -Path $key -Force | Out-Null }
        $values = @{
            Revision        = $script:RunRevision
            Result          = $Result
            LastExitCode    = $ExitCode
            LastRunUtc      = (Get-Date).ToUniversalTime().ToString('o')
            RemovedProducts = $Removed
            Detail          = $Detail
        }
        foreach ($name in $values.Keys) {
            New-ItemProperty -Path $key -Name $name -Value ([string]$values[$name]) -PropertyType String -Force | Out-Null
        }
    }
    catch {
        Write-Log "Could not write result stamp to $($Config.RegistryKey): $($_.Exception.Message)" -Severity Error
    }
}

function Save-RumLog {
    param([int]$LinesBefore)
    $rumLog = Join-Path $env:TEMP 'RemoteUpdateManager.log'
    if (-not (Test-Path $rumLog)) {
        Write-Log "RUM log not found at $rumLog." -Severity Warning
        return
    }
    $lines = @(Get-Content -Path $rumLog -ErrorAction SilentlyContinue)
    $newLines = if ($lines.Count -gt $LinesBefore) { $lines[$LinesBefore..($lines.Count - 1)] } else { @() }
    $newLines | Where-Object { $_ -match '\[ERROR\]' } | ForEach-Object { Write-Log "  RUM log: $_" -Severity Warning }

    $copy = Join-Path $script:LogDirectory ("AdobeRUM_{0}.log" -f (Get-Date -Format 'yyyyMMdd-HHmmss'))
    Copy-Item -Path $rumLog -Destination $copy -Force
    Write-Log "Copied RUM log to $copy"
    Get-ChildItem -Path $script:LogDirectory -Filter 'AdobeRUM_*.log' |
        Sort-Object LastWriteTime -Descending | Select-Object -Skip 10 | Remove-Item -Force -ErrorAction SilentlyContinue
}
#endregion

#region Main ------------------------------------------------------------------------------------
$failed = $false
$retry = $false
$removedText = ''
$notes = New-Object System.Collections.Generic.List[string]

try {
    if (-not (Test-Path $ConfigPath)) { throw "Config file not found: $ConfigPath" }
    $Config = Import-PowerShellDataFile -Path $ConfigPath

    Initialize-Log -Directory $Config.LogDirectory
    $script:RunRevision = if ($Revision) { $Revision } else { $Config.Revision }
    $script:AppAction = if ($RunningAppAction) { $RunningAppAction } else { $Config.RunningAppAction }
    if (-not $script:AppAction) { $script:AppAction = 'Continue' }

    Write-Log ('=' * 70)
    Write-Log "Adobe maintenance started. Revision=$script:RunRevision RunningAppAction=$script:AppAction ReportOnly=$ReportOnly User=$([Security.Principal.WindowsIdentity]::GetCurrent().Name)"

    $isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
    if (-not $isAdmin) { throw 'The Adobe tools need administrator rights. Run as SYSTEM or an elevated administrator.' }

    $doUninstall = $Config.Uninstall.Enabled -and -not $SkipUninstall
    $doUpdate = $Config.Update.Enabled -and -not $SkipUpdate
    $minMajor = $Config.Uninstall.MinimumMajorVersion
    $knownSap = @($minMajor.Keys) + @($Config.Processes.Keys) | Sort-Object -Unique

    # ---- Inventory -------------------------------------------------------------------------
    $uninstallerPath = Join-Path $ScriptDir 'AdobeUninstaller.exe'
    $haveUninstaller = Test-Path $uninstallerPath
    if (-not $haveUninstaller -and $doUninstall) {
        throw "AdobeUninstaller.exe not found next to the script ($uninstallerPath). Add it to the content, or run with -SkipUninstall."
    }

    $products = @()
    if ($haveUninstaller) {
        $products = @(Get-CreativeCloudProduct -UninstallerPath $uninstallerPath -KnownSapCodes $knownSap)
        Write-Log "Creative Cloud products found: $($products.Count)"
        foreach ($p in $products) {
            Write-Log ("  {0,-6} base {1,-10} version {2,-14} {3}" -f $p.SAPCode, $p.BaseVersion, $p.ProductVersion, $p.Name)
        }
    }
    else {
        Write-Log 'AdobeUninstaller.exe not present; skipping the Creative Cloud product list.' -Severity Warning
    }

    $acrobat = @(Get-AcrobatInstall)
    foreach ($a in $acrobat) { Write-Log "  Acrobat/Reader: $($a.DisplayName) $($a.DisplayVersion)" }
    $ccdPresent = [bool]($CcdPaths | Where-Object { Test-Path $_ })
    Write-Log "Creative Cloud desktop app installed: $ccdPresent"

    # ---- Decide what is old ----------------------------------------------------------------
    $toRemove = New-Object System.Collections.Generic.List[object]
    if ($doUninstall) {
        $candidates = $products | Where-Object { $_.Version -and $minMajor.ContainsKey($_.SAPCode) }
        foreach ($group in ($candidates | Group-Object SAPCode)) {
            $min = [int]$minMajor[$group.Name]
            $sorted = @($group.Group | Sort-Object Version -Descending)
            $newest = $sorted[0]
            foreach ($p in $sorted) {
                $reason = $null
                if ($p.Version.Major -lt $min) { $reason = "major version $($p.Version.Major) is below the minimum $min" }
                elseif ($Config.Uninstall.KeepOnlyLatest -and $p.Version -lt $newest.Version) { $reason = "newer base $($newest.BaseVersion) is installed" }
                if (-not $reason) { continue }

                $keptNewer = $sorted | Where-Object {
                    $_.Version -gt $p.Version -and $_.Version.Major -ge $min -and
                    (-not $Config.Uninstall.KeepOnlyLatest -or $_.Version -eq $newest.Version)
                }
                if ($Config.Uninstall.RequireNewerInstalled -and -not $keptNewer) {
                    Write-Log "Keeping $($p.SAPCode)#$($p.BaseVersion) ($reason) because no newer version is installed. Deploy the current version first." -Severity Warning
                    continue
                }
                Write-Log "Old version: $($p.SAPCode)#$($p.BaseVersion) - $reason."
                $toRemove.Add($p)
            }
        }
        if ($toRemove.Count -eq 0) { Write-Log 'No old versions to remove.' }
    }

    $installedSap = @($products.SAPCode) + $(if ($acrobat.Count) { 'APRO' }) | Where-Object { $_ } | Sort-Object -Unique

    # ---- Running apps ----------------------------------------------------------------------
    $touchSap = @()
    if ($toRemove.Count) { $touchSap += $toRemove.SAPCode }
    if ($doUpdate) { $touchSap += $installedSap }
    $touchSap = @($touchSap | Sort-Object -Unique)
    if ($touchSap.Count -and -not (Resolve-RunningApps -SapCodes $touchSap -Stage 'Pre-check')) {
        $retry = $true
        $notes.Add('Deferred: Adobe apps were running')
        $doUninstall = $false
        $doUpdate = $false
        $toRemove.Clear()
    }

    # ---- Uninstall -------------------------------------------------------------------------
    if ($doUninstall -and $toRemove.Count) {
        $productArg = ($toRemove | ForEach-Object { "$($_.SAPCode)#$($_.BaseVersion)" }) -join ','
        if ($ReportOnly) {
            Write-Log "ReportOnly: would run AdobeUninstaller.exe --products=$productArg --skipNotInstalled"
        }
        else {
            $un = Invoke-NativeCommand -FilePath $uninstallerPath -ArgumentList @("--products=$productArg", '--skipNotInstalled')
            $un.Output | Where-Object { $_ } | ForEach-Object { Write-Log "  uninstaller: $_" }
            Write-Log "AdobeUninstaller.exe exit code: $($un.ExitCode)"

            # Exit codes are not documented, so check the result by listing again.
            $after = @(Get-CreativeCloudProduct -UninstallerPath $uninstallerPath -KnownSapCodes $knownSap)
            $stillThere = @($toRemove | Where-Object {
                    $r = $_
                    $after | Where-Object { $_.SAPCode -eq $r.SAPCode -and $_.BaseVersion -eq $r.BaseVersion }
                })
            $gone = @($toRemove | Where-Object { $stillThere -notcontains $_ })
            $removedText = ($gone | ForEach-Object { "$($_.SAPCode)#$($_.BaseVersion)" }) -join ','
            if ($gone.Count) { Write-Log "Removed: $removedText" }

            if ($stillThere.Count) {
                $left = ($stillThere | ForEach-Object { "$($_.SAPCode)#$($_.BaseVersion)" }) -join ','
                if ((Get-RunningAdobeProcess -SapCodes $stillThere.SAPCode).Count) {
                    Write-Log "Still installed (app running): $left" -Severity Warning
                    $retry = $true
                }
                else {
                    Write-Log "Still installed after uninstall: $left" -Severity Error
                    $failed = $true
                }
                $notes.Add("Not removed: $left")
            }
            $products = $after
            $installedSap = @($products.SAPCode) + $(if ($acrobat.Count) { 'APRO' }) | Where-Object { $_ } | Sort-Object -Unique
        }
    }

    # ---- Update with RUM -------------------------------------------------------------------
    if ($doUpdate) {
        # Prefer the copy shipped in the ConfigMgr package; fall back to the one Adobe packages install.
        $bundledRum = Join-Path $ScriptDir 'RemoteUpdateManager.exe'
        $rumPath = @($bundledRum, $RumDefaultPath) | Where-Object { Test-Path $_ } | Select-Object -First 1
        if ($rumPath -and $rumPath -ne $bundledRum) {
            Write-Log "RemoteUpdateManager.exe is not in the package; using the installed copy instead." -Severity Warning
        }
        $haveProducts = ($products.Count -gt 0) -or ($acrobat.Count -gt 0) -or $ccdPresent

        if (-not $haveProducts) {
            Write-Log 'No Adobe products found; nothing to update.'
        }
        elseif (-not $rumPath) {
            Write-Log "RemoteUpdateManager.exe not found next to the script ($bundledRum) or at $RumDefaultPath. Add it to the ConfigMgr package content." -Severity Error
            $failed = $true
        }
        else {
            Write-Log "Using RUM: $rumPath"
            $filter = if ($ProductVersions) { $ProductVersions } else { @($Config.Update.ProductVersions) }
            $filter = @($filter | Where-Object { $_ })

            $passes = @()
            if ($filter.Count) {
                $passes += @{ Name = 'Filtered'; Args = @("--productVersions=$($filter -join ',')") }
            }
            else {
                if ($ccdPresent -or $products.Count) { $passes += @{ Name = 'All products'; Args = @() } }
                # Without the Creative Cloud desktop app, Acrobat/Reader need --productVersions=APRO.
                if (-not $ccdPresent -and $acrobat.Count) { $passes += @{ Name = 'Acrobat/Reader'; Args = @('--productVersions=APRO') } }
            }

            $rumLog = Join-Path $env:TEMP 'RemoteUpdateManager.log'
            $linesBefore = if (Test-Path $rumLog) { @(Get-Content $rumLog -ErrorAction SilentlyContinue).Count } else { 0 }

            foreach ($pass in $passes) {
                $isAcrobatOnly = $pass.Args -contains '--productVersions=APRO'
                # --action isn't supported for Acrobat/Reader, so skip the list step for that pass.
                if (-not $isAcrobatOnly) {
                    $list = Invoke-NativeCommand -FilePath $rumPath -ArgumentList (@($pass.Args) + '--action=list')
                    $list.Output | Where-Object { $_ } | ForEach-Object { Write-Log "  RUM list: $_" }
                }
                if ($ReportOnly) {
                    Write-Log "ReportOnly: would run RUM ($($pass.Name)) $($pass.Args -join ' ')"
                    continue
                }

                # No --action: RUM downloads and installs, including Acrobat when the desktop app is present.
                $rum = Invoke-NativeCommand -FilePath $rumPath -ArgumentList $pass.Args
                $rum.Output | Where-Object { $_ } | ForEach-Object { Write-Log "  RUM: $_" }
                switch ($rum.ExitCode) {
                    0 { Write-Log "RUM ($($pass.Name)): updates installed, or already up to date." }
                    2 {
                        if ((Get-RunningAdobeProcess -SapCodes $installedSap).Count) {
                            Write-Log "RUM ($($pass.Name)) returned 2: some updates failed while Adobe apps were running." -Severity Warning
                            $retry = $true
                        }
                        else {
                            Write-Log "RUM ($($pass.Name)) returned 2: one or more updates could not be installed." -Severity Error
                            $failed = $true
                        }
                        $notes.Add("RUM $($pass.Name) exit 2")
                    }
                    default {
                        Write-Log "RUM ($($pass.Name)) returned $($rum.ExitCode): generic error (network, or a damaged Adobe install)." -Severity Error
                        $failed = $true
                        $notes.Add("RUM $($pass.Name) exit $($rum.ExitCode)")
                    }
                }
            }
            Save-RumLog -LinesBefore $linesBefore
        }
    }
}
catch {
    if (-not $script:LogFile) { try { Initialize-Log -Directory $null } catch { } }
    Write-Log "Fatal: $($_.Exception.Message)" -Severity Error
    Write-Log "  at $($_.InvocationInfo.PositionMessage)" -Severity Error
    $failed = $true
    $notes.Add("Fatal: $($_.Exception.Message)")
}

$exitCode = if ($failed) { $ExitFailure } elseif ($retry) { $ExitRetry } else { $ExitSuccess }
$result = switch ($exitCode) { $ExitSuccess { 'Success' } $ExitRetry { 'Retry' } default { 'Failed' } }
if ($Config) { Set-ResultStamp -Result $result -ExitCode $exitCode -Removed $removedText -Detail ($notes -join '; ') }
Write-Log "Adobe maintenance finished. Result=$result ExitCode=$exitCode"
exit $exitCode
#endregion

