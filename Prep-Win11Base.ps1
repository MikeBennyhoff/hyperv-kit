<#
  Prep-Win11Base.ps1 - run whenever you like (no schedule) to get ahead: downloads the newest Windows +
  .NET updates and builds the patched base disk under DataRoot. The next
  New Win11 VM then just copies it. Does nothing if the base disk is already current. RUN ELEVATED.
#>
param([long]$DiskBytes = 100GB)
$ErrorActionPreference = 'Stop'
# Elevated: load PowerShell modules only from folders an administrator controls, never from the user's Documents.
$env:PSModulePath = 'C:\Windows\System32\WindowsPowerShell\v1.0\Modules;C:\Program Files\WindowsPowerShell\Modules'
. (Join-Path $PSScriptRoot 'lib\Win11Kit.ps1')
. (Join-Path $PSScriptRoot 'lib\Config.ps1')
try {
    $Cfg = Get-KitConfig $PSScriptRoot
    $base = Get-Win11BaseDisk -IsoPath $Cfg.IsoPath -Edition $Cfg.Edition -DiskBytes $DiskBytes -BaseRoot $Cfg.BaseRoot -UpdatesRoot $Cfg.UpdatesRoot
    Write-Host "`nApp cache:"
    Update-Win11AppCache -AppsRoot $Cfg.AppsRoot
    Write-Host "`nReady: $base  + apps in $($Cfg.AppsRoot)" -ForegroundColor Green
} catch { Write-Host "`nFAILED: $($_.Exception.Message)" -ForegroundColor Red }
