<#
  New-Win11Vm.ps1 - builds an up-to-date Windows 11 Pro VM on Hyper-V, in a workgroup or joined to your domain.
  Settings come from config.json (see config.example.json). Run elevated, or use the \HyperVKit\New Win11 VM task.

  Steps:
    1. Takes the next free <NamePrefix>NN name; LocalAdmin password = your saved default
       (Set-Win11DefaultPassword.ps1) or a random one, stored encrypted in secrets\ (Get-Win11VmPassword.ps1).
    2. Domain only: djoin /provision -> AD computer object + offline-join blob (no domain password in any file).
    3. Patched base disk: newest Windows cumulative + .NET update from the Microsoft Update Catalog (SHA1-checked,
       cached), applied to the Windows image offline.
    4. Copies the base disk for this VM and writes unattend.xml + first-boot scripts into it.
    5. Gen 2 VM: Secure Boot, vTPM, static RAM, External switch. Starts it.
    6. Waits for Windows Update to finish, then takes checkpoint "Clean - patched".
#>
[CmdletBinding()]
param(
    [string]$VMName       = '',                 # blank = next free <NamePrefix>NN
    [ValidateSet('', 'Small', 'Medium', 'Large')]
    [string]$Size         = '',                 # blank = 10-second chooser, Medium if no key is pressed
    [long]  $MemoryBytes  = 0,                  # 0 = from -Size (Small 8 GB / Medium 16 GB / Large 32 GB)
    [long]  $DiskBytes    = 100GB,
    [int]   $Cpu          = 0,                  # 0 = from -Size (2 / 4 / 8)
    [string[]]$Apps       = @(),              # app folders to put in the VM (blank = the standard set); see profiles.json
    [switch]$NoApps,                            # Windows only
    [string]$TimeZone     = '',                 # blank = this PC's time zone
    [switch]$SkipUpdates,                       # don't look up / add updates to the base disk
    [switch]$FreshBase,                         # old way: look up + bake the newest updates BEFORE the VM starts (slow)
    [switch]$NoWait,                            # start the VM and exit; don't wait for updates / checkpoint
    [int]   $WaitHours    = 4,
    [switch]$SkipHyperVGroup
)

$ErrorActionPreference = 'Stop'
# Elevated: load PowerShell modules only from folders an administrator controls, never from the user's Documents.
$env:PSModulePath = 'C:\Windows\System32\WindowsPowerShell\v1.0\Modules;C:\Program Files\WindowsPowerShell\Modules'
$Kit = Split-Path -Parent $MyInvocation.MyCommand.Path
. (Join-Path $Kit 'lib\Win11Kit.ps1')
. (Join-Path $Kit 'lib\Config.ps1')
$Cfg = Get-KitConfig $Kit
if (-not $TimeZone) { $TimeZone = (Get-TimeZone).Id }
$NamePrefix = $Cfg.NamePrefix; $IsoPath = $Cfg.IsoPath; $Edition = $Cfg.Edition; $VmRoot = $Cfg.VmRoot
$BaseRoot = $Cfg.BaseRoot; $UpdatesRoot = $Cfg.UpdatesRoot; $AppsRoot = $Cfg.AppsRoot; $SwitchName = $Cfg.SwitchName
$Domain = $Cfg.Domain; $MachineOU = $Cfg.MachineOU; $DomainAdminUser = $Cfg.DomainAdminUser; $Workgroup = $Cfg.Workgroup
# Each step is also written to status\<VM>.build.json so the MCP utility (wait_for_build) can say where a build is
# before the VM exists and reports for itself.
function Set-BuildPhase([string]$m) {
    if (-not $VMName) { return }
    try {
        New-Item -ItemType Directory -Path (Join-Path $Kit 'status') -Force | Out-Null
        @{ VM = $VMName; Phase = $m; At = (Get-Date -Format s) } | ConvertTo-Json | Set-Content -Path (Join-Path $Kit "status\$VMName.build.json") -Encoding UTF8
    } catch { }
}
function Step([string]$m) { Write-Host "`n==> $m" -ForegroundColor Cyan; Set-BuildPhase $m }

