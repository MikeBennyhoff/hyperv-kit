<#
  Report-FirstSignIn.ps1 - runs INSIDE the VM as SYSTEM every 2 minutes (task BPS-ReportFirstSignIn).
  When First-SignIn.ps1 has left C:\ProgramData\BPS\FirstSignIn.done, it publishes FirstSignIn=Done to the
  Hyper-V host (KVP), so the build on the host can take the "Ready - apps" checkpoint; then removes its own task.
#>
if (-not (Test-Path 'C:\ProgramData\BPS\FirstSignIn.done')) { exit 0 }
$kvp = 'HKLM:\SOFTWARE\Microsoft\Virtual Machine\Guest'
if (-not (Test-Path $kvp)) { New-Item -Path $kvp -Force | Out-Null }
Set-ItemProperty -Path $kvp -Name 'FirstSignIn' -Value "Done $(Get-Content 'C:\ProgramData\BPS\FirstSignIn.done' -Raw)".Trim()
Unregister-ScheduledTask -TaskName 'BPS-ReportFirstSignIn' -Confirm:$false -ErrorAction SilentlyContinue
