<#
  Backend.ps1 - the PowerShell side of the Hyper-V kit MCP utility (mcp\server.py calls it, one tool per run).
  Prints ONE JSON object. Runs as you, NOT elevated: it needs "Hyper-V Administrators" only.
  RULES:
    - Nothing here deletes a VM or turns one off hard. Remove stays manual (Remove Win11 VM).
      stop_vm is an orderly Windows shutdown and needs confirm = true.
    - restore_checkpoint needs confirm = true, refuses a VM with a protect mark or a running update loop,
      and takes a "Before restore ..." checkpoint first so the restore itself can be undone.
    - new_vm, checkpoint_vm, prep_base and protect_vm change things only with confirm = true; without it they
      return a preview.
    - A protect mark is a line in the VM's Notes ("PROTECTED until ..."): every session and Hyper-V Manager see it.
    - A LocalAdmin password is read from secrets\ to sign in to a VM and is never returned or logged.
    - run_in_vm / verify_vm / log tails work only for VMs this kit built (a secrets\<VM>-LocalAdmin.xml exists).
  Hand test:  powershell.exe -NoProfile -ExecutionPolicy Bypass -File <kit>\mcp\Backend.ps1 -Tool list_vms
#>
param(
    [Parameter(Mandatory)][ValidateSet('list_vms', 'get_build_status', 'new_vm', 'verify_vm', 'run_in_vm', 'checkpoint_vm',
                 'wait_for_build', 'prep_base', 'protect_vm', 'get_vm_events', 'screenshot_vm',
                 'copy_to_vm', 'copy_from_vm', 'start_vm', 'stop_vm', 'list_profiles',
                 'restore_checkpoint', 'send_keys', 'click_vm',
                 'update_vm', 'wait_for_vm', 'check_kit', 'apply_profile',
                 'measure_vms', 'get_storage')]
    [string]$Tool,
    [string]$ArgsFile = ''      # JSON file with the tool's arguments (server.py writes it)
)
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
$Kit      = Split-Path -Parent (Split-Path -Parent $MyInvocation.MyCommand.Path)
$Secrets  = Join-Path $Kit 'secrets'
$ReqDir   = Join-Path $Kit 'requests'
$StatDir  = Join-Path $Kit 'status'      # build phase from New-Win11Vm.ps1 + what this utility last saw (not in git)
$ShotDir  = Join-Path $env:TEMP 'hvkit'
. (Join-Path $Kit 'lib\Config.ps1')
$Cfg      = Get-KitConfig $Kit
$BaseRoot = $Cfg.BaseRoot
$TaskName = '\HyperVKit\New Win11 VM'
$MaxOut   = 20000

$a = @{}
if ($ArgsFile -and (Test-Path -LiteralPath $ArgsFile)) {
    $o = Get-Content -LiteralPath $ArgsFile -Raw | ConvertFrom-Json
    foreach ($p in $o.PSObject.Properties) { $a[$p.Name] = $p.Value }
}

function Get-VmOrThrow([string]$name) {
    if ($name -notmatch '^[A-Za-z0-9-]{1,15}$') { throw "VM name '$name' is not valid (letters, digits, hyphen; 15 or fewer)." }
    $vm = Get-VM -Name $name -ErrorAction SilentlyContinue
    if (-not $vm) { throw "No VM named $name on this PC. list_vms shows the names." }
    $vm
}
function Test-KitVm([string]$name) { Test-Path -LiteralPath (Join-Path $Secrets "$name-LocalAdmin.xml") }

