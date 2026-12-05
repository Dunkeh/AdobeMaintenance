##############################################################
#DOC-AdobeMaintenanceDetection
#V1.0.0
#Created by Ben Woods
#
##############################################################
# Description:
# ConfigMgr detection script for Invoke-AdobeMaintenance.ps1. Reports the application as
# installed when the last run for this revision finished with Result=Success in
# HKLM\SOFTWARE\AdobeMaintenance. Settings:
#   $Revision   Must match Revision in AdobeMaintenance.config.psd1 (or -Revision on the command line)
#   $MaxAgeDays Treats a successful run as stale after this many days (0 = never stale)
##############################################################
# Changelog:
# 05/12/2026 - Created initial script
##############################################################

$Revision    = '2026.12.1'
$RegistryKey = 'HKLM:\SOFTWARE\AdobeMaintenance'

# Optional: treat a successful run as stale after this many days, so a required deployment
# runs the updates again on ConfigMgr's next re-evaluation. 0 = never stale.
$MaxAgeDays  = 0

$stamp = Get-ItemProperty -Path $RegistryKey -ErrorAction SilentlyContinue
if ($stamp -and $stamp.Revision -eq $Revision -and $stamp.Result -eq 'Success') {
    $fresh = $true
    if ($MaxAgeDays -gt 0) {
        $last = [datetime]::MinValue
        if ([datetime]::TryParse($stamp.LastRunUtc, [Globalization.CultureInfo]::InvariantCulture,
                [Globalization.DateTimeStyles]::RoundtripKind, [ref]$last)) {
            $fresh = ((Get-Date).ToUniversalTime() - $last.ToUniversalTime()).TotalDays -lt $MaxAgeDays
        }
        else { $fresh = $false }
    }
    if ($fresh) { Write-Output 'Installed' }
}
exit 0
