<#
  Install-Apps.ps1 - runs INSIDE the VM once, as SYSTEM, from the Windows Update loop (round 1).
  Installs from C:\ProgramData\BPS\Apps (copied in at build time):
    PowerShell 7, Git, Notepad++, SSMS 22.
  Registers a sign-in task; with the "ai" profile it installs Claude desktop and Claude Code at first sign-in.
  Returns $true when a reboot is needed. Log: C:\ProgramData\BPS\Apps.log
#>
param([string]$DomainUser = '')   # kept for callers; not used
$ErrorActionPreference = 'Continue'
$Apps = 'C:\ProgramData\BPS\Apps'
$Log  = 'C:\ProgramData\BPS\Apps.log'
function Write-Log([string]$m) { "$(Get-Date -Format s)  $m" | Add-Content -Path $Log }
if (-not (Test-Path $Apps)) { Write-Log 'No Apps folder - nothing to install.'; return $false }

# --- PowerShell 7 (newest, machine-wide, on PATH, updated by Microsoft Update) ---
if (Test-Path 'C:\ProgramData\BPS\Apps\PowerShell\PowerShell-x64.msi') {
    $p = Start-Process -FilePath 'C:\Windows\System32\msiexec.exe' -ArgumentList '/i', '"C:\ProgramData\BPS\Apps\PowerShell\PowerShell-x64.msi"', '/qn', '/norestart',
           'ADD_PATH=1', 'REGISTER_MANIFEST=1', 'USE_MU=1', 'ENABLE_MU=1', 'ADD_EXPLORER_CONTEXT_MENU_OPENPOWERSHELL=1' -Wait -PassThru
    Write-Log "PowerShell $(Get-Content "$Apps\PowerShell\version.txt" -ErrorAction SilentlyContinue) -> exit $($p.ExitCode)"
}

# --- Git for Windows (Claude Code uses Git Bash on Windows) ---
if (Test-Path 'C:\ProgramData\BPS\Apps\Git\Git-Setup.exe') {
    $p = Start-Process -FilePath 'C:\ProgramData\BPS\Apps\Git\Git-Setup.exe' -ArgumentList '/VERYSILENT', '/NORESTART', '/NOCANCEL', '/SP-', '/SUPPRESSMSGBOXES' -Wait -PassThru
    Write-Log "Git $(Get-Content "$Apps\Git\version.txt" -ErrorAction SilentlyContinue) -> exit $($p.ExitCode)"
}

# --- Notepad++ ---
if (Test-Path 'C:\ProgramData\BPS\Apps\NotepadPP\NotepadPP-x64.msi') {
    $p = Start-Process -FilePath 'C:\Windows\System32\msiexec.exe' -ArgumentList '/i', '"C:\ProgramData\BPS\Apps\NotepadPP\NotepadPP-x64.msi"', '/qn', '/norestart' -Wait -PassThru
    Write-Log "Notepad++ $(Get-Content "$Apps\NotepadPP\version.txt" -ErrorAction SilentlyContinue) -> exit $($p.ExitCode)"
}

# --- SSMS 22 from the offline layout ---
if (Test-Path 'C:\ProgramData\BPS\Apps\SSMS22\vs_SSMS.exe') {
    $p = Start-Process -FilePath 'C:\ProgramData\BPS\Apps\SSMS22\vs_SSMS.exe' -ArgumentList '--quiet', '--norestart', '--wait', '--nocache' -Wait -PassThru
    Write-Log "SSMS 22 -> exit $($p.ExitCode) (0 ok, 3010 ok + reboot)"
}

# --- First sign-in task: Claude desktop, Claude Code, black desktop background (all per user / need a session) ---
# Runs as the signed-in user, NOT elevated (Claude installs per user).
$action  = New-ScheduledTaskAction -Execute 'C:\Windows\System32\WindowsPowerShell\v1.0\powershell.exe' `
             -Argument '-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File "C:\Windows\Setup\Scripts\First-SignIn.ps1"'
$trigger = New-ScheduledTaskTrigger -AtLogOn
$trigger.Delay = 'PT45S'
$princ   = New-ScheduledTaskPrincipal -GroupId 'BUILTIN\Users' -RunLevel Limited
$set     = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -ExecutionTimeLimit (New-TimeSpan -Hours 2)
Register-ScheduledTask -TaskName 'BPS-FirstSignIn' -Action $action -Trigger $trigger -Principal $princ -Settings $set -Force | Out-Null
# users may write the first-sign-in log
$fsLog = 'C:\ProgramData\BPS\FirstSignIn.log'
if (-not (Test-Path $fsLog)) { New-Item -ItemType File -Path $fsLog -Force | Out-Null }
& 'C:\Windows\System32\icacls.exe' $fsLog /grant '*S-1-5-32-545:(M)' | Out-Null
Write-Log 'Registered first-sign-in task (Claude, Claude Code).'

# --- Shortcuts on the shared (Public) desktop: SSMS, Notepad++, Terminal ---
$wsh = New-Object -ComObject WScript.Shell
foreach ($s in @(@{ Name = 'SQL Server Management Studio 22'; Target = 'C:\Program Files\Microsoft SQL Server Management Studio 22\Release\Common7\IDE\SSMS.exe'; Args = '' },
                 @{ Name = 'Notepad++'; Target = 'C:\Program Files\Notepad++\notepad++.exe'; Args = '' },
                 @{ Name = 'Terminal'; Target = 'C:\Windows\explorer.exe'; Args = 'shell:AppsFolder\Microsoft.WindowsTerminal_8wekyb3d8bbwe!App' })) {
    if (Test-Path $s.Target) {
        $lnk = $wsh.CreateShortcut("C:\Users\Public\Desktop\$($s.Name).lnk"); $lnk.TargetPath = $s.Target
        if ($s.Args) { $lnk.Arguments = $s.Args }; $lnk.Save(); Write-Log "Shortcut: $($s.Name)"
    }
}

# --- Tell the host when the first sign-in has finished (users cannot write the Hyper-V KVP key; SYSTEM can) ---
$rAct  = New-ScheduledTaskAction -Execute 'C:\Windows\System32\WindowsPowerShell\v1.0\powershell.exe' `
           -Argument '-NoProfile -ExecutionPolicy Bypass -File "C:\Windows\Setup\Scripts\Report-FirstSignIn.ps1"'
$rTrig = New-ScheduledTaskTrigger -Once -At (Get-Date).AddMinutes(5) -RepetitionInterval (New-TimeSpan -Minutes 2) -RepetitionDuration (New-TimeSpan -Days 7)
Register-ScheduledTask -TaskName 'BPS-ReportFirstSignIn' -Action $rAct -Trigger $rTrig -Principal (New-ScheduledTaskPrincipal -UserId 'SYSTEM' -RunLevel Highest -LogonType ServiceAccount) -Force | Out-Null

# Installers no longer needed (Claude and ClaudeCode stay for the first sign-in)
foreach ($d in 'SSMS22', 'PowerShell', 'Git', 'NotepadPP') { Remove-Item -Path "$Apps\$d" -Recurse -Force -ErrorAction SilentlyContinue }
Write-Log 'Apps done; reboot needed.'
return $true