# What the guest published to the host (no sign-in needed). Empty when the VM is off.
# Set by list_vms: every VM's guest values and IPs read in one query each, instead of one slow lookup per VM.
$script:Bulk = $null
function Get-Bulk {
    $ns = 'root\virtualization\v2'
    $b = @{ Kvp = @{}; Ip = @{}; Disk = @{}; Snap = @{} }
    foreach ($c in Get-CimInstance -Namespace $ns -ClassName Msvm_VirtualSystemSettingData -Filter "VirtualSystemType LIKE 'Microsoft:Hyper-V:Snapshot%'") {
        $id = "$($c.VirtualSystemIdentifier)"; $b.Snap[$id] = @($b.Snap[$id]) + [pscustomobject]@{ Name = $c.ElementName; CreationTime = $c.CreationTime } }
    foreach ($c in Get-CimInstance -Namespace $ns -ClassName Msvm_KvpExchangeComponent) { $b.Kvp["$($c.SystemName)"] = @($c.GuestExchangeItems) }
    foreach ($c in Get-CimInstance -Namespace $ns -ClassName Msvm_GuestNetworkAdapterConfiguration) {
        $id = "$($c.InstanceID)".Split('\')[1]; $b.Ip[$id] = @($b.Ip[$id]) + @($c.IPAddresses) }
    # attached disks only: a checkpoint's settings carry the checkpoint's own id, not the VM's
    foreach ($c in Get-CimInstance -Namespace $ns -ClassName Msvm_StorageAllocationSettingData -Filter "ResourceSubType='Microsoft:Hyper-V:Virtual Hard Disk'") {
        $id = "$($c.InstanceID)".Split('\')[0] -replace '^Microsoft:', ''; $b.Disk[$id] = @($b.Disk[$id]) + @($c.HostResource) }
    $b
}

function Get-Kvp([string]$name, [string]$id = '') {
    $kvp = @{}
    try {
        $items = $null
        if ($script:Bulk -and $id) { $items = $script:Bulk.Kvp[$id] }
        else {
            $cs = Get-CimInstance -Namespace root\virtualization\v2 -ClassName Msvm_ComputerSystem -Filter "ElementName='$name'"
            if ($cs) { $items = (Get-CimAssociatedInstance -InputObject $cs -ResultClassName Msvm_KvpExchangeComponent -ErrorAction SilentlyContinue).GuestExchangeItems }
        }
        if ($items) {
            foreach ($item in @($items)) {
                if (-not $item) { continue }
                $x = [xml]$item
                $kvp[($x.INSTANCE.PROPERTY | Where-Object Name -eq 'Name').VALUE] = ($x.INSTANCE.PROPERTY | Where-Object Name -eq 'Data').VALUE
            }
        }
    } catch { }
    $kvp
}

function Read-Stat([string]$file) {
    $p = Join-Path $StatDir $file
    if (Test-Path -LiteralPath $p) { try { return (Get-Content -LiteralPath $p -Raw | ConvertFrom-Json) } catch { } }
    $null
}
function Write-Stat([string]$file, $obj) {
    try { New-Item -ItemType Directory -Path $StatDir -Force | Out-Null; $obj | ConvertTo-Json | Set-Content -LiteralPath (Join-Path $StatDir $file) -Encoding UTF8 } catch { }
}

# Live update status, and what was last seen: a VM that is rebooting between update rounds reports nothing for a while.
function Get-UpdateStatus($vm) {
    $kvp = if ($vm.State -eq 'Running') { Get-Kvp $vm.Name "$($vm.Id)" } else { @{} }
    $live = "$($kvp['WUStatus'])"
    if ($live) { Write-Stat "$($vm.Name).seen.json" @{ WUStatus = $live; WURound = "$($kvp['WURound'])"; At = (Get-Date -Format s) } }
    $seen = Read-Stat "$($vm.Name).seen.json"
    $text = if ($live) { $live }
            elseif ($vm.State -eq 'Running' -and $seen) { "no answer right now (starting or rebooting?); last seen '$($seen.WUStatus)' round $($seen.WURound) at $($seen.At)" }
            elseif ($vm.State -eq 'Running') { 'no status reported yet' }
            else { '' }
    [pscustomobject]@{ Kvp = $kvp; Live = $live; Text = $text }
}

# "PROTECTED until 2026-12-16: reason" line in the VM's Notes. Returns '' when there is none or it has run out.
function Get-Protect($vm) {
    $m = [regex]::Match("$($vm.Notes)", '(?m)^PROTECTED until (\d{4}-\d{2}-\d{2}): (.*)$')
    if (-not $m.Success) { return '' }
    if ([datetime]$m.Groups[1].Value -lt (Get-Date).Date) { return '' }
    "DO NOT REVERT, RESET OR DELETE until $($m.Groups[1].Value): $($m.Groups[2].Value.Trim())"
}

# Second Tuesday of this month, or of last month when that day has not come yet: Microsoft's monthly update day.
function Get-LastPatchTuesday {
    foreach ($back in 0, 1) {
        $d = (Get-Date -Day 1).Date.AddMonths(-$back)
        while ($d.DayOfWeek -ne 'Tuesday') { $d = $d.AddDays(1) }
        $d = $d.AddDays(7)
        if ($d -le (Get-Date)) { return $d }
    }
}
function Get-BaseInfo {
    $base = Get-ChildItem -LiteralPath $BaseRoot -Filter '*.vhdx' -ErrorAction SilentlyContinue | Where-Object { $_.Name -notlike '*.building.vhdx' } |
            Sort-Object LastWriteTime -Descending | Select-Object -First 1
    $pt = Get-LastPatchTuesday
    $building = [bool](Get-ChildItem -LiteralPath $BaseRoot -Filter '*.building.vhdx' -ErrorAction SilentlyContinue)
    [pscustomobject]@{
        Name     = if ($base) { $base.Name } else { '' }
        Made     = if ($base) { $base.LastWriteTime.ToString('yyyy-MM-dd') } else { '' }
        Behind   = (-not $base) -or ($base.LastWriteTime -lt $pt)
        PatchDay = $pt.ToString('yyyy-MM-dd')
        Building = $building
    }
}

# ".\LocalAdmin": on a domain-joined VM a bare "LocalAdmin" is refused as an invalid credential
function Get-GuestCred([string]$name) {
    $saved = Import-Clixml -LiteralPath (Join-Path $Secrets "$name-LocalAdmin.xml")
    New-Object System.Management.Automation.PSCredential('.\LocalAdmin', $saved.Password)
}
function Get-Profiles {
    $f = Join-Path $Kit 'profiles.json'
    if (-not (Test-Path -LiteralPath $f)) { throw "profiles.json is missing from $Kit." }
    Get-Content -LiteralPath $f -Raw | ConvertFrom-Json
}

# The VM's console keyboard or mouse (Hyper-V's own devices: what Virtual Machine Connection uses).
function Get-ConsoleDevice($vm, [string]$class) {
    if (-not (Test-KitVm $vm.Name)) { throw "$($vm.Name) was not built by this kit; the utility sends console input only to kit-built VMs." }
    if ($vm.State -ne 'Running') { throw "$($vm.Name) is $($vm.State), not Running." }
    $cs = Get-CimInstance -Namespace root\virtualization\v2 -ClassName Msvm_ComputerSystem -Filter "ElementName='$($vm.Name)'"
    $dev = Get-CimAssociatedInstance -InputObject $cs -ResultClassName $class | Select-Object -First 1
    if (-not $dev) { throw "$($vm.Name) has no $class device right now." }
    $dev
}
function Invoke-Dev($dev, [string]$method, $arguments) {
    $r = if ($arguments) { Invoke-CimMethod -InputObject $dev -MethodName $method -Arguments $arguments } else { Invoke-CimMethod -InputObject $dev -MethodName $method }
    if ($r.ReturnValue -ne 0) { throw "Hyper-V refused $method (code $($r.ReturnValue))." }
}
$KeyCodes = @{ enter = 0x0D; tab = 0x09; esc = 0x1B; escape = 0x1B; space = 0x20; backspace = 0x08; delete = 0x2E; del = 0x2E; insert = 0x2D
               up = 0x26; down = 0x28; left = 0x25; right = 0x27; home = 0x24; end = 0x23; pageup = 0x21; pagedown = 0x22
               win = 0x5B; ctrl = 0x11; alt = 0x12; shift = 0x10; printscreen = 0x2C }
function Get-KeyCode([string]$k) {
    $k = $k.Trim().ToLower()
    if ($KeyCodes.ContainsKey($k)) { return [uint32]$KeyCodes[$k] }
    if ($k -match '^f([1-9]|1[0-2])$') { return [uint32](0x6F + [int]$Matches[1]) }
    if ($k -match '^[a-z0-9]$') { return [uint32][int][char]$k.ToUpper() }
    throw "Unknown key '$k'. Use Enter, Tab, Esc, Space, Backspace, Delete, Insert, Up, Down, Left, Right, Home, End, PageUp, PageDown, Win, F1-F12, a letter or digit, a combination like Ctrl+Shift+Esc or Alt+F4, or CtrlAltDel."
}

# Runs script text inside the VM over PowerShell Direct as its LocalAdmin. Returns the objects the script emits.
function Invoke-Guest([string]$name, [string]$scriptText, [int]$timeoutSec = 120) {
    $vm = Get-VmOrThrow $name
    if (-not (Test-KitVm $name)) { throw "$name was not built by this kit (no saved LocalAdmin sign-in), so the utility cannot sign in to it." }
    if ($vm.State -ne 'Running') { throw "$name is $($vm.State), not Running. Start it first; this utility does not start or stop VMs." }
    $cred = Get-GuestCred $name
    $job = Invoke-Command -VMName $name -Credential $cred -ScriptBlock { param($t) & ([scriptblock]::Create($t)) } -ArgumentList $scriptText -AsJob
    if (-not (Wait-Job -Job $job -Timeout $timeoutSec)) {
        Stop-Job -Job $job; Remove-Job -Job $job -Force
        throw "The script in $name did not finish in $timeoutSec seconds and was stopped."
    }
    $errs = @()
    $out = Receive-Job -Job $job -ErrorAction SilentlyContinue -ErrorVariable errs
    $failed = $job.State -eq 'Failed'
    $reason = if ($failed) { "$($job.ChildJobs[0].JobStateInfo.Reason.Message)" } else { '' }
    Remove-Job -Job $job -Force
    if ($failed -and -not $out) { throw "Could not run in ${name}: $reason $($errs -join ' | ')" }
    [pscustomobject]@{ Output = $out; Errors = @($errs | ForEach-Object { "$_" }) }
}

function Limit-Text([string]$t) {
    if ($t.Length -le $MaxOut) { return $t }
    $t.Substring(0, $MaxOut) + "`n... cut: $($t.Length - $MaxOut) more characters. Ask for less output (Select-Object -First, a filter)."
}

# Disk traffic right now, per virtual disk, from Hyper-V's own counters (readable without elevation). The counter
# instance name is the disk path with every \ turned into -, behind a "--?-" prefix. It keeps the file name the disk
# had when it was attached, so after a checkpoint the path is a newer .avhdx: match on the name without _<guid>.
function Get-DiskKey([string]$path) { ($path -replace '^--\?-', '' -replace '\\', '-' -replace '(_[0-9A-Fa-f]{8}(-[0-9A-Fa-f]{4}){3}-[0-9A-Fa-f]{12})?\.a?vhdx?$', '').ToLower() }
$script:DiskCounters = $null
function Get-DiskIo($vm, $keys = $null) {   # keys: the VM's disk keys, when the caller samples repeatedly
    if ($null -eq $keys) { $keys = @(Get-VMHardDiskDrive -VM $vm -ErrorAction SilentlyContinue | ForEach-Object { Get-DiskKey "$($_.Path)" }) }
    if ($null -eq $script:DiskCounters) {
        $script:DiskCounters = @{}
        try { foreach ($c in Get-CimInstance -ClassName Win32_PerfFormattedData_Counters_HyperVVirtualStorageDevice -ErrorAction Stop) {
                  if ("$($c.Name)" -notmatch '\.a?vhdx?$') { continue }
                  $k = Get-DiskKey $c.Name; $script:DiskCounters[$k] = @($script:DiskCounters[$k]) + $c } }
        catch { $script:DiskCounters = @{ unreadable = $true } }
    }
    if ($script:DiskCounters.ContainsKey('unreadable')) { return $null }
    $rd = 0.0; $wr = 0.0; $iops = 0.0; $seen = 0
    foreach ($key in $keys) {
        foreach ($c in @($script:DiskCounters[$key] | Where-Object { $_ })) { $seen++; $rd += $c.ReadBytesPersec; $wr += $c.WriteBytesPersec; $iops += $c.ReadOperationsPerSec + $c.WriteOperationsPerSec }
    }
    if (-not $seen) { return $null }
    [pscustomobject]@{ ReadMBps = [math]::Round($rd / 1MB, 2); WriteMBps = [math]::Round($wr / 1MB, 2); Iops = [int]$iops }
}

function Get-HostNow {
    $os = Get-CimInstance Win32_OperatingSystem
    $cpu = Get-CimInstance -ClassName Win32_PerfFormattedData_HvStats_HyperVHypervisorLogicalProcessor -Filter "Name='_Total'" -ErrorAction SilentlyContinue
    [ordered]@{
        logicalProcessors = (Get-CimInstance Win32_ComputerSystem).NumberOfLogicalProcessors
        cpuPercent        = if ($cpu) { [int]$cpu.PercentTotalRunTime } else { $null }
        ramTotalGB        = [math]::Round($os.TotalVisibleMemorySize / 1MB, 1)
        ramFreeGB         = [math]::Round($os.FreePhysicalMemory / 1MB, 1)
    }
}

# Every file one VM's disks are made of: what is attached now plus every checkpoint's disks, each walked back
# through its parents (after a restore, some checkpoints are not on the current chain).
$script:DiskSettings = $null
function Get-DiskFiles($vm) {
    $todo = New-Object System.Collections.Generic.Queue[string]
    # One WMI query lists the disks of the VM and of all its checkpoints. Asking checkpoint by checkpoint takes
    # half a second each, too slow for a VM with 30 of them.
    if ($null -eq $script:DiskSettings) { $script:DiskSettings = @(Get-CimInstance -Namespace root\virtualization\v2 -ClassName Msvm_StorageAllocationSettingData -Filter "ResourceSubType='Microsoft:Hyper-V:Virtual Hard Disk'") }
    $ids = @("$($vm.Id)") + @(Get-VMSnapshot -VM $vm -ErrorAction SilentlyContinue | ForEach-Object { "$($_.Id)" })
    $pattern = ($ids | ForEach-Object { [regex]::Escape($_) }) -join '|'
    foreach ($d in @($script:DiskSettings | Where-Object { $_.InstanceID -match $pattern })) { foreach ($h in @($d.HostResource)) { if ($h) { $todo.Enqueue($h) } } }
    $files = @{}; $problems = @()
    while ($todo.Count) {
        $p = $todo.Dequeue()
        if ($files.ContainsKey($p)) { continue }
        try {
            # A checkpoint file (.avhdx) only needs its size: its parent is another checkpoint's disk, already listed.
            # Get-VHD (slow) is kept for .vhdx files, which may sit on a shared base disk.
            if ($p -like '*.avhdx') { $files[$p] = (Get-Item -LiteralPath $p -ErrorAction Stop).Length }
            else {
                $v = Get-VHD -Path $p
                $files[$p] = [long]$v.FileSize
                if ($v.ParentPath) { $todo.Enqueue($v.ParentPath) }
            }
        } catch { $files[$p] = $null; $problems += "$p could not be read: $($_.Exception.Message)" }
    }
    [pscustomobject]@{ Files = $files; Problems = $problems }
}

function Get-VmRow($vm) {
    $us = Get-UpdateStatus $vm; $kvp = $us.Kvp
    $upd = Read-Stat "$($vm.Name).updates.json"
    $snaps = @($(if ($script:Bulk) { $script:Bulk.Snap["$($vm.Id)"] | Where-Object { $_ } } else { Get-VMSnapshot -VMName $vm.Name -ErrorAction SilentlyContinue }) | Sort-Object CreationTime)
    $stale = @(); if ($upd -and $upd.At) { $stale = @($snaps | Where-Object { $_.CreationTime -lt [datetime]$upd.At } | ForEach-Object Name) }
    $on = $vm.State -eq 'Running'
    $id = "$($vm.Id)"
    $diskKeys = if ($script:Bulk) { @($script:Bulk.Disk[$id] | Where-Object { $_ } | ForEach-Object { Get-DiskKey "$_" }) } else { $null }
    $io = if ($on) { Get-DiskIo $vm $diskKeys } else { $null }
    $ips = if ($script:Bulk) { $script:Bulk.Ip[$id] } else { ($vm | Get-VMNetworkAdapter).IPAddresses }
    [ordered]@{
        name          = $vm.Name
        state         = "$($vm.State)"
        protected     = (Get-Protect $vm)
        builtByKit    = (Test-KitVm $vm.Name)
        cpu           = $vm.ProcessorCount
        memoryGB      = [math]::Round($vm.MemoryStartup / 1GB, 1)
        cpuPercentOfHost = if ($on) { $vm.CPUUsage } else { $null }
        ramAssignedGB = if ($on) { [math]::Round($vm.MemoryAssigned / 1GB, 1) } else { $null }
        ramInUseGB    = if ($on -and $vm.MemoryDemand) { [math]::Round($vm.MemoryDemand / 1GB, 1) } else { $null }
        diskReadMBps  = if ($io) { $io.ReadMBps } else { $null }
        diskWriteMBps = if ($io) { $io.WriteMBps } else { $null }
        diskIops      = if ($io) { $io.Iops } else { $null }
        created       = $vm.CreationTime.ToString('s')
        uptime        = if ($vm.State -eq 'Running') { '{0}d {1:D2}:{2:D2}' -f $vm.Uptime.Days, $vm.Uptime.Hours, $vm.Uptime.Minutes } else { '' }
        ip            = (@($ips) | Where-Object { $_ -match '^\d+\.' }) -join ', '
        notes         = "$($vm.Notes)".Trim()
        checkpoints   = @($snaps | ForEach-Object { "$($_.Name) ($($_.CreationTime.ToString('yyyy-MM-dd HH:mm')))" })
        lastUpdateInstalled = if ($upd) { "$($upd.At) $($upd.Title) (read $($upd.Read))" } else { 'not read yet: get_build_status on the running VM reads it' }
        checkpointsOlderThanLastUpdate = $stale
        updateStatus  = $us.Text
        appsStatus    = "$($kvp['AppsStatus'])"
        firstSignIn   = "$($kvp['FirstSignIn'])"
        domainJoined  = "$($kvp['DomainJoined'])"
    }
}

# ---------------- the checks verify_vm runs inside the VM ----------------
$VerifyScript = @'
$r = New-Object System.Collections.ArrayList
function Add-Check([string]$name, [string]$status, [string]$detail) { [void]$r.Add([pscustomobject]@{ check = $name; status = $status; detail = $detail }) }
function PF($ok) { if ($ok) { 'pass' } else { 'fail' } }
$MuId = '7971f918-a847-4430-9279-4a52d1efe18d'

$cs = Get-CimInstance Win32_ComputerSystem -ErrorAction SilentlyContinue
if ($cs) { Add-Check $(if ($ExpectDomain) { 'Domain joined' } else { 'In a workgroup' }) (PF ($cs.PartOfDomain -eq $ExpectDomain)) "$($cs.Domain)" } else { Add-Check 'Domain or workgroup' 'not checked' 'Windows did not answer (starting up or shutting down?)' }
$os = Get-CimInstance Win32_OperatingSystem -ErrorAction SilentlyContinue
$ubr = (Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion').UBR
Add-Check 'Windows version' 'info' "$($os.Caption) $($os.Version).$ubr"

$task = Get-ScheduledTask -TaskName 'BPS-WindowsUpdateLoop' -ErrorAction SilentlyContinue
$wu = "$((Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\Virtual Machine\Guest' -ErrorAction SilentlyContinue).WUStatus)"
Add-Check 'Update loop finished' (PF ((-not $task) -and ($wu -like 'Done*'))) "status '$wu'; loop task $(if ($task) { 'still registered' } else { 'removed' })"

$mu = $false
try { $sm = New-Object -ComObject Microsoft.Update.ServiceManager; foreach ($s in $sm.Services) { if ($s.ServiceID -eq $MuId) { $mu = $true } } } catch { }
Add-Check 'Microsoft Update on (other Microsoft products)' (PF $mu) $(if ($mu) { 'registered' } else { 'not registered: Windows Update only' })

try {
    $session = New-Object -ComObject Microsoft.Update.Session
    $searcher = $session.CreateUpdateSearcher()
    if ($mu) { $searcher.ServerSelection = 3; $searcher.ServiceID = $MuId }
    $found = $searcher.Search("IsInstalled=0 and IsHidden=0 and Type='Software'")
    $titles = @(); foreach ($u in $found.Updates) { $titles += $u.Title }
    Add-Check 'No pending updates' (PF ($titles.Count -eq 0)) $(if ($titles.Count) { "$($titles.Count) pending: " + (($titles | Select-Object -First 8) -join '; ') } else { 'nothing left to install' })
} catch { Add-Check 'No pending updates' 'not checked' "update search failed: $($_.Exception.Message)" }

$rb = (Test-Path 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Component Based Servicing\RebootPending') -or
      (Test-Path 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\WindowsUpdate\Auto Update\RebootRequired')
Add-Check 'No reboot pending' (PF (-not $rb)) $(if ($rb) { 'Windows wants a reboot' } else { '' })

# $ExpectApps and $ExpectFrom are put in front of this script by verify_vm: the apps this VM is MEANT to have
Add-Check 'Apps expected' 'info' "$(if ($ExpectApps.Count) { $ExpectApps -join ', ' } else { 'none (bare)' }) - from $ExpectFrom"
foreach ($app in @(@{ k = 'SSMS22'; n = 'SSMS 22'; p = 'C:\Program Files\Microsoft SQL Server Management Studio 22\Release\Common7\IDE\SSMS.exe' },
                   @{ k = 'PowerShell'; n = 'PowerShell 7'; p = 'C:\Program Files\PowerShell\7\pwsh.exe' },
                   @{ k = 'Git'; n = 'Git'; p = 'C:\Program Files\Git\cmd\git.exe' },
                   @{ k = 'NotepadPP'; n = 'Notepad++'; p = 'C:\Program Files\Notepad++\notepad++.exe' })) {
    $there = Test-Path -LiteralPath $app.p
    if ($ExpectApps -contains $app.k) { Add-Check "$($app.n) installed" (PF $there) $(if ($there) { (Get-Item -LiteralPath $app.p).VersionInfo.ProductVersion } else { "missing: $($app.p)" }) }
    elseif ($there) { Add-Check "$($app.n) installed" 'info' 'installed, though this VM''s profile does not ask for it' }
}
$bmp = Test-Path -LiteralPath 'C:\ProgramData\BPS\black.bmp'
Add-Check 'Black background picture present' (PF $bmp) 'C:\ProgramData\BPS\black.bmp'
# not the account this check itself signs in with: its settings are loaded only because we are here
$me = [System.Security.Principal.WindowsIdentity]::GetCurrent().User.Value
$users = @(Get-ChildItem 'Registry::HKEY_USERS' | Where-Object { $_.PSChildName -match '^S-1-5-21-[\d-]+$' -and $_.PSChildName -ne $me })
# new accounts: the default profile, read from its file (no sign-in needed)
$reg = 'C:\Windows\System32\reg.exe'
try {
    & $reg load 'HKU\BPSVerify' 'C:\Users\Default\NTUSER.DAT' 2>$null | Out-Null
    if ($LASTEXITCODE -ne 0) { throw 'could not open the default profile' }
    $dwp = "$((Get-ItemProperty 'Registry::HKEY_USERS\BPSVerify\Control Panel\Desktop' -ErrorAction SilentlyContinue).Wallpaper)"
    Add-Check 'Black background for new accounts' (PF ($dwp -like '*\BPS\black.bmp')) "default profile wallpaper: '$dwp'"
} catch { Add-Check 'Black background for new accounts' 'not checked' "$($_.Exception.Message)" }
finally { [gc]::Collect(); Start-Sleep -Milliseconds 500; & $reg unload 'HKU\BPSVerify' 2>$null | Out-Null }
# accounts that exist but are not signed in now: read each one's file
$fsTask = [bool](Get-ScheduledTask -TaskName 'BPS-FirstSignIn' -ErrorAction SilentlyContinue)
$loaded = @(Get-ChildItem 'Registry::HKEY_USERS' | ForEach-Object PSChildName)
foreach ($p in Get-CimInstance Win32_UserProfile -ErrorAction SilentlyContinue | Where-Object { -not $_.Special -and $_.SID -ne $me -and $_.SID -notin $loaded -and (Test-Path "$($_.LocalPath)\NTUSER.DAT") }) {
    $who = Split-Path $p.LocalPath -Leaf
    try {
        & $reg load 'HKU\BPSVerifyU' "$($p.LocalPath)\NTUSER.DAT" 2>$null | Out-Null
        if ($LASTEXITCODE -ne 0) { throw 'could not open the profile' }
        $uwp = "$((Get-ItemProperty 'Registry::HKEY_USERS\BPSVerifyU\Control Panel\Desktop' -ErrorAction SilentlyContinue).Wallpaper)"
        if ($uwp -like '*\BPS\black.bmp') { Add-Check "Black background for $who (not signed in)" 'pass' '' }
        elseif ($fsTask) { Add-Check "Black background for $who (not signed in)" 'info' "not black yet ('$uwp'); the first-sign-in task sets it the next time $who signs in" }
        else { Add-Check "Black background for $who (not signed in)" 'fail' "'$uwp', and there is no first-sign-in task to set it" }
    } catch { Add-Check "Black background for $who (not signed in)" 'not checked' "$($_.Exception.Message)" }
    finally { [gc]::Collect(); Start-Sleep -Milliseconds 500; & $reg unload 'HKU\BPSVerifyU' 2>$null | Out-Null }
}
if (-not $users.Count) { Add-Check 'Black background for signed-in users' 'info' 'nobody is signed in right now' }
else {
    $bad = @()
    foreach ($u in $users) {
        $wp = "$((Get-ItemProperty "Registry::HKEY_USERS\$($u.PSChildName)\Control Panel\Desktop" -ErrorAction SilentlyContinue).Wallpaper)"
        if ($wp -notlike '*\BPS\black.bmp') { $bad += "$($u.PSChildName): '$wp'" }
    }
    Add-Check 'Black background for signed-in users' (PF (-not $bad.Count)) $(if ($bad.Count) { $bad -join '; ' } else { "$($users.Count) signed-in user(s) checked" })
}
$r
'@

$LogScript = @'
foreach ($f in 'LabSettings.log', 'WULoop.log', 'Apps.log', 'FirstSignIn.log') {
    $p = "C:\ProgramData\BPS\$f"
    [pscustomobject]@{ file = $f; lines = if (Test-Path -LiteralPath $p) { @(Get-Content -LiteralPath $p -Tail __TAIL__ | ForEach-Object { "$_" }) } else { @('(no such log yet)') } }
}
# newest installed Windows / Microsoft update: not a Defender definition or a Store app (those arrive all the time and
# would make every checkpoint look old)
try {
    $se = (New-Object -ComObject Microsoft.Update.Session).CreateUpdateSearcher()
    $n = $se.GetTotalHistoryCount()
    if ($n -gt 0) {
        $h = @($se.QueryHistory(0, [math]::Min($n, 80)) | Where-Object { $_.ResultCode -eq 2 -and $_.Operation -eq 1 -and $_.Title -notmatch 'Defender|Security Intelligence|Malicious Software|Windows Security platform' -and $_.Title -notmatch '^9[A-Z0-9]{11}-' } | Sort-Object Date -Descending | Select-Object -First 1)
        if ($h.Count) { [pscustomobject]@{ file = '__lastUpdate'; lines = @($h[0].Date.ToLocalTime().ToString('s'), "$($h[0].Title)") } }
    }
} catch { }
'@

try {
    $result = switch ($Tool) {

    'list_vms' {
        try { $script:Bulk = Get-Bulk } catch { $script:Bulk = $null }   # fall back to one lookup per VM
        $rows = @(Get-VM | Sort-Object Name | ForEach-Object { Get-VmRow $_ })
        if ($a['details']) { [ordered]@{ host = $env:COMPUTERNAME; hostNow = Get-HostNow; vms = $rows } }
        else {
            [ordered]@{
                host = $env:COMPUTERNAME
                hostNow = Get-HostNow
                vms  = @($rows | ForEach-Object {
                    [ordered]@{
                        name = $_.name; state = $_.state; protected = $_.protected; builtByKit = $_.builtByKit; ip = $_.ip
                        updateStatus = $_.updateStatus
                        cpu = $_.cpu; cpuPercentOfHost = $_.cpuPercentOfHost
                        ramAssignedGB = $_.ramAssignedGB; ramInUseGB = $_.ramInUseGB
                        diskReadMBps = $_.diskReadMBps; diskWriteMBps = $_.diskWriteMBps; diskIops = $_.diskIops
                        checkpoints = @($_.checkpoints).Count
                        newestCheckpoint = "$(@($_.checkpoints) | Select-Object -Last 1)"
                        checkpointsOlderThanLastUpdate = @($_.checkpointsOlderThanLastUpdate).Count
                    } })
                more = 'Short list. get_build_status vm=<name> gives one VM in full (every checkpoint, notes, logs); list_vms details=true gives all in full.'
            }
        }
    }

    'measure_vms' {
        $secs = [math]::Max(4, [math]::Min([int]$(if ($a['seconds']) { $a['seconds'] } else { 15 }), 60))
        $only = "$($a['vm'])"
        if ($only) { $v = Get-VmOrThrow $only; if ($v.State -ne 'Running') { throw "$only is $($v.State): there is nothing to measure." } }
        $acc = @{}; $hostCpu = @(); $n = 0
        $keys = @{}   # looked up once: it is the slow part
        $end = (Get-Date).AddSeconds($secs)
        do {
            $script:DiskCounters = $null
            $hc = Get-CimInstance -ClassName Win32_PerfFormattedData_HvStats_HyperVHypervisorLogicalProcessor -Filter "Name='_Total'" -ErrorAction SilentlyContinue
            if ($hc) { $hostCpu += [int]$hc.PercentTotalRunTime }
            foreach ($vm in @(Get-VM | Where-Object { $_.State -eq 'Running' -and (-not $only -or $_.Name -eq $only) })) {
                if (-not $acc.ContainsKey($vm.Name)) { $acc[$vm.Name] = @{ cpu = @(); ram = @(); rd = @(); wr = @(); iops = @() } }
                $m = $acc[$vm.Name]
                $m.cpu += $vm.CPUUsage
                if ($vm.MemoryDemand) { $m.ram += $vm.MemoryDemand / 1GB }
                if (-not $keys.ContainsKey($vm.Name)) { $keys[$vm.Name] = @(Get-VMHardDiskDrive -VM $vm -ErrorAction SilentlyContinue | ForEach-Object { Get-DiskKey "$($_.Path)" }) }
                $io = Get-DiskIo $vm $keys[$vm.Name]
                if ($io) { $m.rd += $io.ReadMBps; $m.wr += $io.WriteMBps; $m.iops += $io.Iops }
            }
            $n++
            Start-Sleep -Milliseconds 1000
        } while ((Get-Date) -lt $end -or $n -lt 2)
        function AvgMax($list) {
            if (-not @($list).Count) { return $null }
            $s = $list | Measure-Object -Average -Maximum
            [ordered]@{ avg = [math]::Round($s.Average, 2); peak = [math]::Round($s.Maximum, 2) }
        }
        [ordered]@{
            host = $env:COMPUTERNAME; seconds = $secs; samples = $n
            hostCpuPercent = AvgMax $hostCpu
            vms = @($acc.Keys | Sort-Object | ForEach-Object {
                $m = $acc[$_]
                [ordered]@{ name = $_; cpuPercentOfHost = AvgMax $m.cpu; ramInUseGB = AvgMax $m.ram
                            diskReadMBps = AvgMax $m.rd; diskWriteMBps = AvgMax $m.wr; diskIops = AvgMax $m.iops } })
        }
    }

    'get_storage' {
        $only = "$($a['vm'])"
        $list = if ($only) { @(Get-VmOrThrow $only) } else { @(Get-VM | Sort-Object Name) }
        $shared = @{}
        $rows = @(foreach ($vm in $list) {
            $f = Get-DiskFiles $vm
            $own = 0L; $base = 0L
            foreach ($p in $f.Files.Keys) {
                $len = [long]$f.Files[$p]
                if ($p -like "$BaseRoot\*") { $base += $len; $shared[$p] = $len } else { $own += $len }
            }
            [ordered]@{
                name = $vm.Name; drive = (@($f.Files.Keys | Where-Object { $_ -notlike "$BaseRoot\*" } | ForEach-Object { Split-Path -Qualifier $_ } | Sort-Object -Unique) -join ', ')
                ownDiskGB = [math]::Round($own / 1GB, 1); sharedBaseGB = [math]::Round($base / 1GB, 1)
                diskFiles = $f.Files.Count; checkpoints = @(Get-VMSnapshot -VM $vm -ErrorAction SilentlyContinue).Count
                problems = @($f.Problems)
            }
        })
        [ordered]@{
            host = $env:COMPUTERNAME
            drives = @(Get-CimInstance Win32_LogicalDisk -Filter 'DriveType=3' | ForEach-Object {
                [ordered]@{ drive = $_.DeviceID; sizeGB = [math]::Round($_.Size / 1GB, 0); freeGB = [math]::Round($_.FreeSpace / 1GB, 0) } })
            sharedBaseGB = [math]::Round([long](($shared.Values | Measure-Object -Sum).Sum) / 1GB, 1)
            vms = $rows
            note = 'ownDiskGB is this VM''s disk files, checkpoints included. Shared base disks are counted once in the top sharedBaseGB. Saved memory of checkpoints is not counted.'
        }
    }

    'get_build_status' {
        $vm = Get-VmOrThrow "$($a.vm)"
        $row = Get-VmRow $vm
        $tail = [int]$(if ($a.log_lines) { $a.log_lines } else { 15 }); if ($tail -lt 1) { $tail = 1 }; if ($tail -gt 200) { $tail = 200 }
        $logs = $null; $logNote = ''
        if ($vm.State -ne 'Running') { $logNote = "VM is $($vm.State): logs are inside the VM and were not read." }
        elseif (-not (Test-KitVm $vm.Name)) { $logNote = 'Not built by this kit: no saved sign-in, logs not read.' }
        else {
            try {
                $got = @((Invoke-Guest $vm.Name $LogScript.Replace('__TAIL__', "$tail") 90).Output)
                $lu = $got | Where-Object { $_.file -eq '__lastUpdate' } | Select-Object -First 1
                if ($lu) { Write-Stat "$($vm.Name).updates.json" @{ At = "$(@($lu.lines)[0])"; Title = "$(@($lu.lines)[1])"; Read = (Get-Date -Format s) }; $row = Get-VmRow $vm }
                $logs = @($got | Where-Object { $_.file -ne '__lastUpdate' } | ForEach-Object { [ordered]@{ file = $_.file; lines = @($_.lines | ForEach-Object { "$_" }) } })
            } catch { $logNote = "Logs not read: $($_.Exception.Message)" }
        }
        $phase = Read-Stat "$($vm.Name).build.json"
        $row['buildPhase'] = if ($phase) { "$($phase.Phase) (since $($phase.At))" } else { '' }
        $row['logs'] = $logs; $row['logsNote'] = $logNote
        $row
    }

    'new_vm' {
        $size = if ($a.size) { "$($a.size)" } else { 'Medium' }
        if ($size -notin 'Small', 'Medium', 'Large') { throw "size must be Small, Medium or Large (got '$size')." }
        $noApps = [bool]$a.no_apps
        $profName = if ($a.profile) { "$($a.profile)" } else { 'standard' }
        $profs = Get-Profiles
        $prof = $profs.PSObject.Properties | Where-Object Name -eq $profName | Select-Object -First 1
        if (-not $prof) { throw "No build profile named '$profName'. list_profiles shows them: $(($profs.PSObject.Properties.Name) -join ', ')." }
        $appList = @($prof.Value.apps | ForEach-Object { "$_" })
        if (-not $appList.Count) { $noApps = $true }
        if ($noApps) { $appList = @() }
        $name = "$($a.name)"
        if (-not $name) {
            # same rule as New-Win11Vm.ps1: next <NamePrefix>NN not used by a VM here or (domain) a joined AD computer
            $used = @(Get-VM | ForEach-Object Name)
            if (-not $Cfg.Workgroup) { $used += @(([adsisearcher]"(&(objectClass=computer)(name=$($Cfg.NamePrefix)*)(operatingSystem=*))").FindAll() | ForEach-Object { "$($_.Properties['name'])" }) }
            $n = 1; while ($used -contains ('{0}{1:D2}' -f $Cfg.NamePrefix, $n)) { $n++ }
            $name = '{0}{1:D2}' -f $Cfg.NamePrefix, $n
        }
        if ($name -notmatch '^[A-Za-z0-9-]{1,15}$') { throw "VM name '$name' is not valid (letters, digits, hyphen; 15 or fewer)." }
        $problems = @()
        if (Get-VM -Name $name -ErrorAction SilentlyContinue) { $problems += "A VM named $name already exists." }
        if (Test-Path -LiteralPath (Join-Path $Cfg.VmRoot $name)) { $problems += "Folder $(Join-Path $Cfg.VmRoot $name) already exists." }
        if (-not (Test-Path -LiteralPath $Cfg.IsoPath)) { $problems += "Windows ISO not found: $($Cfg.IsoPath) (set IsoPath in config.json)." }
        $bi = Get-BaseInfo
        $drive = (Split-Path -Qualifier $Cfg.DataRoot).TrimEnd(':')
        $freeGB = [math]::Round((Get-PSDrive -Name $drive -ErrorAction SilentlyContinue).Free / 1GB)
        if ($freeGB -lt 60) { $problems += "Only $freeGB GB free on ${drive}: (a build wants 60 GB or more)." }
        $eap = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
        $null = & 'C:\Windows\System32\schtasks.exe' /query /tn $TaskName 2>&1; $taskOk = ($LASTEXITCODE -eq 0)
        $ErrorActionPreference = $eap
        if (-not $taskOk) { $problems += "Scheduled task $TaskName is missing. Run Register-Win11Tasks.ps1 once, elevated." }
        $sw = Get-VMSwitch -SwitchType External -ErrorAction SilentlyContinue | Select-Object -First 1
        if (-not $sw) { $problems += 'No External Hyper-V switch exists.' }
        $spec = @{ Small = '2 vCPU / 8 GB'; Medium = '4 vCPU / 16 GB'; Large = '8 vCPU / 32 GB' }[$size]
        $plan = [ordered]@{
            name      = $name
            size      = "$size ($spec)"
            profile   = if ($noApps -and $profName -ne 'bare') { 'bare (no_apps)' } else { $profName }
            apps      = if ($noApps) { 'none: Windows only' } else { "$($appList -join ', '). $($prof.Value.about)" }
            baseDisk  = if ($bi.Name) { "$($bi.Name) (made $($bi.Made))" } else { 'none yet: the build bakes one first (slow)' }
            baseWarning = if ($bi.Name -and $bi.Behind) { "Base disk is older than the last Microsoft update day ($($bi.PatchDay)): this VM will spend up to an hour on Windows Update. Faster: prep_base first (about an hour, once), then build." } else { '' }
            folder    = (Join-Path $Cfg.VmRoot $name)
            network   = $(if ($Cfg.Workgroup) { 'workgroup' } else { "domain $($Cfg.Domain)" })
            switch    = "$($sw.Name)"
            freeSpace = "$freeGB GB on ${drive}:"
            willDo    = $(if ($Cfg.Workgroup) { '' } else { 'AD computer account (offline domain join), ' }) + 'VM created and started, Windows Update loop, checkpoint "Clean - patched". About 1-3 hours, on its own.'
            problems  = $problems
        }
        if (-not $a.confirm) { $plan['started'] = $false; $plan['next'] = 'Preview only. Call again with confirm=true and this exact name AFTER the user says yes.'; $plan }
        elseif ($problems.Count) { $plan['started'] = $false; $plan['next'] = 'Not started: fix the problems first.'; $plan }
        else {
            New-Item -ItemType Directory -Path $ReqDir -Force | Out-Null
            @{ VMName = $name; Size = $size; NoApps = $noApps; Apps = $appList; Profile = $profName; By = 'mcp'; At = (Get-Date -Format s) } | ConvertTo-Json | Set-Content -LiteralPath (Join-Path $ReqDir 'build-request.json') -Encoding UTF8
            $eap = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
            $out = & 'C:\Windows\System32\schtasks.exe' /run /tn $TaskName 2>&1; $rc = $LASTEXITCODE
            $ErrorActionPreference = $eap
            if ($rc -ne 0) { Remove-Item -LiteralPath (Join-Path $ReqDir 'build-request.json') -Force -ErrorAction SilentlyContinue; throw "Could not start ${TaskName}: $out" }
            $plan['started'] = $true; $plan['next'] = "Build started in its own window on this PC. Follow it with get_build_status vm=$name; when updateStatus says Done, run verify_vm."
            $plan
        }
    }

    'verify_vm' {
        $vm = Get-VmOrThrow "$($a.vm)"
        $std = @('SSMS22', 'PowerShell', 'Git', 'NotepadPP')
        if ($a.profile) {
            $pp = (Get-Profiles).PSObject.Properties | Where-Object Name -eq "$($a.profile)" | Select-Object -First 1
            if (-not $pp) { throw "No build profile named '$($a.profile)'." }
            $expect = @($pp.Value.apps | ForEach-Object { "$_" }); $from = "profile '$($a.profile)' (you asked)"
        } else {
            $rec = Read-Stat "$($vm.Name).profile.json"
            if ($rec) { $expect = @($rec.Apps | ForEach-Object { "$_" }); $from = "the record for this VM ($($rec.By), $($rec.At))" }
            else { $expect = $std; $from = 'the standard set (no record for this VM)' }
        }
        $expect = @($expect | Where-Object { $_ -match '^[A-Za-z0-9]+$' })
        $head = "`$ExpectDomain = `$$(-not $Cfg.Workgroup); `$ExpectApps = @($(($expect | ForEach-Object { "'$_'" }) -join ', ')); `$ExpectFrom = '$($from.Replace("'", "''"))'`n"
        $g = Invoke-Guest $vm.Name ($head + $VerifyScript) 300
        $checks = @($g.Output | ForEach-Object { [ordered]@{ check = $_.check; status = $_.status; detail = $_.detail } })
        [ordered]@{
            vm         = $vm.Name
            built      = "$($vm.Notes)".Trim()
            verdict    = if (@($checks | Where-Object { $_.status -eq 'fail' }).Count) { 'FAIL' } elseif (@($checks | Where-Object { $_.status -eq 'not checked' }).Count) { 'PASS, with lines not checked' } else { 'PASS' }
            failed     = @($checks | Where-Object { $_.status -eq 'fail' }).Count
            notChecked = @($checks | Where-Object { $_.status -eq 'not checked' } | ForEach-Object { $_.check })
            checks     = $checks
            note       = 'A VM that this version of the kit did not build can fail some lines.'
            errors     = $g.Errors
        }
    }

    'run_in_vm' {
        $vm = Get-VmOrThrow "$($a.vm)"
        $text = if ($a.script_file) { Get-Content -LiteralPath "$($a.script_file)" -Raw } else { "$($a.script)" }
        if (-not "$text".Trim()) { throw 'No script given.' }
        $timeout = [int]$(if ($a.timeout_seconds) { $a.timeout_seconds } else { 120 }); if ($timeout -lt 5) { $timeout = 5 }; if ($timeout -gt 600) { $timeout = 600 }
        $g = Invoke-Guest $vm.Name $text $timeout
        [ordered]@{ vm = $vm.Name; ranAs = "$($vm.Name)\LocalAdmin"; output = (Limit-Text (($g.Output | Out-String -Width 200).TrimEnd())); errors = $g.Errors }
    }

    'checkpoint_vm' {
        $vm = Get-VmOrThrow "$($a.vm)"
        $cp = "$($a.name)".Trim()
        if ($cp.Length -lt 1 -or $cp.Length -gt 80) { throw 'Give the checkpoint a name (80 characters or fewer).' }
        $have = @(Get-VMSnapshot -VMName $vm.Name -ErrorAction SilentlyContinue | ForEach-Object Name)
        if ($have -contains $cp) { throw "$($vm.Name) already has a checkpoint named '$cp'. Pick another name." }
        $plan = [ordered]@{ vm = $vm.Name; state = "$($vm.State)"; checkpoint = $cp; existing = $have }
        if (-not $a.confirm) { $plan['taken'] = $false; $plan['next'] = 'Preview only. Call again with confirm=true to take it.' }
        else { Checkpoint-VM -Name $vm.Name -SnapshotName $cp; $plan['taken'] = $true; $plan['next'] = 'Checkpoint taken. restore_checkpoint goes back to one (with the user''s yes); this utility never deletes one.' }
        $plan
    }

    'list_profiles' {
        $profs = Get-Profiles
        [ordered]@{ profiles = @($profs.PSObject.Properties | ForEach-Object { [ordered]@{ name = $_.Name; about = "$($_.Value.about)"; apps = @($_.Value.apps) } })
                    note = "Pass the name to new_vm as profile. Profiles live in profiles.json; an app name is a folder in $($Cfg.AppsRoot)." }
    }

    'copy_to_vm' {
        $vm = Get-VmOrThrow "$($a.vm)"
        if (-not (Test-KitVm $vm.Name)) { throw "$($vm.Name) was not built by this kit; the utility copies files only into kit-built VMs." }
        if ($vm.State -ne 'Running') { throw "$($vm.Name) is $($vm.State), not Running." }
        $src = "$($a.host_path)"; $dst = "$($a.guest_path)"
        if (-not (Test-Path -LiteralPath $src -PathType Leaf)) { throw "No such file on this PC: $src (one file per call; zip a folder first)." }
        if ($dst -notmatch '^[A-Za-z]:\\[^<>"|?*]+$') { throw "guest_path must be a full file path inside the VM, like C:\Temp\setup.exe (got '$dst')." }
        $p = @{ Name = $vm.Name; SourcePath = $src; DestinationPath = $dst; FileSource = 'Host'; CreateFullPath = $true }
        if ($a.overwrite) { $p['Force'] = $true }
        try { Copy-VMFile @p }
        catch { if ("$($_.Exception.Message)" -match 'exist') { throw "A file is already at $dst in $($vm.Name). Pass overwrite=true to replace it." } else { throw } }
        [ordered]@{ vm = $vm.Name; copied = $src; to = $dst; bytes = (Get-Item -LiteralPath $src).Length }
    }

    'copy_from_vm' {
        $vm = Get-VmOrThrow "$($a.vm)"
        $gp = "$($a.guest_path)"
        if ($gp -notmatch '^[A-Za-z]:\\[^<>"|?*]+$') { throw "guest_path must be a full file path inside the VM (got '$gp')." }
        $q = $gp.Replace("'", "''")
        $info = (Invoke-Guest $vm.Name "`$i = Get-Item -LiteralPath '$q' -ErrorAction SilentlyContinue; if (`$i -and -not `$i.PSIsContainer) { `$i.Length } else { -1 }" 60).Output | Select-Object -First 1
        if ([long]$info -lt 0) { throw "No such file in $($vm.Name): $gp (one file per call; zip a folder inside the VM first with run_in_vm)." }
        if ([long]$info -gt 1GB) { throw "That file is $([math]::Round([long]$info / 1MB)) MB; the limit is 1024 MB a file." }
        $destDir = Join-Path $ShotDir $vm.Name
        New-Item -ItemType Directory -Path $destDir -Force | Out-Null
        $dest = Join-Path $destDir (Split-Path $gp -Leaf)
        $sess = New-PSSession -VMName $vm.Name -Credential (Get-GuestCred $vm.Name)
        try { Copy-Item -FromSession $sess -LiteralPath $gp -Destination $dest -Force } finally { Remove-PSSession $sess }
        [ordered]@{ vm = $vm.Name; copied = $gp; to = $dest; bytes = (Get-Item -LiteralPath $dest).Length; note = 'Files from a VM always land in this temp folder; move the file if it should be kept.' }
    }

    'start_vm' {
        $vm = Get-VmOrThrow "$($a.vm)"
        if ($vm.State -eq 'Running') { [ordered]@{ vm = $vm.Name; state = 'Running'; started = $false; next = 'Already running.' } }
        else {
            $was = "$($vm.State)"
            Start-VM -Name $vm.Name
            [ordered]@{ vm = $vm.Name; was = $was; state = "$((Get-VM -Name $vm.Name).State)"; started = $true; next = 'Windows needs a minute or two before run_in_vm answers.' }
        }
    }

    'stop_vm' {
        $vm = Get-VmOrThrow "$($a.vm)"
        $plan = [ordered]@{ vm = $vm.Name; state = "$($vm.State)"; protected = (Get-Protect $vm); updateStatus = (Get-UpdateStatus $vm).Text
                            willDo = 'Orderly Windows shutdown (never a hard turn-off). Unsaved work in a signed-in session can be lost. Other sessions may be using this VM.' }
        if ($vm.State -ne 'Running') { $plan['stopped'] = $false; $plan['next'] = "Not running ($($vm.State)); nothing to do." }
        elseif ($plan.updateStatus -match 'Installing|Downloading|Rebooting|Searching|Final reboot') { $plan['stopped'] = $false; $plan['next'] = 'Refused: this VM is in the middle of its update loop. Wait for it to finish.' }
        elseif (-not $a.confirm) { $plan['stopped'] = $false; $plan['next'] = 'Preview only. Call again with confirm=true after the user says yes.' }
        else { Stop-VM -Name $vm.Name -Force; $plan['stopped'] = $true; $plan['state'] = "$((Get-VM -Name $vm.Name).State)"; $plan['next'] = 'Shut down. start_vm brings it back.' }
        $plan
    }

    'restore_checkpoint' {
        $vm = Get-VmOrThrow "$($a.vm)"
        if (-not (Test-KitVm $vm.Name)) { throw "$($vm.Name) was not built by this kit; the utility restores only kit-built VMs." }
        $cp = "$($a.name)".Trim()
        $snaps = @(Get-VMSnapshot -VMName $vm.Name -ErrorAction SilentlyContinue | Sort-Object CreationTime)
        $hit = @($snaps | Where-Object Name -eq $cp)
        if ($hit.Count -ne 1) { throw "$($vm.Name) has $($hit.Count) checkpoints named '$cp'. It has: $(($snaps | ForEach-Object Name) -join '; ')." }
        $prot = Get-Protect $vm; $upd = (Get-UpdateStatus $vm).Text
        $safety = 'Before restore {0}' -f (Get-Date -Format 'yyyy-MM-dd HH.mm.ss')
        $plan = [ordered]@{
            vm = $vm.Name; state = "$($vm.State)"; protected = $prot; updateStatus = $upd
            checkpoint = $cp; checkpointTaken = $hit[0].CreationTime.ToString('yyyy-MM-dd HH:mm')
            newerCheckpoints = @($snaps | Where-Object { $_.CreationTime -gt $hit[0].CreationTime } | ForEach-Object Name)
            willDo = "Take checkpoint '$safety' first, then put the VM back to '$cp'. Everything done in the VM since $($hit[0].CreationTime.ToString('yyyy-MM-dd HH:mm')) leaves the running VM (it stays in '$safety'). Other sessions may be using this VM."
        }
        if ($prot) { $plan['restored'] = $false; $plan['next'] = 'Refused: this VM carries a protect mark. Only the user can lift it (protect_vm remove=true after they say so).' }
        elseif ($upd -match 'Installing|Downloading|Rebooting|Searching|Final reboot') { $plan['restored'] = $false; $plan['next'] = 'Refused: this VM is in the middle of its update loop.' }
        elseif (-not $a.confirm) { $plan['restored'] = $false; $plan['next'] = 'Preview only. Call again with confirm=true after the user says yes to this VM and this checkpoint.' }
        else {
            Checkpoint-VM -Name $vm.Name -SnapshotName $safety
            Restore-VMSnapshot -VMName $vm.Name -Name $cp -Confirm:$false
            $plan['restored'] = $true; $plan['safetyCheckpoint'] = $safety; $plan['state'] = "$((Get-VM -Name $vm.Name).State)"
            $plan['next'] = "Restored. To undo, restore '$safety'. start_vm if the VM is now off."
        }
        $plan
    }

    'send_keys' {
        $vm = Get-VmOrThrow "$($a.vm)"
        $kb = Get-ConsoleDevice $vm 'Msvm_Keyboard'
        $text = "$($a.text)"; $keys = @($a.keys | Where-Object { "$_".Trim() })
        if (-not $text -and -not $keys.Count) { throw 'Give text, keys, or both.' }
        if ($text.Length -gt 500) { throw 'text is limited to 500 characters a call.' }
        if ($text -match '[^\x20-\x7E]') { throw 'text takes plain printable characters only; send Enter, Tab and the like in keys.' }
        $sent = @()
        if ($text) { Invoke-Dev $kb 'TypeText' @{ asciiText = $text }; $sent += "text ($($text.Length) characters)"; Start-Sleep -Milliseconds 300 }
        foreach ($k in $keys) {
            $k = "$k".Trim()
            if ($k -match '^ctrl\+?alt\+?del(ete)?$') { Invoke-Dev $kb 'TypeCtrlAltDel' $null }
            else {
                $parts = @($k -split '\+' | ForEach-Object { Get-KeyCode $_ })
                if ($parts.Count -eq 1) { Invoke-Dev $kb 'TypeKey' @{ keyCode = $parts[0] } }
                else {
                    $held = @()
                    try {
                        foreach ($m in $parts[0..($parts.Count - 2)]) { Invoke-Dev $kb 'PressKey' @{ keyCode = $m }; $held += $m }
                        Invoke-Dev $kb 'TypeKey' @{ keyCode = $parts[-1] }
                    } finally { [array]::Reverse($held); foreach ($m in $held) { Invoke-CimMethod -InputObject $kb -MethodName ReleaseKey -Arguments @{ keyCode = $m } | Out-Null } }
                }
            }
            $sent += $k; Start-Sleep -Milliseconds 250
        }
        [ordered]@{ vm = $vm.Name; sent = $sent; next = 'Take a screenshot_vm to see what the keys did.' }
    }

    'click_vm' {
        $vm = Get-VmOrThrow "$($a.vm)"
        $mouse = Get-ConsoleDevice $vm 'Msvm_SyntheticMouse'
        $x = [int]$a.x; $y = [int]$a.y
        if ($x -lt 0 -or $x -ge 1280 -or $y -lt 0 -or $y -ge 720) { throw 'x and y are positions in the 1280x720 screenshot_vm picture (x 0-1279, y 0-719).' }
        $cs = Get-CimInstance -Namespace root\virtualization\v2 -ClassName Msvm_ComputerSystem -Filter "ElementName='$($vm.Name)'"
        $head = Get-CimInstance -Namespace root\virtualization\v2 -ClassName Msvm_VideoHead -Filter "SystemName='$($cs.Name)'" | Select-Object -First 1
        $sw = [int]$head.CurrentHorizontalResolution; $sh = [int]$head.CurrentVerticalResolution
        if ($sw -lt 1 -or $sh -lt 1) { throw 'Could not read the screen size of the VM.' }
        $gx = [int][math]::Round($x * $sw / 1280); $gy = [int][math]::Round($y * $sh / 720)
        Invoke-Dev $mouse 'SetAbsolutePosition' @{ horizontalPosition = [int32]$gx; verticalPosition = [int32]$gy }
        $button = if ($a.button) { "$($a.button)".ToLower() } else { 'left' }
        $did = 'moved only'
        if ($button -ne 'none') {
            $idx = switch ($button) { 'left' { 1 } 'right' { 2 } default { throw "button is left, right or none (got '$button')." } }
            Start-Sleep -Milliseconds 150
            Invoke-Dev $mouse 'ClickButton' @{ buttonIndex = [uint32]$idx }
            if ($a.double) { Start-Sleep -Milliseconds 120; Invoke-Dev $mouse 'ClickButton' @{ buttonIndex = [uint32]$idx } }
            $did = if ($a.double) { "$button double-click" } else { "$button click" }
        }
        [ordered]@{ vm = $vm.Name; action = $did; at = "$x,$y in the picture"; guestScreen = "${sw}x${sh}"; guestPoint = "$gx,$gy"; next = 'Take a screenshot_vm to see what it did.' }
    }

    'update_vm' {
        $vm = Get-VmOrThrow "$($a.vm)"
        if (-not (Test-KitVm $vm.Name)) { throw "$($vm.Name) was not built by this kit; the utility updates only kit-built VMs." }
        if ($vm.State -ne 'Running') { throw "$($vm.Name) is $($vm.State), not Running. start_vm first." }
        $upd = (Get-UpdateStatus $vm).Text
        $plan = [ordered]@{ vm = $vm.Name; protected = (Get-Protect $vm); updateStatus = $upd
                            willDo = 'Puts the kit''s current update loop in the VM and starts it: Windows + Microsoft updates, as many rounds and REBOOTS as it takes (often 30-90 minutes), then "Done - fully patched". Apps are not reinstalled. Anyone working in the VM is interrupted by the reboots.' }
        if ($upd -match 'Installing|Downloading|Rebooting|Searching|Final reboot|Queued') { $plan['started'] = $false; $plan['next'] = 'The update loop is already running. Follow it with wait_for_build.' }
        elseif (-not $a.confirm) {
            $n = (Invoke-Guest $vm.Name "`$s = (New-Object -ComObject Microsoft.Update.Session).CreateUpdateSearcher(); try { `$s.Search(`"IsInstalled=0 and IsHidden=0 and Type='Software'`").Updates.Count } catch { 'search failed: ' + `$_.Exception.Message }" 240).Output | Select-Object -First 1
            $plan['pendingNow'] = "$n"; $plan['started'] = $false; $plan['next'] = 'Preview only. Call again with confirm=true after the user says yes (the VM will reboot).'
        }
        else {
            $sess = New-PSSession -VMName $vm.Name -Credential (Get-GuestCred $vm.Name)
            try {
                Invoke-Command -Session $sess -ScriptBlock { New-Item -ItemType Directory -Path 'C:\Windows\Setup\Scripts' -Force | Out-Null }
                Copy-Item -ToSession $sess -LiteralPath (Join-Path $Kit 'guest\Invoke-WULoop.ps1') -Destination 'C:\Windows\Setup\Scripts\Invoke-WULoop.ps1' -Force
                Invoke-Command -Session $sess -ScriptBlock {
                    $k = 'HKLM:\SOFTWARE\BPS\WULoop'
                    if (-not (Test-Path $k)) { New-Item -Path $k -Force | Out-Null }
                    Set-ItemProperty -Path $k -Name Round -Value 0
                    Set-ItemProperty -Path $k -Name FinalRebootDone -Value 0
                    Set-ItemProperty -Path $k -Name AppsDone -Value 1          # an update run never reinstalls the apps
                    & 'C:\Windows\System32\WindowsPowerShell\v1.0\powershell.exe' -NoProfile -ExecutionPolicy Bypass -File 'C:\Windows\Setup\Scripts\Invoke-WULoop.ps1' -Register | Out-Null
                    Start-ScheduledTask -TaskName 'BPS-WindowsUpdateLoop'
                }
            } finally { Remove-PSSession $sess }
            $plan['started'] = $true; $plan['next'] = 'Started. Follow it with wait_for_build; then verify_vm and a new checkpoint.'
        }
        $plan
    }

    'apply_profile' {
        $vm = Get-VmOrThrow "$($a.vm)"
        if (-not (Test-KitVm $vm.Name)) { throw "$($vm.Name) was not built by this kit; the utility installs apps only in kit-built VMs." }
        if ($vm.State -ne 'Running') { throw "$($vm.Name) is $($vm.State), not Running. start_vm first." }
        $profName = if ($a.profile) { "$($a.profile)" } else { 'standard' }
        $profs = Get-Profiles
        $prof = $profs.PSObject.Properties | Where-Object Name -eq $profName | Select-Object -First 1
        if (-not $prof) { throw "No build profile named '$profName'. list_profiles shows them: $(($profs.PSObject.Properties.Name) -join ', ')." }
        $want = @($prof.Value.apps | ForEach-Object { "$_" })
        $upd = (Get-UpdateStatus $vm).Text
        $probe = Invoke-Guest $vm.Name @'
$h = [ordered]@{
  PowerShell = Test-Path 'C:\Program Files\PowerShell\7\pwsh.exe'
  Git        = Test-Path 'C:\Program Files\Git\cmd\git.exe'
  NotepadPP  = Test-Path 'C:\Program Files\Notepad++\notepad++.exe'
  SSMS22     = Test-Path 'C:\Program Files\Microsoft SQL Server Management Studio 22\Release\Common7\IDE\SSMS.exe'
  Claude     = Test-Path 'C:\ProgramData\BPS\Apps\Claude'
  ClaudeCode = Test-Path 'C:\ProgramData\BPS\Apps\ClaudeCode'
  Busy       = [bool](Get-ScheduledTask -TaskName 'BPS-ApplyProfile' -ErrorAction SilentlyContinue | Where-Object State -eq 'Running')
}
$h | ConvertTo-Json -Compress
'@ 120
        $have = ("$($probe.Output | Select-Object -Last 1)") | ConvertFrom-Json
        $todo = @($want | Where-Object { -not $have.$_ })
        $missingMedia = @($todo | Where-Object { -not (Get-ChildItem -LiteralPath (Join-Path $Cfg.AppsRoot $_) -File -ErrorAction SilentlyContinue) })
        $mb = 0; foreach ($t in $todo) { $mb += [math]::Round((Get-ChildItem -LiteralPath (Join-Path $Cfg.AppsRoot $t) -File -Recurse -ErrorAction SilentlyContinue | Measure-Object Length -Sum).Sum / 1MB) }
        $plan = [ordered]@{
            vm = $vm.Name; profile = $profName; protected = (Get-Protect $vm); updateStatus = $upd
            alreadyThere = @($want | Where-Object { $have.$_ })
            willInstall = $todo; copySizeMB = $mb
            willDo = 'Copies the missing installers and the kit''s current app and first-sign-in scripts into the VM, then installs in the background as SYSTEM, the same way a build does. Apps already there are left alone; nothing else is uninstalled. No reboot is done for you.'
        }
        $nothing = (-not $todo.Count)
        if ($missingMedia.Count) { $plan['started'] = $false; $plan['next'] = "Refused: no installer in $($Cfg.AppsRoot) for: $($missingMedia -join ', ')." }
        elseif ($have.Busy) { $plan['started'] = $false; $plan['next'] = 'A profile is being applied in this VM right now. get_build_status shows appsStatus and Apps.log.' }
        elseif ($upd -match 'Installing|Downloading|Rebooting|Searching|Final reboot|Queued') { $plan['started'] = $false; $plan['next'] = 'Refused: this VM is in the middle of its update loop.' }
        elseif ($nothing) { $plan['started'] = $false; $plan['next'] = 'Nothing to do: the VM already has everything in this profile.' }
        elseif (-not $a.confirm) { $plan['started'] = $false; $plan['next'] = 'Preview only. Call again with confirm=true after the user says yes.' }
        else {
            $wrapper = @'
$ErrorActionPreference = 'Continue'
$log = 'C:\ProgramData\BPS\Apps.log'
function L([string]$m) { "$(Get-Date -Format s)  $m" | Add-Content -Path $log }
function K([string]$v) { try { Set-ItemProperty -Path 'HKLM:\SOFTWARE\Microsoft\Virtual Machine\Guest' -Name AppsStatus -Value $v } catch { } }
K 'Applying profile __PROFILE__'
L 'apply_profile: profile __PROFILE__ starting.'
try { $null = & 'C:\Windows\Setup\Scripts\Install-Apps.ps1'; K 'Profile __PROFILE__ applied (restart the VM to finish)'; L 'apply_profile: done.' }
catch { K "Profile __PROFILE__ failed: $($_.Exception.Message)"; L "apply_profile failed: $($_.Exception.Message)" }
Unregister-ScheduledTask -TaskName 'BPS-ApplyProfile' -Confirm:$false -ErrorAction SilentlyContinue
'@
            $wrapper = $wrapper.Replace('__PROFILE__', $profName)
            $tmp = Join-Path $ShotDir "Apply-Profile-$($vm.Name).ps1"
            New-Item -ItemType Directory -Path $ShotDir -Force | Out-Null
            [System.IO.File]::WriteAllText($tmp, $wrapper)
            $sess = New-PSSession -VMName $vm.Name -Credential (Get-GuestCred $vm.Name)
            try {
                Invoke-Command -Session $sess -ScriptBlock { New-Item -ItemType Directory -Path 'C:\Windows\Setup\Scripts', 'C:\ProgramData\BPS\Apps' -Force | Out-Null }
                foreach ($f in 'Install-Apps.ps1', 'First-SignIn.ps1', 'Report-FirstSignIn.ps1') {
                    Copy-Item -ToSession $sess -LiteralPath (Join-Path $Kit "guest\$f") -Destination "C:\Windows\Setup\Scripts\$f" -Force
                }
                Copy-Item -ToSession $sess -LiteralPath $tmp -Destination 'C:\ProgramData\BPS\Apply-Profile.ps1' -Force
                foreach ($t in $todo) {
                    Invoke-Command -Session $sess -ScriptBlock { param($n) Remove-Item -LiteralPath "C:\ProgramData\BPS\Apps\$n" -Recurse -Force -ErrorAction SilentlyContinue } -ArgumentList $t
                    Copy-Item -ToSession $sess -Path (Join-Path $Cfg.AppsRoot $t) -Destination 'C:\ProgramData\BPS\Apps' -Recurse -Force
                }
                Invoke-Command -Session $sess -ScriptBlock {
                    $act = New-ScheduledTaskAction -Execute 'C:\Windows\System32\WindowsPowerShell\v1.0\powershell.exe' -Argument '-NoProfile -ExecutionPolicy Bypass -File "C:\ProgramData\BPS\Apply-Profile.ps1"'
                    $pr  = New-ScheduledTaskPrincipal -UserId 'SYSTEM' -RunLevel Highest -LogonType ServiceAccount
                    $set = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -ExecutionTimeLimit (New-TimeSpan -Hours 3)
                    Register-ScheduledTask -TaskName 'BPS-ApplyProfile' -Action $act -Principal $pr -Settings $set -Force | Out-Null
                    Start-ScheduledTask -TaskName 'BPS-ApplyProfile'
                }
            } finally { Remove-PSSession $sess; Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue }
            $rec = Read-Stat "$($vm.Name).profile.json"
            $all = @(@($want) + @(if ($rec) { $rec.Apps }) | ForEach-Object { "$_" } | Where-Object { $_ } | Sort-Object -Unique)
            Write-Stat "$($vm.Name).profile.json" @{ VM = $vm.Name; Apps = $all; By = "apply_profile $profName"; At = (Get-Date -Format s) }
            $plan['started'] = $true
            $plan['next'] = 'Started in the background. get_build_status shows appsStatus ("Applying..." then "Profile ... applied") and Apps.log. When applied: restart the VM (stop_vm, start_vm), then verify_vm.'
        }
        $plan
    }

    'wait_for_vm' {
        $vm = Get-VmOrThrow "$($a.vm)"
        if (-not (Test-KitVm $vm.Name)) { throw "$($vm.Name) was not built by this kit, so the utility cannot sign in to it." }
        $timeout = [int]$(if ($a.timeout_seconds) { $a.timeout_seconds } else { 180 }); if ($timeout -lt 10) { $timeout = 10 }; if ($timeout -gt 540) { $timeout = 540 }
        $t0 = Get-Date; $ready = $false; $why = ''
        while (((Get-Date) - $t0).TotalSeconds -lt $timeout) {
            $state = "$((Get-VM -Name $vm.Name).State)"
            if ($state -ne 'Running') { $why = "VM is $state" }
            else {
                try { $r = Invoke-Guest $vm.Name '$env:COMPUTERNAME' 25; if ("$($r.Output)" -match [regex]::Escape($vm.Name)) { $ready = $true; break }; $why = 'Windows answered with something unexpected' }
                catch { $why = "$($_.Exception.Message)" -replace '\s+', ' ' }
            }
            [System.Threading.Thread]::Sleep(8000)
        }
        [ordered]@{ vm = $vm.Name; ready = $ready; seconds = [int]((Get-Date) - $t0).TotalSeconds
                    next = if ($ready) { 'Windows answers: run_in_vm, copy and verify will work.' } else { "Not ready after $timeout seconds ($(Limit-Text $why)). Is it Off (start_vm) or rebooting (call again)?" } }
    }

    'check_kit' {
        $r = New-Object System.Collections.ArrayList
        function Add-Check([string]$name, [string]$status, [string]$detail) { [void]$r.Add([pscustomobject]@{ check = $name; status = $status; detail = $detail }) }
        function PF($ok) { if ($ok) { 'pass' } else { 'fail' } }
        $bi = Get-BaseInfo
        Add-Check 'Base disk' $(if (-not $bi.Name) { 'fail' } elseif ($bi.Behind) { 'warn' } else { 'pass' }) $(if ($bi.Name) { "$($bi.Name), made $($bi.Made); last Microsoft update day $($bi.PatchDay)" + $(if ($bi.Behind) { ' -> behind: prep_base' }) } else { "none in $BaseRoot" })
        Add-Check 'No half-built base disk' $(if ($bi.Building) { 'warn' } else { 'pass' }) $(if ($bi.Building) { 'a *.building.vhdx is there: a base refresh is running, or one died' } else { '' })
        $eap = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
        foreach ($t in '\HyperVKit\New Win11 VM', '\HyperVKit\Prep Win11 Base') {
            $null = & 'C:\Windows\System32\schtasks.exe' /query /tn $t 2>&1
            Add-Check "Scheduled task $t" (PF ($LASTEXITCODE -eq 0)) $(if ($LASTEXITCODE -ne 0) { 'missing: run Register-Win11Tasks.ps1 once, elevated' } else { '' })
        }
        $ErrorActionPreference = $eap
        $drive = (Split-Path -Qualifier $Cfg.DataRoot).TrimEnd(':')
        $free = [math]::Round((Get-PSDrive -Name $drive -ErrorAction SilentlyContinue).Free / 1GB)
        Add-Check 'Windows ISO' (PF (Test-Path -LiteralPath $Cfg.IsoPath)) $Cfg.IsoPath
        Add-Check "Free space on ${drive}:" $(if ($free -lt 100) { 'fail' } elseif ($free -lt 300) { 'warn' } else { 'pass' }) "$free GB"
        try {
            $profs = Get-Profiles
            $names = @($profs.PSObject.Properties | ForEach-Object { $_.Value.apps } | ForEach-Object { "$_" } | Sort-Object -Unique)
            foreach ($n in $names) {
                $d = Join-Path $Cfg.AppsRoot $n
                $files = @(Get-ChildItem -LiteralPath $d -File -Recurse -ErrorAction SilentlyContinue)
                if (-not $files.Count) { Add-Check "App cache: $n" 'info' "not downloaded yet: the first build that needs it gets it" }
                else { $new = ($files | Sort-Object LastWriteTime -Descending | Select-Object -First 1).LastWriteTime
                       Add-Check "App cache: $n" $(if ($new -lt (Get-Date).AddDays(-60)) { 'warn' } else { 'pass' }) "newest file $($new.ToString('yyyy-MM-dd')), $([math]::Round(($files | Measure-Object Length -Sum).Sum / 1MB)) MB" }
            }
        } catch { Add-Check 'profiles.json' 'fail' "$($_.Exception.Message)" }
        # a past bug: a control character inside a script (a backspace where \b was meant) broke the black background
        $bad = @(); $parse = @()
        foreach ($f in Get-ChildItem -LiteralPath $Kit -Recurse -File | Where-Object { $_.Extension -in '.ps1', '.cmd', '.xml', '.json', '.py' -and $_.FullName -notmatch '\\(secrets|status|requests|\.git)\\' }) {
            $text = [System.IO.File]::ReadAllText($f.FullName)
            if ($text -match '[\x00-\x08\x0B\x0C\x0E-\x1F]') { $bad += $f.Name }
            if ($f.Extension -eq '.ps1') { $errs = $null; [void][System.Management.Automation.Language.Parser]::ParseFile($f.FullName, [ref]$null, [ref]$errs); if ($errs.Count) { $parse += "$($f.Name) line $($errs[0].Extent.StartLineNumber)" } }
        }
        Add-Check 'No hidden control characters in kit files' (PF (-not $bad.Count)) ($bad -join ', ')
        Add-Check 'Every kit script parses' (PF (-not $parse.Count)) ($parse -join ', ')
        $req = Join-Path $Kit 'requests\build-request.json'
        Add-Check 'No leftover build request' $(if (Test-Path -LiteralPath $req) { 'warn' } else { 'pass' }) $(if (Test-Path -LiteralPath $req) { "left from $((Get-Item -LiteralPath $req).LastWriteTime.ToString('yyyy-MM-dd HH:mm')); ignored once it is 5 minutes old" } else { '' })
        $vmNames = @(Get-VM | ForEach-Object Name)
        $orphans = @(Get-ChildItem -LiteralPath $Secrets -Filter '*-LocalAdmin.xml' -ErrorAction SilentlyContinue | ForEach-Object { $_.Name -replace '-LocalAdmin\.xml$', '' } | Where-Object { $_ -notin $vmNames })
        Add-Check 'Saved sign-ins match VMs' $(if ($orphans.Count) { 'info' } else { 'pass' }) $(if ($orphans.Count) { "saved sign-in but no VM: $($orphans -join ', ')" } else { '' })
        $fail = @($r | Where-Object status -eq 'fail').Count; $warn = @($r | Where-Object status -eq 'warn').Count
        [ordered]@{ verdict = if ($fail) { 'FAIL' } elseif ($warn) { 'WARN' } else { 'PASS' }; failed = $fail; warnings = $warn; checks = @($r)
                    note = 'Checks the kit on this PC, not any VM. It builds nothing and changes nothing.' }
    }

    'wait_for_build' {
        $vmName = "$($a.vm)"
        if ($vmName -notmatch '^[A-Za-z0-9-]{1,15}$') { throw "VM name '$vmName' is not valid." }
        $timeout = [int]$(if ($a.timeout_seconds) { $a.timeout_seconds } else { 300 }); if ($timeout -lt 10) { $timeout = 10 }; if ($timeout -gt 540) { $timeout = 540 }
        $deadline = (Get-Date).AddSeconds($timeout); $seen = New-Object System.Collections.ArrayList; $last = ''; $finished = $false; $outcome = ''
        while ($true) {
            $vm = Get-VM -Name $vmName -ErrorAction SilentlyContinue
            $phase = Read-Stat "$vmName.build.json"
            $ptext = if ($phase) { "$($phase.Phase)" } else { '' }
            $utext = ''; $state = 'not created yet'
            if ($vm) { $us = Get-UpdateStatus $vm; $utext = $us.Live; $state = "$($vm.State)" }
            $line = "vm=$state | build phase=$ptext | updates=$utext"
            if ($line -ne $last) { [void]$seen.Add("$(Get-Date -Format HH:mm:ss)  $line"); $last = $line }
            if ($ptext -like 'FAILED*') { $finished = $true; $outcome = $ptext }
            elseif ($utext -like 'Done*') { $finished = $true; $outcome = 'Updates done. Next: verify_vm.' }
            elseif ($utext -like 'Stopped*') { $finished = $true; $outcome = "Update loop gave up: $utext" }
            if ($finished -or (Get-Date) -ge $deadline) { break }
            [System.Threading.Thread]::Sleep(15000)
        }
        [ordered]@{
            vm = $vmName; finished = $finished
            outcome = if ($finished) { $outcome } else { "Still building after $timeout seconds. Call wait_for_build again; do not write your own polling loop." }
            seen = @($seen)
            note = if (-not (Read-Stat "$vmName.build.json")) { 'No build-phase file for this VM (not built by this kit): only the VM state and update status are shown.' } else { '' }
        }
    }

    'prep_base' {
        $bi = Get-BaseInfo
        $eap = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
        $null = & 'C:\Windows\System32\schtasks.exe' /query /tn '\HyperVKit\Prep Win11 Base' 2>&1; $taskOk = ($LASTEXITCODE -eq 0)
        $ErrorActionPreference = $eap
        # the task's own "Running" state means nothing (its window stays open afterwards); a half-built disk does
        $running = $bi.Building
        $plan = [ordered]@{
            newestBase = if ($bi.Name) { "$($bi.Name) (made $($bi.Made))" } else { 'none' }
            lastMicrosoftUpdateDay = $bi.PatchDay
            behind = $bi.Behind
            alreadyRunning = $running
            willDo = "Looks up the newest Windows + .NET updates; only if they are newer, downloads them to $($Cfg.UpdatesRoot) and bakes a new base disk in $BaseRoot (30-60 min, its own window). Touches no VM."
        }
        if (-not $taskOk) { $plan['started'] = $false; $plan['next'] = 'Task \HyperVKit\Prep Win11 Base is missing. Run Register-Win11Tasks.ps1 once, elevated.' }
        elseif (-not $a.confirm) { $plan['started'] = $false; $plan['next'] = if ($bi.Behind) { 'Preview only. The base is behind: call again with confirm=true to refresh it.' } else { 'Preview only. The base is already newer than the last update day; a refresh would most likely do nothing.' } }
        elseif ($running) { $plan['started'] = $false; $plan['next'] = 'A base refresh is already running. Check again later with prep_base (preview).' }
        else {
            $eap = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
            $out = & 'C:\Windows\System32\schtasks.exe' /run /tn '\HyperVKit\Prep Win11 Base' 2>&1; $rc = $LASTEXITCODE
            $ErrorActionPreference = $eap
            if ($rc -ne 0) { throw "Could not start the base refresh: $out" }
            $plan['started'] = $true; $plan['next'] = 'Started. Call prep_base (preview) later: when newestBase shows a new date it is done.'
        }
        $plan
    }

    'protect_vm' {
        $vm = Get-VmOrThrow "$($a.vm)"
        $off = [bool]$a['remove']   # index, not .remove: that is the hashtable's own method
        $now = Get-Protect $vm
        $notes = (("$($vm.Notes)" -split "`r?`n") | Where-Object { $_ -notmatch '^PROTECTED until ' }) -join "`r`n"
        if ($off) {
            $plan = [ordered]@{ vm = $vm.Name; current = $now; change = 'remove the protect mark' }
            if (-not $now -and "$($vm.Notes)" -notmatch '(?m)^PROTECTED until ') { $plan['done'] = $false; $plan['next'] = 'This VM has no protect mark.' }
            elseif (-not $a.confirm) { $plan['done'] = $false; $plan['next'] = 'Preview only. Remove a mark only when the user says so; then call again with confirm=true.' }
            else { Set-VM -Name $vm.Name -Notes $notes.Trim(); $plan['done'] = $true; $plan['next'] = 'Protect mark removed.' }
        } else {
            $reason = ("$($a.reason)" -replace '[\r\n]+', ' ').Trim()
            if ($reason.Length -lt 3 -or $reason.Length -gt 200) { throw 'Give a reason (3 to 200 characters), for example who said so and why.' }
            $days = [int]$(if ($a.days) { $a.days } else { 7 }); if ($days -lt 1) { $days = 1 }; if ($days -gt 90) { $days = 90 }
            $line = "PROTECTED until $((Get-Date).AddDays($days).ToString('yyyy-MM-dd')): $reason (set $(Get-Date -Format 'yyyy-MM-dd HH:mm'))"
            $plan = [ordered]@{ vm = $vm.Name; current = $now; change = $line }
            if (-not $a.confirm) { $plan['done'] = $false; $plan['next'] = 'Preview only. Call again with confirm=true to write it into the VM notes.' }
            else { Set-VM -Name $vm.Name -Notes (($notes.Trim() + "`r`n" + $line).Trim()); $plan['done'] = $true; $plan['next'] = 'Marked. list_vms shows it to every session. It is a warning, not a lock: Hyper-V itself still allows a restore.' }
        }
        $plan
    }

    'get_vm_events' {
        $vm = Get-VmOrThrow "$($a.vm)"
        $hours = [int]$(if ($a.hours) { $a.hours } else { 24 }); if ($hours -lt 1) { $hours = 1 }; if ($hours -gt 720) { $hours = 720 }
        $noise = 3086, 3054, 18609, 12597, 12598, 12582, 12584, 18303, 18304, 36000, 4092   # performance summaries, NUMA, properties, network plumbing, early-boot integration chatter
        $ev = @(Get-WinEvent -FilterHashtable @{ LogName = 'Microsoft-Windows-Hyper-V-Worker-Admin', 'Microsoft-Windows-Hyper-V-VMMS-Admin'; StartTime = (Get-Date).AddHours(-$hours) } -ErrorAction SilentlyContinue |
                Where-Object { $_.Id -notin $noise -and ($_.Message -like "*'$($vm.Name)'*" -or $_.Message -like "*$($vm.VMId)*") } | Sort-Object TimeCreated)
        $max = 80; $cut = $ev.Count -gt $max; if ($cut) { $ev = $ev | Select-Object -Last $max }
        [ordered]@{
            vm = $vm.Name; hours = $hours; count = @($ev).Count
            events = @($ev | ForEach-Object {
                $m = ("$($_.Message)" -replace '\s+', ' ' -replace '\(Virtual machine ID [0-9A-Fa-f-]+\)', '').Trim()
                '{0}  {1}  {2}  {3}' -f $_.TimeCreated.ToString('MM-dd HH:mm:ss'), $_.Id, ($_.LogName -replace 'Microsoft-Windows-Hyper-V-|-Admin', ''), $m.Substring(0, [math]::Min(260, $m.Length))
            })
            note = $(if ($cut) { "Only the newest $max are shown. " } else { '' }) + 'Hyper-V records WHAT happened to the VM (started, shut down by the guest, turned off, saved, checkpoint applied), not always which person or session asked for it.'
        }
    }

    'screenshot_vm' {
        $vm = Get-VmOrThrow "$($a.vm)"
        if ($vm.State -ne 'Running') { throw "$($vm.Name) is $($vm.State): there is no screen to show." }
        $w = 1280; $h = 720
        $cs = Get-CimInstance -Namespace root\virtualization\v2 -ClassName Msvm_ComputerSystem -Filter "ElementName='$($vm.Name)'"
        $vssd = Get-CimAssociatedInstance -InputObject $cs -ResultClassName Msvm_VirtualSystemSettingData | Where-Object VirtualSystemType -eq 'Microsoft:Hyper-V:System:Realized' | Select-Object -First 1
        $svc = Get-CimInstance -Namespace root\virtualization\v2 -ClassName Msvm_VirtualSystemManagementService
        $r = Invoke-CimMethod -InputObject $svc -MethodName GetVirtualSystemThumbnailImage -Arguments @{ TargetSystem = $vssd; WidthPixels = [uint16]$w; HeightPixels = [uint16]$h }
        if ($r.ReturnValue -ne 0 -or -not $r.ImageData -or $r.ImageData.Length -lt ($w * $h * 2)) { throw "Hyper-V gave no picture (code $($r.ReturnValue))." }
        Add-Type -AssemblyName System.Drawing
        New-Item -ItemType Directory -Path $ShotDir -Force | Out-Null
        $png = Join-Path $ShotDir ("{0}-{1}.png" -f $vm.Name, (Get-Date -Format 'yyyyMMdd-HHmmss'))
        $bmp = New-Object System.Drawing.Bitmap($w, $h, [System.Drawing.Imaging.PixelFormat]::Format16bppRgb565)
        $data = $bmp.LockBits((New-Object System.Drawing.Rectangle(0, 0, $w, $h)), [System.Drawing.Imaging.ImageLockMode]::WriteOnly, [System.Drawing.Imaging.PixelFormat]::Format16bppRgb565)
        try { for ($y = 0; $y -lt $h; $y++) { [System.Runtime.InteropServices.Marshal]::Copy($r.ImageData, $y * $w * 2, [IntPtr]::Add($data.Scan0, $y * $data.Stride), $w * 2) } }
        finally { $bmp.UnlockBits($data) }
        $bmp.Save($png, [System.Drawing.Imaging.ImageFormat]::Png); $bmp.Dispose()
        Get-ChildItem -LiteralPath $ShotDir -Filter '*.png' | Sort-Object LastWriteTime -Descending | Select-Object -Skip 30 | Remove-Item -Force -ErrorAction SilentlyContinue
        [ordered]@{ vm = $vm.Name; file = $png; size = "${w}x${h}"; note = 'The console screen as Hyper-V sees it. With nobody signed in at the console this is the lock or sign-in screen, even when someone is working over Remote Desktop.' }
    }
    }
    $result | ConvertTo-Json -Depth 8 -Compress
}
catch {
    [ordered]@{ error = "$($_.Exception.Message)"; tool = $Tool } | ConvertTo-Json
    exit 1
}