# Build request from the MCP utility (mcp\Backend.ps1, tool new_vm). The scheduled task has a fixed command line,
# so the name and size arrive in a file. Used once, only when no parameters were typed and it is under 5 minutes old.
$reqFile = Join-Path $Kit 'requests\build-request.json'
if ($PSBoundParameters.Count -eq 0 -and (Test-Path $reqFile)) {
    $req = $null; $fresh = $false
    try { $fresh = ((Get-Date) - (Get-Item $reqFile).LastWriteTime).TotalMinutes -lt 5; $req = Get-Content $reqFile -Raw | ConvertFrom-Json } catch { }
    Remove-Item $reqFile -Force -ErrorAction SilentlyContinue
    if ($req -and $fresh) {
        if ("$($req.VMName)" -match '^[A-Za-z0-9-]{1,15}$') { $VMName = "$($req.VMName)" }
        if ("$($req.Size)" -in 'Small', 'Medium', 'Large') { $Size = "$($req.Size)" }
        if ($req.NoApps -eq $true) { $NoApps = $true }
        if ($req.Apps) { $Apps = @($req.Apps | ForEach-Object { "$_" } | Where-Object { $_ -match '^[A-Za-z0-9]+$' }) }
        Write-Host "Build request from the MCP utility: name '$VMName', size '$Size', NoApps $([bool]$NoApps)." -ForegroundColor Yellow
    }
}

