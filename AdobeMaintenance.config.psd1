##############################################################
#DOC-AdobeMaintenanceConfig
#V1.0.0
#Created by Ben Woods
#
##############################################################
# Description:
# Policy file for Invoke-AdobeMaintenance.ps1. Sets the run revision, registry stamp and log
# locations, what to do when Adobe apps are running, which app versions count as old and are
# removed, the RUM product filter, and the process names used to spot running apps.
##############################################################
# Changelog:
# 05/12/2026 - Created initial config
##############################################################
@{
    # ---------------------------------------------------------------------------------------------
    # Run revision. Invoke-AdobeMaintenance.ps1 writes this to the registry when a run succeeds,
    # and Detect-AdobeMaintenance.ps1 compares against it. Bump it in BOTH files to make ConfigMgr
    # run the tool again.
    # ---------------------------------------------------------------------------------------------
    Revision     = '2026.12.1'

    # Where the result stamp is written (read by the detection script).
    RegistryKey  = 'HKLM:\SOFTWARE\AdobeMaintenance'

    # Leave blank to use C:\Windows\CCM\Logs (if present) or C:\Windows\Logs\AdobeMaintenance.
    LogDirectory = ''

    # What to do when an Adobe app this run touches is running:
    #   Continue - go ahead. RUM skips running apps and returns 2; the run exits 1618 so ConfigMgr retries.
    #   Defer    - change nothing and exit 1618 so ConfigMgr retries later.
    #   Close    - force-close the apps (users lose unsaved work).
    RunningAppAction = 'Continue'

    Uninstall = @{
        Enabled               = $true

        # Remove an old version only if a newer, kept version of the same app is installed.
        # Stops the tool from leaving a user with no Photoshop at all. Keep this on unless you
        # really want old versions gone with no replacement.
        RequireNewerInstalled = $true

        # Also remove every older side-by-side version of an app, keeping only the newest
        # (applies only to the SAP codes listed in MinimumMajorVersion).
        KeepOnlyLatest        = $false

        # Only these SAP codes are ever removed. A version whose major version is BELOW the value
        # is "old". Defaults keep Adobe's current (N) and previous (N-1) base versions, from
        # https://helpx.adobe.com/business/enterprise/get-help/general-troubleshooting/adobe-cc-app-base-versions.html
        # (page dated 15 Apr 2026). Remove a line to never touch that app.
        MinimumMajorVersion   = @{
            AEFT  = 25   # After Effects            N=26.0    N-1=25.x
            FLPR  = 23   # Animate                  N=24.0.13 N-1=23.0
            AUDT  = 25   # Audition                 N=26.0    N-1=25.0
            KBRG  = 15   # Bridge                   N=16.0.3  N-1=15.0.0
            CHAR  = 25   # Character Animator       N=26.0    N-1=25.0
            ESHR  = 3    # Dimension                N=4.1.8   N-1=3.0
            DRWV  = 20   # Dreamweaver              N=21.7    N-1=20.0
            ILST  = 29   # Illustrator              N=30.3    N-1=29.0
            AICY  = 20   # InCopy                   N=21.3    N-1=20.0
            IDSN  = 20   # InDesign                 N=21.3    N-1=20.0
            LRCC  = 8    # Lightroom                N=9.2     N-1=8.0
            LTRM  = 14   # Lightroom Classic        N=15.2.1  N-1=14.0
            AME   = 25   # Media Encoder            N=26.0.2  N-1=25.0
            PHSP  = 26   # Photoshop                N=27.5    N-1=26.0
            PPRO  = 25   # Premiere                 N=26.0.2  N-1=25.0
            RUSH  = 2    # Premiere Rush            N=2.10    N-1=2.0
            SBSTD = 15   # Substance 3D Designer    N=16.0    N-1=15.0.0
            SBSTP = 11   # Substance 3D Painter     N=12.0.2  N-1=11.0.0
            SBSTA = 4    # Substance 3D Sampler     N=5.1.3   N-1=4.0.0
            STGR  = 2    # Substance 3D Stager      N=3.1.8   N-1=2.0.0
        }
    }

    Update = @{
        Enabled = $true

        # Optional RUM --productVersions filter, e.g. @('PHSP','ILST#29.0'). Empty = every installed
        # Creative Cloud app. Acrobat (APRO) and Reader (RDR) are always dropped from this list.
        ProductVersions = @()
    }

    # Process names (without .exe) per SAP code, used to tell whether an app is running.
    # Best effort: check them against your own builds.
    Processes = @{
        AEFT  = @('AfterFX')
        FLPR  = @('Animate')
        AUDT  = @('Adobe Audition')
        KBRG  = @('Adobe Bridge')
        CHAR  = @('Character Animator', 'Adobe Character Animator')
        ESHR  = @('Adobe Dimension', 'Dimension')
        DRWV  = @('Dreamweaver')
        ILST  = @('Illustrator')
        AICY  = @('InCopy')
        IDSN  = @('InDesign')
        LRCC  = @('lightroom')
        LTRM  = @('Lightroom')
        AME   = @('Adobe Media Encoder')
        PHSP  = @('Photoshop')
        PPRO  = @('Adobe Premiere Pro')
        RUSH  = @('Adobe Premiere Rush')
        SBSTD = @('Adobe Substance 3D Designer')
        SBSTP = @('Adobe Substance 3D Painter')
        SBSTA = @('Adobe Substance 3D Sampler')
        STGR  = @('Adobe Substance 3D Stager')
    }
}
