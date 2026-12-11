<#
  Get-Win11VmPassword.ps1 - shows a VM's LocalAdmin password (saved encrypted by New-Win11Vm.ps1)
  and copies it to the clipboard. Works only as the Windows user that built the VM, on this PC.
#>
param([Parameter(Mandatory)][string]$VMName)
$f = Join-Path (Join-Path $PSScriptRoot 'secrets') "$VMName-LocalAdmin.xml"
if (-not (Test-Path $f)) { Write-Host "No saved password for $VMName ($f)." -ForegroundColor Red; return }
$pw = (Import-Clixml $f).GetNetworkCredential().Password
Set-Clipboard -Value $pw
Write-Host "$VMName\LocalAdmin password: $pw   (copied to clipboard)"