try {
# ---------- preflight ----------
$isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
if (-not $isAdmin) { throw 'Run this from an ELEVATED PowerShell (Run as administrator).' }
if (-not (Test-Path $IsoPath)) { throw "ISO not found: $IsoPath. Download Windows 11 from Microsoft and put it in $($Cfg.DataRoot)\_ISO, or set IsoPath in config.json." }

if (-not $VMName) {
    # A name is taken by a VM here, or (domain) by an AD computer that has actually joined (an OS is recorded).
    # An AD account a failed build provisioned but no machine ever used is free again (djoin /reuse picks it up).
    $used = @(Get-VM | ForEach-Object Name)
    if (-not $Workgroup) { $used += @(([adsisearcher]"(&(objectClass=computer)(name=$NamePrefix*)(operatingSystem=*))").FindAll() | ForEach-Object { "$($_.Properties['name'])" }) }
    $n = 1; while ($used -contains ('{0}{1:D2}' -f $NamePrefix, $n)) { $n++ }
    $VMName = '{0}{1:D2}' -f $NamePrefix, $n
}
if ($VMName.Length -gt 15) { throw 'Computer names must be 15 characters or fewer.' }

# ---------- size: 10-second chooser (no key = Medium) ----------
$sizes = @{ Small = @(2, 8GB); Medium = @(4, 16GB); Large = @(8, 32GB) }
if (-not $Size) {
    $Size = 'Medium'
    Write-Host "`nSize for $VMName - press S (2 vCPU / 8 GB), M (4 / 16 GB) or L (8 / 32 GB). Medium in 10 s..." -ForegroundColor Yellow
    $until = (Get-Date).AddSeconds(10)
    try {
        while ((Get-Date) -lt $until) {
            if ([Console]::KeyAvailable) {
                switch ([Console]::ReadKey($true).KeyChar.ToString().ToUpper()) { 'S' { $Size = 'Small' } 'L' { $Size = 'Large' } default { $Size = 'Medium' } }
                break
            }
            [System.Threading.Thread]::Sleep(200)
        }
    } catch { }   # no console (e.g. redirected) -> Medium
}
if (-not $Cpu)         { $Cpu = $sizes[$Size][0] }
if (-not $MemoryBytes) { $MemoryBytes = $sizes[$Size][1] }
if (Get-VM -Name $VMName -ErrorAction SilentlyContinue) { throw "A VM named $VMName already exists." }
$VmDir = Join-Path $VmRoot $VMName
$Vhdx  = Join-Path $VmDir "$VMName.vhdx"
if (Test-Path $Vhdx) { throw "Disk already exists: $Vhdx" }

if (-not $SwitchName) {
    $sw = Get-VMSwitch -SwitchType External | Select-Object -First 1
    if (-not $sw) {
        $nics = (Get-NetAdapter -Physical | Where-Object Status -eq 'Up' | ForEach-Object { "$($_.Name) ($($_.InterfaceDescription))" }) -join '; '
        throw "No External switch exists. Create one first, e.g. New-VMSwitch -Name 'External' -NetAdapterName '<adapter>' -AllowManagementOS `$true  (adapters up: $nics). It drops host networking for a few seconds."
    }
    $SwitchName = $sw.Name
}
Write-Host "VM $VMName | $Edition | $Cpu vCPU | $($MemoryBytes/1GB) GB RAM | $($DiskBytes/1GB) GB disk | switch '$SwitchName' | $VmDir"

# ---------- Hyper-V Administrators ----------
if (-not $SkipHyperVGroup) {
    $me = [Security.Principal.WindowsIdentity]::GetCurrent().Name
    if ((Get-LocalGroupMember -Group 'Hyper-V Administrators').Name -notcontains $me) {
        Add-LocalGroupMember -Group 'Hyper-V Administrators' -Member $me; Write-Host "Added $me to Hyper-V Administrators (takes effect at next sign-in)."
    }
}

# ---------- LocalAdmin password (no prompt) ----------
# secrets\LocalAdmin-default.xml (from Set-Win11DefaultPassword.ps1) = one fixed password for every VM.
# Otherwise a random password per VM. Saved DPAPI-encrypted (only this Windows user on this PC can read it).
# Get-Win11VmPassword.ps1 -VMName <name> shows it.
Step 'LocalAdmin password'
$secrets = Join-Path $Kit 'secrets'
New-Item -ItemType Directory -Path $secrets -Force | Out-Null
$defaultCred = Join-Path $secrets 'LocalAdmin-default.xml'
if (Test-Path $defaultCred) {
    $pwSecure = (Import-Clixml $defaultCred).Password
    Write-Host 'Using your saved default LocalAdmin password.'
} else {
    $chars = 'ABCDEFGHJKLMNPQRSTUVWXYZabcdefghijkmnopqrstuvwxyz23456789!#%+=?'.ToCharArray()
    $rng = [Security.Cryptography.RandomNumberGenerator]::Create(); $bytes = New-Object byte[] 20; $rng.GetBytes($bytes)
    $pwSecure = New-Object Security.SecureString
    foreach ($b in $bytes) { $pwSecure.AppendChar($chars[$b % $chars.Length]) }
    $pwSecure.AppendChar('7'); $pwSecure.AppendChar('k'); $pwSecure.AppendChar('Q'); $pwSecure.AppendChar('!')   # complexity guaranteed
    Write-Host "Random LocalAdmin password generated. Show it with: Get-Win11VmPassword.ps1 -VMName $VMName"
}
New-Object Management.Automation.PSCredential('LocalAdmin', $pwSecure) | Export-Clixml -Path (Join-Path $secrets "$VMName-LocalAdmin.xml")
$bstr = [Runtime.InteropServices.Marshal]::SecureStringToBSTR($pwSecure)
$adminPwEncoded = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes([Runtime.InteropServices.Marshal]::PtrToStringBSTR($bstr) + 'Password'))
[Runtime.InteropServices.Marshal]::ZeroFreeBSTR($bstr)

