<#
  Invoke-WULoop.ps1 - runs INSIDE the new VM as SYSTEM.
  -Register : (from SetupComplete.cmd) registers a startup task + a one-off run in 3 minutes.
  (no args) : searches, downloads and installs all pending software updates, reboots, and repeats
              on the next boot until nothing is left (max 10 rounds), then removes its own task.
              Uses Microsoft Update (Windows plus other Microsoft products: SSMS, .NET, PowerShell 7, SQL
              Server); if that cannot be turned on it uses Windows Update alone.
  Progress goes to C:\ProgramData\BPS\WULoop.log and to Hyper-V KVP keys (WUStatus, WURound,
  WULast, DomainJoined) that the host reads with Get-Win11VmStatus.ps1 - no credentials needed.
#>
param([switch]$Register)

$ErrorActionPreference = 'Stop'
$TaskName  = 'BPS-WindowsUpdateLoop'
$StateDir  = 'C:\ProgramData\BPS'
$Log       = Join-Path $StateDir 'WULoop.log'
$StateKey  = 'HKLM:\SOFTWARE\BPS\WULoop'
$KvpKey    = 'HKLM:\SOFTWARE\Microsoft\Virtual Machine\Guest'
$MaxRounds = 10

New-Item -ItemType Directory -Path $StateDir -Force | Out-Null
function Write-Log([string]$m) { "$(Get-Date -Format s)  $m" | Add-Content -Path $Log }
function Set-Kvp([string]$name, [string]$value) {
    try {
        if (-not (Test-Path $KvpKey)) { New-Item -Path $KvpKey -Force | Out-Null }
        Set-ItemProperty -Path $KvpKey -Name $name -Value $value
    } catch { Write-Log "KVP write failed: $($_.Exception.Message)" }
}

# Remote management from the domain network only: WinRM + File and Printer Sharing (admin shares).
function Enable-RemoteMgmt {
    if (-not (Get-CimInstance Win32_ComputerSystem).PartOfDomain) { Write-Log 'Workgroup VM: remote management left off.'; return }
    try {
        Enable-PSRemoting -Force -SkipNetworkProfileCheck | Out-Null
        Get-NetFirewallRule -DisplayGroup 'Windows Remote Management', 'File and Printer Sharing' -ErrorAction SilentlyContinue |
            Where-Object { "$($_.Profile)" -match 'Domain' } | Enable-NetFirewallRule
        Write-Log 'Remote management on (domain profile).'
    } catch { Write-Log "Remote management setup failed: $($_.Exception.Message)" }
}

# Once OOBE has created LocalAdmin, the answer file (encoded password + join blob) is no longer needed.
function Remove-AnswerFiles {
    if (-not (Get-LocalUser -Name 'LocalAdmin' -ErrorAction SilentlyContinue)) { return }
    foreach ($f in 'C:\Windows\Panther\unattend.xml', 'C:\Windows\Panther\Unattend\unattend.xml', 'C:\Windows\Panther\unattend-original.xml') {
        if (Test-Path $f) { Remove-Item $f -Force -ErrorAction SilentlyContinue; Write-Log "Deleted $f" }
    }
    # leftover OOBE account
    if (Get-LocalUser -Name 'defaultuser0' -ErrorAction SilentlyContinue) {
        try { Remove-LocalUser -Name 'defaultuser0' -ErrorAction Stop; Write-Log 'Removed defaultuser0.' } catch { Write-Log "defaultuser0: $($_.Exception.Message)" }
        Get-CimInstance Win32_UserProfile | Where-Object { $_.LocalPath -like '*\defaultuser0' -and -not $_.Loaded } | Remove-CimInstance -ErrorAction SilentlyContinue
    }
}

