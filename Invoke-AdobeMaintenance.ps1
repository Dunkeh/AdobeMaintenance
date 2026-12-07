##############################################################
#DOC-AdobeMaintenanceTool
#V1.2.3
#Created by Ben Woods
#
##############################################################
# Description:
# This script finds installed Adobe Creative Cloud apps, removes outdated versions with the
# Adobe uninstall tool, then installs updates with Adobe Remote Update Manager (RUM). Acrobat
# and Reader are excluded and never updated or removed. Built to deploy as a ConfigMgr script application, with policy
# read from AdobeMaintenance.config.xml (data only, so it can change without re-signing). AdobeUninstaller.exe and RemoteUpdateManager.exe are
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
# 05/12/2026 - Excluded Acrobat and Reader: RUM now always gets an explicit Creative Cloud product list
# 05/12/2026 - Moved the log to C:\Windows\Temp next to RUM's log, out of the ConfigMgr client logs
# 07/12/2026 - Config moved from .psd1 to AdobeMaintenance.config.xml so changes don't need re-signing
# 07/12/2026 - A RUM list failure (exit 1) now fails the run and skips the install, instead of being ignored
# 07/12/2026 - Logging no longer stops the run if another process locks the log: shares the file,
#              retries, then carries on in a new AdobeMaintenance_<time>_<PID>.log
# 07/12/2026 - 64-bit relaunch and documented command line use -Command "& 'script'" instead of -File, which
#              fails under Constrained Language Mode (WDAC/AppLocker) with a dot-source error
##############################################################

<#
.SYNOPSIS
    Finds installed Adobe Creative Cloud apps, removes outdated versions with the Adobe uninstall
    tool, then installs updates with Adobe Remote Update Manager (RUM). Built to run from ConfigMgr.
    Acrobat and Reader are excluded.

.DESCRIPTION
    1. Lists installed Creative Cloud apps with "AdobeUninstaller.exe --list --format=XML".
       Acrobat (APRO) and Reader (RDR) are ignored.
    2. Marks a version as old when its base major version is below the minimum in the config file
       (and, optionally, when a newer side-by-side version is installed). By default an old version
       is only removed when a newer, kept version of the same app is installed.
    3. Removes old versions with "AdobeUninstaller.exe --products=SAP#Base,... --skipNotInstalled",
       then lists again to check that they are gone.
    4. Runs RemoteUpdateManager.exe from the package folder (falling back to the copy Adobe packages
       install) to install patches and minor updates (RUM does not do major upgrades).
       RUM updates Acrobat by default, so it is always run with --productVersions set to the
       installed Creative Cloud SAP codes (or the configured filter, minus APRO and RDR).
    5. Writes a result stamp to the registry for the ConfigMgr detection script.

    Exit codes (for ConfigMgr):
        0     Success: nothing to do, or everything done.
        1618  Retry: an Adobe app was running, so some work could not be done (ConfigMgr Fast Retry).
        1603  Failure: see the log.

    Log: C:\Windows\Temp\AdobeMaintenance.log (CMTrace format), next to RUM's own log
    (%TEMP%\RemoteUpdateManager.log, which is C:\Windows\Temp when run as SYSTEM). RUM [ERROR]
    lines from each run are also written to AdobeMaintenance.log.

.PARAMETER ConfigPath
    Policy file. Defaults to AdobeMaintenance.config.xml next to this script.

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
    powershell.exe -NoProfile -ExecutionPolicy Bypass -Command "& '.\Invoke-AdobeMaintenance.ps1'; exit $LASTEXITCODE"

.EXAMPLE
    powershell.exe -NoProfile -ExecutionPolicy Bypass -Command "& '.\Invoke-AdobeMaintenance.ps1' -ReportOnly; exit $LASTEXITCODE"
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
    # Use -Command "& 'script'" rather than -File: under WDAC/AppLocker the new session runs in
    # Constrained Language Mode, and -File dot-sources the signed (Full Language) script into it,
    # which PowerShell refuses ("Cannot dot-source this command ... different language mode").
    $quote = { param($v) "'" + ([string]$v).Replace("'", "''") + "'" }
    $call = '& ' + (& $quote $PSCommandPath)
    foreach ($kv in $PSBoundParameters.GetEnumerator()) {
        if ($kv.Value -is [System.Management.Automation.SwitchParameter]) {
            if ($kv.Value.IsPresent) { $call += " -$($kv.Key)" }
        }
        elseif ($kv.Value -is [array]) {
            $call += " -$($kv.Key) " + (($kv.Value | ForEach-Object { & $quote $_ }) -join ',')
        }
        else {
            $call += " -$($kv.Key) " + (& $quote $kv.Value)
        }
    }
    $call += '; exit $LASTEXITCODE'
    $relaunchArgs = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-Command', "`"$($call.Replace('"', '\"'))`"")
    $child = Start-Process -FilePath $ps64 -ArgumentList $relaunchArgs -Wait -PassThru -NoNewWindow
    exit $child.ExitCode
}
#endregion