# ---------- patched base disk (before djoin, so a long build can't strand an AD object) ----------
# VM first, patches after: start from the newest base disk already on D:, let the VM's own
# Windows Update loop add what is newer, and refresh the base disk in the background once the VM is running,
# so the next VM is at most one update behind. -FreshBase = old way (bake updates first). No base yet = build one.
Step 'Patched base disk'
$base = $null; $refreshBase = $false
if (-not $FreshBase -and -not $SkipUpdates) {
    $base = Get-LatestWin11BaseDisk -IsoPath $IsoPath -Edition $Edition -BaseRoot $BaseRoot
    if ($base) { Write-Host "Using newest base disk on D: $base (Windows Update in the VM adds anything newer)."; $refreshBase = $true }
}
if (-not $base) { $base = Get-Win11BaseDisk -IsoPath $IsoPath -Edition $Edition -DiskBytes $DiskBytes -BaseRoot $BaseRoot -UpdatesRoot $UpdatesRoot -SkipUpdates:$SkipUpdates }

if (-not $NoApps) {
    Step 'App cache'
    $wanted = if ($Apps.Count) { @($Apps) } else { @('SSMS22', 'PowerShell', 'Git', 'NotepadPP') }
    try { Update-Win11AppCache -AppsRoot $AppsRoot -Apps $wanted }
    catch { Write-Warning "App cache refresh failed ($($_.Exception.Message)); using whatever is already in $AppsRoot." }
}

# ---------- offline domain join blob (domain only) ----------
$blob = ''
if (-not $Workgroup) {
Step "djoin /provision $VMName in $Domain"
# djoin insists on /savefile even with /printblob; the file holds the machine secret, so it is deleted right after.
$odjFile = Join-Path $env:TEMP "odj-$VMName-$([guid]::NewGuid().ToString('N')).txt"
$djoinArgs = @('/provision', '/domain', $Domain, '/machine', $VMName, '/savefile', $odjFile, '/printblob', '/reuse')
if ($MachineOU) { $djoinArgs += @('/machineou', $MachineOU) }
$eap = $ErrorActionPreference; $ErrorActionPreference = 'Continue'   # native stderr must not count as a failure (PS 5.1)
try { $djOut = & 'C:\Windows\System32\djoin.exe' @djoinArgs 2>&1; $djExit = $LASTEXITCODE }
finally { Remove-Item -Path $odjFile -Force -ErrorAction SilentlyContinue; $ErrorActionPreference = $eap }
if ($djExit -ne 0) { $djOut | Out-Host; throw "djoin failed (exit $djExit)." }
$blob = ($djOut | ForEach-Object { "$_".Trim() } | Where-Object { $_ -match '^[A-Za-z0-9+/=]{200,}$' } | Select-Object -First 1)
if (-not $blob) { $djOut | Out-Host; throw 'Could not find the offline-join blob in djoin output.' }
Write-Host "Computer account ready."
}