# Apps (SSMS, PowerShell 7, Git, Notepad++) once, in round 1. Sets RebootPending so the loop reboots even if Windows Update finds nothing.
function Invoke-AppsOnce {
    if ((Get-ItemProperty -Path $StateKey -Name AppsDone -ErrorAction SilentlyContinue).AppsDone) { return }
    if (-not (Test-Path 'C:\Windows\Setup\Scripts\Install-Apps.ps1')) { return }
    Set-Kvp 'AppsStatus' 'Installing SSMS, PowerShell 7, Git, Notepad++'
    $user = ''; $cfg = 'C:\ProgramData\BPS\Apps\build.json'
    if (Test-Path $cfg) { $user = (Get-Content $cfg -Raw | ConvertFrom-Json).DomainUser }
    try {
        $reboot = & 'C:\Windows\Setup\Scripts\Install-Apps.ps1' -DomainUser $user
        if ($reboot) { Set-ItemProperty -Path $StateKey -Name RebootPending -Value 1 }
        Set-Kvp 'AppsStatus' 'Installed (some apps finish at first sign-in)'
    } catch { Write-Log "Apps failed: $($_.Exception.Message)"; Set-Kvp 'AppsStatus' "Failed: $($_.Exception.Message)" }
    Set-ItemProperty -Path $StateKey -Name AppsDone -Value 1
}

# Microsoft Update = Windows Update plus other Microsoft products. Also turns on
# "Receive updates for other Microsoft products" for the VM's own later updates. $false = Windows Update only.
$MuService = '7971f918-a847-4430-9279-4a52d1efe18d'
function Enable-MicrosoftUpdate {
    try {
        $sm = New-Object -ComObject Microsoft.Update.ServiceManager
        $sm.ClientApplicationID = 'BPS WULoop'
        [void]$sm.AddService2($MuService, 7, '')   # 7 = allow pending + online registration, register with Automatic Updates
        Write-Log 'Microsoft Update on (other Microsoft products included).'
        return $true
    } catch { Write-Log "Microsoft Update could not be turned on ($($_.Exception.Message)); using Windows Update only."; return $false }
}

if ($Register) {
    Enable-RemoteMgmt
    $self    = 'C:\Windows\Setup\Scripts\Invoke-WULoop.ps1'
    $action  = New-ScheduledTaskAction -Execute 'C:\Windows\System32\WindowsPowerShell\v1.0\powershell.exe' `
                 -Argument "-NoProfile -ExecutionPolicy Bypass -File `"$self`""
    $atBoot  = New-ScheduledTaskTrigger -AtStartup
    $atBoot.Delay = 'PT2M'
    $soon    = New-ScheduledTaskTrigger -Once -At (Get-Date).AddMinutes(3)
    $princ   = New-ScheduledTaskPrincipal -UserId 'SYSTEM' -RunLevel Highest -LogonType ServiceAccount
    $set     = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries `
                 -ExecutionTimeLimit (New-TimeSpan -Hours 4) -MultipleInstances IgnoreNew
    Register-ScheduledTask -TaskName $TaskName -Action $action -Trigger @($atBoot, $soon) `
        -Principal $princ -Settings $set -Force | Out-Null
    Write-Log 'Registered update-loop task.'
    Set-Kvp 'WUStatus' 'Queued'
    exit 0
}

# ---- one round ----
Remove-AnswerFiles
if (-not (Test-Path $StateKey)) { New-Item -Path $StateKey -Force | Out-Null }
$round = [int]((Get-ItemProperty -Path $StateKey -Name Round -ErrorAction SilentlyContinue).Round) + 1
Set-ItemProperty -Path $StateKey -Name Round -Value $round
Set-Kvp 'WURound' "$round"
Set-Kvp 'DomainJoined' "$((Get-CimInstance Win32_ComputerSystem).PartOfDomain) $((Get-CimInstance Win32_ComputerSystem).Domain)"
Write-Log "Round $round starting."

if ($round -gt $MaxRounds) {
    Write-Log "Hit $MaxRounds rounds - stopping. Check Windows Update by hand."
    Set-Kvp 'WUStatus' "Stopped after $MaxRounds rounds"
    Unregister-ScheduledTask -TaskName $TaskName -Confirm:$false -ErrorAction SilentlyContinue
    exit 0
}