$ErrorActionPreference = 'Stop'

# $PSScriptRoot is empty in param() defaults on Windows PowerShell 5.1, so resolve paths here.
$ScriptDir = if ($PSScriptRoot) { $PSScriptRoot } else { Split-Path -Parent $MyInvocation.MyCommand.Path }
if (-not $ConfigPath) { $ConfigPath = Join-Path $ScriptDir 'AdobeMaintenance.config.xml' }

$ExitSuccess = 0
$ExitRetry   = 1618
$ExitFailure = 1603

$RumDefaultPath = Join-Path ${env:ProgramFiles(x86)} 'Common Files\Adobe\OOBE_Enterprise\RemoteUpdateManager\RemoteUpdateManager.exe'
# Acrobat and Reader are out of scope: never updated or removed by this tool.
$AcrobatSapCodes = @('APRO', 'RDR')

#region Logging ---------------------------------------------------------------------------------
$script:LogFile = $null

function Initialize-Log {
    param([string]$Directory)
    if (-not $Directory) {
        # Same folder as RUM's log when run as SYSTEM; kept out of the ConfigMgr client logs.
        $Directory = Join-Path $env:windir 'Temp'
    }
    if (-not (Test-Path $Directory)) { New-Item -Path $Directory -ItemType Directory -Force | Out-Null }
    $script:LogDirectory = $Directory
    $script:LogFile = Join-Path $Directory 'AdobeMaintenance.log'

    # Roll over at 2 MB, keeping one previous file (CMTrace convention). Skipped if the file is locked.
    try {
        if ((Test-Path $script:LogFile) -and (Get-Item $script:LogFile).Length -gt 2MB) {
            Move-Item -Path $script:LogFile -Destination ([IO.Path]::ChangeExtension($script:LogFile, '.lo_')) -Force
        }
    }
    catch { Write-Host "[Warning] Could not roll over $($script:LogFile): $($_.Exception.Message)" }
}