# ---------- this VM's disk ----------
Step "Copying base disk for $VMName"
New-Item -ItemType Directory -Path $VmDir -Force | Out-Null
Copy-Item -Path $base -Destination $Vhdx
Set-ItemProperty -Path $Vhdx -Name IsReadOnly -Value $false
$baseSize = (Get-VHD -Path $Vhdx).Size
if ($DiskBytes -gt $baseSize) { Resize-VHD -Path $Vhdx -SizeBytes $DiskBytes }
$mounted = $false
try {
    $disk = Mount-VHD -Path $Vhdx -Passthru | Get-Disk; $mounted = $true
    $os = Get-Partition -DiskNumber $disk.Number | Where-Object { $_.GptType -eq '{ebd0a0a2-b9e5-4433-87c0-68b6b72699c7}' } | Sort-Object Size -Descending | Select-Object -First 1
    if ($DiskBytes -gt $baseSize) { $max = (Get-PartitionSupportedSize -DiskNumber $disk.Number -PartitionNumber $os.PartitionNumber).SizeMax; Resize-Partition -DiskNumber $disk.Number -PartitionNumber $os.PartitionNumber -Size $max }
    if (-not $os.DriveLetter) { $os | Add-PartitionAccessPath -AssignDriveLetter; $os = Get-Partition -DiskNumber $disk.Number -PartitionNumber $os.PartitionNumber }
    $osL = $os.DriveLetter
    if (-not (Test-Path "${osL}:\Windows")) { throw "No Windows folder on ${osL}: in the copied disk." }

    $xml = Get-Content -Raw -Path (Join-Path $Kit 'unattend-template.xml')
    if ($Workgroup) { $xml = [regex]::Replace($xml, '(?s)<!--DOMAIN-->.*?<!--/DOMAIN-->', '') }
    $org = [Security.SecurityElement]::Escape($Cfg.OrganizationName)
    $xml = $xml.Replace('__ORG__', $org).Replace('__COMPUTERNAME__', $VMName).Replace('__TIMEZONE__', $TimeZone).
                Replace('__ODJBLOB__', $blob).Replace('__ADMINPW__', $adminPwEncoded).
                Replace('__DOMAIN__', $Domain).Replace('__DOMAINUSER__', $DomainAdminUser).
                Replace('__FWENABLED__', $(if ($Cfg.DisableFirewall) { 'false' } else { 'true' }))
    [void][xml]$xml   # throws if not well-formed
    New-Item -ItemType Directory -Path "${osL}:\Windows\Panther" -Force | Out-Null
    [IO.File]::WriteAllText("${osL}:\Windows\Panther\unattend.xml", $xml, (New-Object Text.UTF8Encoding($false)))
    New-Item -ItemType Directory -Path "${osL}:\Windows\Setup\Scripts" -Force | Out-Null
    Copy-Item -Path (Join-Path $Kit 'guest\*') -Destination "${osL}:\Windows\Setup\Scripts" -Force

    @{ NoUacPrompts = $Cfg.NoUacPrompts; NoDeviceEncryption = $Cfg.NoDeviceEncryption } | ConvertTo-Json | Set-Content -Path "${osL}:\Windows\Setup\Scripts\lab-options.json"

    # Only with DisableDefender: the Defender lab policy (lib\defender-lab.reg) into the VM's offline SOFTWARE hive. Done here, not in a
    # guest script, because Defender's script scanner blocks a PowerShell script that changes Defender.
    $regFile = Join-Path $Kit 'lib\defender-lab.reg'
    if ($Cfg.DisableDefender -and (Test-Path $regFile)) {
        & 'C:\Windows\System32\reg.exe' load 'HKLM\BPSVM_SOFT' "${osL}:\Windows\System32\config\SOFTWARE" | Out-Null
        if ($LASTEXITCODE -eq 0) {
            try {
                $tmpReg = "${osL}:\ProgramData\BPS\defender-lab-offline.reg"
                New-Item -ItemType Directory -Path "${osL}:\ProgramData\BPS" -Force | Out-Null
                (Get-Content -Raw $regFile).Replace('HKEY_LOCAL_MACHINE\SOFTWARE\', 'HKEY_LOCAL_MACHINE\BPSVM_SOFT\') | Set-Content -Path $tmpReg -Encoding Unicode
                # reg.exe prints its success message on stderr; with Stop, PowerShell 5.1 would treat that as a failure
                $eap = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
                & 'C:\Windows\System32\reg.exe' import $tmpReg 2>&1 | Out-Null
                $ErrorActionPreference = $eap
                if ($LASTEXITCODE -eq 0) { Write-Host 'Defender lab policy written (C:\ excluded).' } else { Write-Warning 'Defender policy import failed.' }
                Remove-Item $tmpReg -Force -ErrorAction SilentlyContinue
            } finally { [gc]::Collect(); & 'C:\Windows\System32\reg.exe' unload 'HKLM\BPSVM_SOFT' | Out-Null }
        } else { Write-Warning 'Could not load the VM registry for the Defender policy.' }
    }

    if (-not $NoApps -and (Test-Path $AppsRoot)) {
        $vmApps = "${osL}:\ProgramData\BPS\Apps"
        New-Item -ItemType Directory -Path $vmApps -Force | Out-Null
        foreach ($d in $wanted) {
            if (Test-Path (Join-Path $AppsRoot $d)) { Copy-Item -Path (Join-Path $AppsRoot $d) -Destination $vmApps -Recurse -Force }
        }
        @{ DomainUser = $(if ($Workgroup) { '' } else { "$Domain\$DomainAdminUser" }); Built = (Get-Date -Format s) } | ConvertTo-Json | Set-Content -Path "$vmApps\build.json"
        Write-Host "Copied apps into the VM disk."
    }
    # which apps this VM is meant to have, for the MCP utility's verify_vm (host side: a bare VM has no Apps folder)
    try {
        $expect = if ($NoApps) { @() } elseif ($Apps.Count) { @($Apps) } else { @('SSMS22', 'PowerShell', 'Git', 'NotepadPP') }
        New-Item -ItemType Directory -Path (Join-Path $Kit 'status') -Force | Out-Null
        @{ VM = $VMName; Apps = @($expect); By = 'build'; At = (Get-Date -Format s) } | ConvertTo-Json | Set-Content -Path (Join-Path $Kit "status\$VMName.profile.json") -Encoding UTF8
    } catch { }
} finally {
    if ($mounted) { Dismount-VHD -Path $Vhdx }
    $xml = $null; $adminPwEncoded = $null
}

# ---------- VM ----------
Step 'Creating the VM'
New-VM -Name $VMName -Generation 2 -MemoryStartupBytes $MemoryBytes -VHDPath $Vhdx -SwitchName $SwitchName -Path $VmRoot | Out-Null
Set-VMMemory    -VMName $VMName -DynamicMemoryEnabled $false
Set-VMProcessor -VMName $VMName -Count $Cpu   # no nested virtualization
if (-not (Get-VMHost).EnableEnhancedSessionMode) { Set-VMHost -EnableEnhancedSessionMode $true }   # clipboard + drives in the console
Set-VMFirmware  -VMName $VMName -EnableSecureBoot On -SecureBootTemplate 'MicrosoftWindows'
Set-VMKeyProtector -VMName $VMName -NewLocalKeyProtector
Enable-VMTPM    -VMName $VMName
Set-VM          -VMName $VMName -AutomaticCheckpointsEnabled $false -CheckpointType Production -Notes "Built $(Get-Date -Format s) from $(Split-Path $base -Leaf)"
Enable-VMIntegrationService -VMName $VMName -Name 'Guest Service Interface'
Set-VMVideo     -VMName $VMName -HorizontalResolution 1920 -VerticalResolution 1080 -ResolutionType Single   # plain console; Enhanced Session/RDP fit your window

# One-click Remote Desktop file: on your desktop and next to the VM (full screen, all monitors, clipboard, drives)
$rdpHost = if ($Workgroup) { $VMName } else { "$VMName.$Domain" }
$rdpUser = if ($Workgroup) { "$VMName\LocalAdmin" } else { "$Domain\$DomainAdminUser" }
$rdp = @"
full address:s:$rdpHost
username:s:$rdpUser
screen mode id:i:2
use multimon:i:1
dynamic resolution:i:1
smart sizing:i:1
redirectclipboard:i:1
drivestoredirect:s:*
audiomode:i:0
authentication level:i:2
prompt for credentials:i:0
"@
foreach ($p in @((Join-Path $VmDir "$VMName.rdp"), (Join-Path ([Environment]::GetFolderPath('Desktop')) "$VMName.rdp"))) {
    Set-Content -Path $p -Value $rdp -Encoding ASCII
}
Write-Host "Remote Desktop file: $VMName.rdp on your desktop."
Start-VM -Name $VMName
Write-Host "Started $VMName." -ForegroundColor Green
Set-BuildPhase 'VM started: Windows setup, then domain join, apps and the update loop'

# Refresh the base disk for NEXT time, in the background (task \HyperVKit\Prep Win11 Base: Catalog lookup, download,
# bake). It only builds when a newer update exists; this VM is not touched by it.
if ($refreshBase) {
    $eap = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
    try {
        $null = & 'C:\Windows\System32\schtasks.exe' /run /tn '\HyperVKit\Prep Win11 Base' 2>&1
        if ($LASTEXITCODE -eq 0) { Write-Host 'Base disk refresh for the next VM started in the background (task \HyperVKit\Prep Win11 Base).' }
        else { Write-Warning 'Could not start \HyperVKit\Prep Win11 Base; run Prep Win11 Base later to refresh the base disk.' }
    } finally { $ErrorActionPreference = $eap }
}

if ($NoWait) { Write-Host "Watch progress: & '$Kit\Get-Win11VmStatus.ps1' -VMName $VMName -Watch"; return }

# ---------- wait for updates, then checkpoint ----------
Step "Waiting for Windows Update (up to $WaitHours h). Safe to close this window; the VM carries on."
$deadline = (Get-Date).AddHours($WaitHours); $last = ''
while ((Get-Date) -lt $deadline) {
    $s = & (Join-Path $Kit 'Get-Win11VmStatus.ps1') -VMName $VMName -PassThru
    $line = "state=$($s.State) ip=$($s.IP) domain=$($s.DomainJoined) apps=$($s.AppsStatus) updates=$($s.WUStatus)"
    if ($line -ne $last) { Write-Host "$(Get-Date -Format HH:mm)  $line"; $last = $line }
    if ($s.WUStatus -like 'Done*' -or $s.WUStatus -like 'Stopped*') { break }
    [System.Threading.Thread]::Sleep(60000)
}
if ($s.WUStatus -like 'Done*') {
    Checkpoint-VM -Name $VMName -SnapshotName 'Clean - patched'
    Set-BuildPhase 'Done: fully patched, checkpoint "Clean - patched" taken'
    Write-Host "`n$VMName is fully patched. Checkpoint 'Clean - patched' taken." -ForegroundColor Green
} else {
    Write-Warning "Updates not finished ($($s.WUStatus)). No checkpoint taken. Check later with Get-Win11VmStatus.ps1."
    Set-BuildPhase "Build window stopped waiting: updates not finished ($($s.WUStatus)), no checkpoint taken"
}
Write-Host "READY. Sign in: double-click $VMName.rdp on your desktop (as $rdpUser)." -ForegroundColor Green

# ---------- after your first sign-in: Claude, Claude Code -> checkpoint "Ready - apps" ----------
if ($Apps -contains 'ClaudeCode' -and $s.WUStatus -like 'Done*') {
    Step 'Waiting for your first sign-in to finish Claude and Claude Code (close this window to skip the checkpoint)'
    $deadline = (Get-Date).AddHours(12)
    while ((Get-Date) -lt $deadline) {
        $s = & (Join-Path $Kit 'Get-Win11VmStatus.ps1') -VMName $VMName -PassThru
        if ($s.FirstSignIn -like 'Done*') {
            Checkpoint-VM -Name $VMName -SnapshotName 'Ready - apps'
            Write-Host "`nFirst sign-in finished ($($s.FirstSignIn)). Checkpoint 'Ready - apps' taken." -ForegroundColor Green
            break
        }
        [System.Threading.Thread]::Sleep(60000)
    }
}
}
catch {
    Write-Host "`nFAILED: $($_.Exception.Message)" -ForegroundColor Red
    Set-BuildPhase "FAILED: $($_.Exception.Message)"
    Write-Host $_.ScriptStackTrace -ForegroundColor DarkGray
}
