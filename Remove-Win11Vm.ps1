<#
  Remove-Win11Vm.ps1 - deletes a VM built by New-Win11Vm.ps1: the VM, its folder under DataRoot
  (disk, checkpoints) and, for a domain, its AD computer account. Never touches the base disks.
  RUN ELEVATED. Asks you to type the VM name to confirm.
#>
param([string]$VMName = '', [switch]$KeepADAccount)
$ErrorActionPreference = 'Stop'
# Elevated: load PowerShell modules only from folders an administrator controls, never from the user's Documents.
$env:PSModulePath = 'C:\Windows\System32\WindowsPowerShell\v1.0\Modules;C:\Program Files\WindowsPowerShell\Modules'
try {
    . (Join-Path $PSScriptRoot 'lib\Config.ps1')
    $Cfg = Get-KitConfig $PSScriptRoot; $VmRoot = $Cfg.VmRoot
    if ($Cfg.Workgroup) { $KeepADAccount = $true }
    if (-not $VMName) {
        Get-VM | Where-Object Name -ne '_Base' | Select-Object Name, State, Uptime | Format-Table | Out-Host
        $VMName = Read-Host 'VM to delete'
    }
    if (-not $VMName -or $VMName -notmatch '^[A-Za-z0-9-]{1,15}$') { throw 'No valid VM name given.' }
    $vm  = Get-VM -Name $VMName -ErrorAction SilentlyContinue
    $dir = Join-Path $VmRoot $VMName
    $ad  = if ($Cfg.Workgroup) { $null } else { ([adsisearcher]"(&(objectClass=computer)(name=$VMName))").FindOne() }

    Write-Host "`nWill delete:" -ForegroundColor Yellow
    Write-Host "  VM:          $(if ($vm) { "$VMName ($($vm.State))" } else { 'not found' })"
    Write-Host "  Folder:      $(if (Test-Path $dir) { $dir } else { 'not found' })"
    Write-Host "  AD account:  $(if ($KeepADAccount) { 'kept' } elseif ($ad) { $ad.Properties['distinguishedname'][0] } else { 'not found' })"
    if ((Read-Host "`nType the VM name to confirm") -ne $VMName) { Write-Host 'Cancelled.'; return }

    if ($vm) {
        if ($vm.State -ne 'Off') { Stop-VM -Name $VMName -TurnOff -Force }
        Get-VMSnapshot -VMName $VMName | Remove-VMSnapshot
        Remove-VM -Name $VMName -Force
        Write-Host "Removed VM $VMName."
    }
    if (Test-Path $dir) { Remove-Item -Path $dir -Recurse -Force; Write-Host "Deleted $dir." }
    $rdpFile = Join-Path ([Environment]::GetFolderPath('Desktop')) "$VMName.rdp"
    if (Test-Path $rdpFile) { Remove-Item -Path $rdpFile -Force; Write-Host "Deleted $rdpFile." }
    if ($ad -and -not $KeepADAccount) { $ad.GetDirectoryEntry().DeleteTree(); Write-Host 'Deleted AD computer account.' }
    Write-Host 'Done.' -ForegroundColor Green
}
catch { Write-Host "FAILED: $($_.Exception.Message)" -ForegroundColor Red }