function Format-LogLine {
    param([string]$Message, [int]$Type)
    $now = Get-Date
    $bias = [TimeZoneInfo]::Local.GetUtcOffset($now).TotalMinutes
    $biasText = if ($bias -ge 0) { "+$bias" } else { "$bias" }
    '<![LOG[{0}]LOG]!><time="{1}{2}" date="{3}" component="AdobeMaintenance" context="" type="{4}" thread="{5}" file="">' -f `
        $Message, $now.ToString('HH:mm:ss.fff'), $biasText, $now.ToString('MM-dd-yyyy'), $Type, $PID
}

function Add-LogLine {
    # Appends one line, sharing the file with other readers and writers (CMTrace, antivirus, Adobe
    # processes). Retries briefly if it's locked. Returns $false instead of throwing.
    param([string]$Path, [string]$Line)
    $bytes = [Text.Encoding]::UTF8.GetBytes($Line + "`r`n")
    for ($attempt = 1; $attempt -le 5; $attempt++) {
        try {
            $stream = [IO.File]::Open($Path, [IO.FileMode]::Append, [IO.FileAccess]::Write, [IO.FileShare]'ReadWrite, Delete')
            try { $stream.Write($bytes, 0, $bytes.Length) } finally { $stream.Dispose() }
            return $true
        }
        catch { Start-Sleep -Milliseconds (100 * $attempt) }
    }
    return $false
}

function Write-Log {
    param(
        [Parameter(Mandatory)][AllowEmptyString()][string]$Message,
        [ValidateSet('Info', 'Warning', 'Error')][string]$Severity = 'Info'
    )
    $type = @{ Info = 1; Warning = 2; Error = 3 }[$Severity]
    $line = Format-LogLine -Message $Message -Type $type
    if ($script:LogFile -and -not (Add-LogLine -Path $script:LogFile -Line $line)) {
        # Another process has the log locked. Carry on in a new file rather than stop the run.
        $locked = $script:LogFile
        $script:LogFile = Join-Path $script:LogDirectory ('AdobeMaintenance_{0}_{1}.log' -f (Get-Date -Format 'yyyyMMdd-HHmmss'), $PID)
        $notice = "Could not write to $locked (locked by another process). Logging to $($script:LogFile) for the rest of this run."
        Write-Host "[Warning] $notice"
        if (-not ((Add-LogLine -Path $script:LogFile -Line (Format-LogLine -Message $notice -Type 2)) -and
                  (Add-LogLine -Path $script:LogFile -Line $line))) {
            Write-Host "[Warning] Could not write to $($script:LogFile) either. File logging is off for the rest of this run."
            $script:LogFile = $null
        }
    }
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

function Import-MaintenanceConfig {
    # Reads AdobeMaintenance.config.xml into the hashtable shape the rest of the script uses.
    # XML is read as data, so the file can be edited without re-signing anything.
    param([Parameter(Mandatory)][string]$Path)

    $doc = New-Object System.Xml.XmlDocument
    try { $doc.Load($Path) }
    catch { throw "Config file $Path is not valid XML: $($_.Exception.Message)" }
    $root = $doc.DocumentElement
    if (-not $root -or $root.LocalName -ne 'AdobeMaintenance') { throw "Config file $Path must have <AdobeMaintenance> as its root element." }

    function Get-Text([string]$Name) {
        $node = $root.SelectSingleNode($Name)
        if ($node) { $node.InnerText.Trim() } else { '' }
    }
    function Get-Bool([System.Xml.XmlElement]$Element, [string]$Attribute, [bool]$Default) {
        if (-not $Element -or -not $Element.HasAttribute($Attribute)) { return $Default }
        switch ($Element.GetAttribute($Attribute).Trim().ToLowerInvariant()) {
            'true'  { return $true }
            'false' { return $false }
            default { throw "Config: $($Element.LocalName) $Attribute must be true or false, not '$($Element.GetAttribute($Attribute))'." }
        }
    }

    $action = Get-Text 'RunningAppAction'
    if (-not $action) { $action = 'Continue' }
    if ($action -notin 'Continue', 'Defer', 'Close') { throw "Config: RunningAppAction must be Continue, Defer or Close, not '$action'." }

    $uninstallNode = $root.SelectSingleNode('Uninstall')
    $updateNode = $root.SelectSingleNode('Update')

    $minMajor = @{}
    $processes = @{}
    foreach ($app in $root.SelectNodes('Apps/App')) {
        $sap = $app.GetAttribute('SAPCode').Trim().ToUpperInvariant()
        if (-not $sap) { throw 'Config: every <App> needs a SAPCode attribute.' }
        if ($app.HasAttribute('MinimumMajorVersion')) {
            $raw = $app.GetAttribute('MinimumMajorVersion').Trim()
            $min = 0
            if (-not [int]::TryParse($raw, [ref]$min) -or $min -lt 0) { throw "Config: MinimumMajorVersion for $sap must be a whole number, not '$raw'." }
            $minMajor[$sap] = $min
        }
        $names = @($app.SelectNodes('Process') | ForEach-Object { $_.InnerText.Trim() } | Where-Object { $_ })
        if ($names.Count) { $processes[$sap] = $names }
    }

    @{
        Revision         = Get-Text 'Revision'
        RegistryKey      = $(if (Get-Text 'RegistryKey') { Get-Text 'RegistryKey' } else { 'HKLM:\SOFTWARE\AdobeMaintenance' })
        LogDirectory     = Get-Text 'LogDirectory'
        RunningAppAction = $action
        Uninstall        = @{
            Enabled               = Get-Bool $uninstallNode 'Enabled' $true
            RequireNewerInstalled = Get-Bool $uninstallNode 'RequireNewerInstalled' $true
            KeepOnlyLatest        = Get-Bool $uninstallNode 'KeepOnlyLatest' $false
            MinimumMajorVersion   = $minMajor
        }
        Update           = @{
            Enabled         = Get-Bool $updateNode 'Enabled' $true
            ProductVersions = @($root.SelectNodes('Update/ProductVersion') | ForEach-Object { $_.InnerText.Trim() } | Where-Object { $_ })
        }
        Processes        = $processes
    }
}

function Write-RumLogError {
    # Copies [ERROR] lines RUM wrote during this run into this tool's log.
    param([int]$LinesBefore)
    $rumLog = Join-Path $env:TEMP 'RemoteUpdateManager.log'
    if (-not (Test-Path $rumLog)) {
        Write-Log "RUM log not found at $rumLog." -Severity Warning
        return
    }
    $lines = @(Get-Content -Path $rumLog -ErrorAction SilentlyContinue)
    $newLines = if ($lines.Count -gt $LinesBefore) { $lines[$LinesBefore..($lines.Count - 1)] } else { @() }
    $newLines | Where-Object { $_ -match '\[ERROR\]' } | ForEach-Object { Write-Log "  RUM log: $_" -Severity Warning }
    Write-Log "RUM's full log: $rumLog"
}
#endregion

#region Main ------------------------------------------------------------------------------------
$failed = $false
$retry = $false
$removedText = ''
$notes = New-Object System.Collections.Generic.List[string]

try {
    if (-not (Test-Path $ConfigPath)) { throw "Config file not found: $ConfigPath" }
    $Config = Import-MaintenanceConfig -Path $ConfigPath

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
        # Acrobat and Reader are out of scope, even if the uninstall tool lists them.
        $products = @(Get-CreativeCloudProduct -UninstallerPath $uninstallerPath -KnownSapCodes $knownSap |
            Where-Object { $_.SAPCode -notin $AcrobatSapCodes })
        Write-Log "Creative Cloud products found (Acrobat/Reader excluded): $($products.Count)"
        foreach ($p in $products) {
            Write-Log ("  {0,-6} base {1,-10} version {2,-14} {3}" -f $p.SAPCode, $p.BaseVersion, $p.ProductVersion, $p.Name)
        }
    }
    else {
        Write-Log 'AdobeUninstaller.exe not present; skipping the Creative Cloud product list.' -Severity Warning
    }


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

    $installedSap = @($products.SAPCode | Where-Object { $_ } | Sort-Object -Unique)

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
            $products = @($after | Where-Object { $_.SAPCode -notin $AcrobatSapCodes })
            $installedSap = @($products.SAPCode | Where-Object { $_ } | Sort-Object -Unique)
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
        # Acrobat and Reader are excluded. RUM updates them by default, so it is always given an
        # explicit --productVersions list of Creative Cloud apps.
        $filter = if ($ProductVersions) { $ProductVersions } else { @($Config.Update.ProductVersions) }
        # A command line can pass "A,B" as one string, so split on commas.
        $filter = @($filter | ForEach-Object { $_ -split ',' } | ForEach-Object { $_.Trim() } | Where-Object { $_ })
        $excluded = @($filter | Where-Object { ($_ -split '#')[0] -in $AcrobatSapCodes })
        if ($excluded.Count) {
            Write-Log "Ignoring $($excluded -join ',') in ProductVersions: Acrobat and Reader are excluded from this tool." -Severity Warning
            $filter = @($filter | Where-Object { $excluded -notcontains $_ })
        }
        if (-not $filter.Count) {
            $filter = @($products.SAPCode | Where-Object { $_ -and $_ -notin $AcrobatSapCodes } | Sort-Object -Unique)
        }

        if (-not $filter.Count) {
            Write-Log 'No Creative Cloud products found; nothing to update.'
        }
        elseif (-not $rumPath) {
            Write-Log "RemoteUpdateManager.exe not found next to the script ($bundledRum) or at $RumDefaultPath. Add it to the ConfigMgr package content." -Severity Error
            $failed = $true
        }
        else {
            Write-Log "Using RUM: $rumPath"
            $passes = @(@{ Name = 'Creative Cloud apps'; Args = @("--productVersions=$($filter -join ',')") })

            $rumLog = Join-Path $env:TEMP 'RemoteUpdateManager.log'
            $linesBefore = if (Test-Path $rumLog) { @(Get-Content $rumLog -ErrorAction SilentlyContinue).Count } else { 0 }

            foreach ($pass in $passes) {
                $list = Invoke-NativeCommand -FilePath $rumPath -ArgumentList (@($pass.Args) + '--action=list')
                $list.Output | Where-Object { $_ } | ForEach-Object { Write-Log "  RUM list: $_" }
                if ($list.ExitCode -eq 1) {
                    # Generic error: RUM couldn't start (e.g. UpdaterCore failed, no network). Installing would fail too.
                    Write-Log "RUM ($($pass.Name)) --action=list returned 1: generic error, RUM could not check for updates. Skipping the install. See the RUM log lines below." -Severity Error
                    $failed = $true
                    $notes.Add("RUM $($pass.Name) list exit 1")
                    continue
                }
                elseif ($list.ExitCode -ne 0) {
                    Write-Log "RUM ($($pass.Name)) --action=list returned $($list.ExitCode)." -Severity Warning
                }
                if ($ReportOnly) {
                    Write-Log "ReportOnly: would run RUM ($($pass.Name)) $($pass.Args -join ' ')"
                    continue
                }

                # No --action: RUM downloads and installs updates for the listed products.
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
            Write-RumLogError -LinesBefore $linesBefore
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