# wait up to 10 minutes for the network
$deadline = (Get-Date).AddMinutes(10)
while ((Get-Date) -lt $deadline) {
    try { [void][Net.Dns]::GetHostEntry('www.msftconnecttest.com'); break } catch { Start-Sleep 15 }
}

Invoke-AppsOnce

$useMU = Enable-MicrosoftUpdate
$attempt = 0
while ($true) {
    $attempt++
    try {
        Set-Kvp 'WUStatus' "Searching (round $round)"
        $session  = New-Object -ComObject Microsoft.Update.Session
        $session.ClientApplicationID = 'BPS WULoop'
        $searcher = $session.CreateUpdateSearcher()
        if ($useMU) { $searcher.ServerSelection = 3; $searcher.ServiceID = $MuService }   # 3 = the service named in ServiceID
        $result   = $searcher.Search("IsInstalled=0 and IsHidden=0 and Type='Software'")
        $count    = $result.Updates.Count
        Write-Log "Found $count update(s)."

        if ($count -eq 0 -and (Get-ItemProperty -Path $StateKey -Name RebootPending -ErrorAction SilentlyContinue).RebootPending) {
            Set-ItemProperty -Path $StateKey -Name RebootPending -Value 0
            Write-Log 'No updates, but apps need a reboot. Rebooting.'
            Set-Kvp 'WUStatus' "Rebooting for apps (round $round)"
            Restart-Computer -Force; exit 0
        }
        # Final clean reboot before calling it ready; the round after it confirms nothing new appeared.
        if ($count -eq 0 -and -not (Get-ItemProperty -Path $StateKey -Name FinalRebootDone -ErrorAction SilentlyContinue).FinalRebootDone) {
            Set-ItemProperty -Path $StateKey -Name FinalRebootDone -Value 1
            Write-Log 'Nothing left to install. Final reboot before marking ready.'
            Set-Kvp 'WUStatus' 'Final reboot'
            Restart-Computer -Force; exit 0
        }
        if ($count -eq 0) {
            Write-Log 'Fully patched. Removing task.'
            Set-Kvp 'WUStatus' 'Done - fully patched'
            Set-Kvp 'WULast' (Get-Date -Format s)
            Unregister-ScheduledTask -TaskName $TaskName -Confirm:$false -ErrorAction SilentlyContinue
            exit 0
        }

        $todo = New-Object -ComObject Microsoft.Update.UpdateColl
        foreach ($u in $result.Updates) {
            if (-not $u.EulaAccepted) { $u.AcceptEula() }
            Write-Log "  + $($u.Title)"
            [void]$todo.Add($u)
        }

        Set-Kvp 'WUStatus' "Downloading $count (round $round)"
        $dl = $session.CreateUpdateDownloader(); $dl.Updates = $todo; [void]$dl.Download()

        Set-Kvp 'WUStatus' "Installing $count (round $round)"
        $inst = $session.CreateUpdateInstaller(); $inst.Updates = $todo
        $res  = $inst.Install()
        Write-Log "Install result code $($res.ResultCode), reboot required: $($res.RebootRequired)"
        Set-Kvp 'WULast' (Get-Date -Format s)

        Set-ItemProperty -Path $StateKey -Name RebootPending -Value 0
        Set-Kvp 'WUStatus' "Rebooting after round $round"
        Write-Log 'Rebooting.'
        Restart-Computer -Force
        exit 0
    } catch {
        Write-Log "Error (attempt $attempt): $($_.Exception.Message)"
        if ($useMU) { $useMU = $false; Write-Log 'Trying again with Windows Update only.'; continue }
        Set-Kvp 'WUStatus' "Error round $round attempt $attempt - retrying"
        if ($attempt -ge 3) { Set-Kvp 'WUStatus' "Error round $round - will retry next boot"; Restart-Computer -Force; exit 1 }
        Start-Sleep -Seconds 300
    }
}
