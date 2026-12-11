<#
  Register-Win11Tasks.ps1 - ONE-TIME, run elevated, with the kit in <DataRoot>\Kit (or under C:\Program Files).
  Registers two scheduled tasks that run with highest privileges as you, so a build starts with no UAC prompt
  (the MCP utility needs this):
     \HyperVKit\New Win11 VM     -> New-Win11Vm.ps1
     \HyperVKit\Prep Win11 Base  -> Prep-Win11Base.ps1
  It locks what those tasks run and use: the kit folder and DataRoot can be changed only by administrators.
  You can write only to the kit's secrets\, status\ and requests\.
  NOT a security boundary: a program running as you can start a build, and an elevated task running as the same
  user can be influenced in other ways. If that matters, do not register; run New-Win11Vm.ps1 elevated yourself.
  Undo: Unregister-ScheduledTask -TaskPath '\HyperVKit\' -TaskName 'New Win11 VM','Prep Win11 Base'
#>
$ErrorActionPreference = 'Stop'
# Elevated: load PowerShell modules only from folders an administrator controls, never from the user's Documents.
$env:PSModulePath = 'C:\Windows\System32\WindowsPowerShell\v1.0\Modules;C:\Program Files\WindowsPowerShell\Modules'
try {
    $user = [Security.Principal.WindowsIdentity]::GetCurrent().Name
    $ps   = 'C:\Windows\System32\WindowsPowerShell\v1.0\powershell.exe'
    $kit  = $PSScriptRoot
    $icacls = 'C:\Windows\System32\icacls.exe'
    . (Join-Path $kit 'lib\Config.ps1')
    $data = (Get-KitConfig $kit).DataRoot.TrimEnd('\')
    if ($data.Length -le 2) { throw 'DataRoot must be a folder, not a whole drive.' }
    if (-not ($kit.StartsWith("$data\", [StringComparison]::OrdinalIgnoreCase) -or
              $kit.StartsWith('C:\Program Files\', [StringComparison]::OrdinalIgnoreCase))) {
        throw "Put the kit in $data\Kit first (it is in $kit). Elsewhere, a program running as you could swap the folder."
    }
    # nobody but administrators may be able to remove folders from the folder above DataRoot
    $above = Split-Path $data -Parent
    $mine  = @('S-1-1-0', 'S-1-5-11', 'S-1-5-32-545', [Security.Principal.WindowsIdentity]::GetCurrent().User.Value)
    $loose = (Get-Acl -LiteralPath $above).GetAccessRules($true, $true, [Security.Principal.SecurityIdentifier]) | Where-Object {
        $_.AccessControlType -eq 'Allow' -and $mine -contains $_.IdentityReference.Value -and
        -not ($_.PropagationFlags -band [Security.AccessControl.PropagationFlags]::InheritOnly) -and
        ($_.FileSystemRights -band [Security.AccessControl.FileSystemRights]::DeleteSubdirectoriesAndFiles) }
    if ($loose) { throw "$above lets you delete or rename folders in it. Use a DataRoot at the top of a drive, for example D:\HyperVKit." }
    function Invoke-Icacls { & $icacls @args /Q | Out-Null; if ($LASTEXITCODE -ne 0) { throw "icacls failed: $args" } }
    # owner = Administrators, so that you (not elevated) cannot hand yourself write access back
    function Lock-Folder([string]$dir) {
        Invoke-Icacls $dir /inheritance:r /grant:r '*S-1-5-32-544:(OI)(CI)F' '*S-1-5-18:(OI)(CI)F' '*S-1-5-32-545:(OI)(CI)RX'
    }
    foreach ($d in 'secrets', 'status', 'requests') { New-Item -ItemType Directory -Path (Join-Path $kit $d) -Force | Out-Null }
    Invoke-Icacls $kit /reset /T
    Invoke-Icacls $kit /setowner '*S-1-5-32-544' /T
    Lock-Folder $kit
    foreach ($d in 'secrets', 'status', 'requests') { Invoke-Icacls (Join-Path $kit $d) /grant "${user}:(OI)(CI)M" }
    # the saved sign-ins are for you only
    Invoke-Icacls (Join-Path $kit 'secrets') /inheritance:r /grant:r '*S-1-5-32-544:(OI)(CI)F' '*S-1-5-18:(OI)(CI)F' "${user}:(OI)(CI)M"
    New-Item -ItemType Directory -Path $data -Force | Out-Null
    Invoke-Icacls $data /setowner '*S-1-5-32-544'
    Lock-Folder $data
    # VMs is created but never reset: Hyper-V puts its own permissions on VM files
    New-Item -ItemType Directory -Path (Join-Path $data 'VMs') -Force | Out-Null
    foreach ($d in 'ISO', 'Apps', 'Base', 'Updates') {
        $p = Join-Path $data $d
        New-Item -ItemType Directory -Path $p -Force | Out-Null
        Invoke-Icacls $p /reset /T
        Invoke-Icacls $p /setowner '*S-1-5-32-544' /T
    }
    Write-Host "Locked $kit and $data : only Administrators and SYSTEM can change them."
    $principal = New-ScheduledTaskPrincipal -UserId $user -LogonType Interactive -RunLevel Highest
    $settings  = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -ExecutionTimeLimit (New-TimeSpan -Hours 8) -MultipleInstances Parallel
    foreach ($t in @(@{ Name = 'New Win11 VM'; File = 'New-Win11Vm.ps1' }, @{ Name = 'Prep Win11 Base'; File = 'Prep-Win11Base.ps1' })) {
        $file = Join-Path $kit $t.File
        $action = New-ScheduledTaskAction -Execute $ps -Argument "-NoExit -NoProfile -ExecutionPolicy Bypass -File `"$file`"" -WorkingDirectory $kit
        Register-ScheduledTask -TaskPath '\HyperVKit\' -TaskName $t.Name -Action $action -Principal $principal -Settings $settings `
            -Description "Starts $file elevated without a UAC prompt (Hyper-V Kit)." -Force | Out-Null
        Write-Host "Registered \HyperVKit\$($t.Name) (runs as $user, highest privileges)."
    }
} catch { Write-Host "FAILED: $($_.Exception.Message)" -ForegroundColor Red }
