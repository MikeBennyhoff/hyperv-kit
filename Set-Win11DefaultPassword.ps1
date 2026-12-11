<#
  Set-Win11DefaultPassword.ps1 - OPTIONAL. Saves one LocalAdmin password that every new VM uses
  (instead of a random one per VM). Stored DPAPI-encrypted: only you, on this PC, can read it.
  Remove secrets\LocalAdmin-default.xml to go back to random passwords.
#>
$p1 = Read-Host 'Default LocalAdmin password for new VMs' -AsSecureString
$p2 = Read-Host 'Confirm' -AsSecureString
$a = [Runtime.InteropServices.Marshal]::PtrToStringBSTR([Runtime.InteropServices.Marshal]::SecureStringToBSTR($p1))
$b = [Runtime.InteropServices.Marshal]::PtrToStringBSTR([Runtime.InteropServices.Marshal]::SecureStringToBSTR($p2))
if ($a -ne $b) { Write-Host 'Passwords do not match.' -ForegroundColor Red; return }
if ($a.Length -lt 8) { Write-Host 'Use at least 8 characters.' -ForegroundColor Red; return }
$dir = Join-Path $PSScriptRoot 'secrets'; New-Item -ItemType Directory -Path $dir -Force | Out-Null
New-Object Management.Automation.PSCredential('LocalAdmin', $p1) | Export-Clixml -Path (Join-Path $dir 'LocalAdmin-default.xml')
Write-Host 'Saved. New VMs will use this password.' -ForegroundColor Green
