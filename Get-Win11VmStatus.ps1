<#
  Get-Win11VmStatus.ps1 - host-side progress for a VM built by New-Win11Vm.ps1.
  Reads the guest's Hyper-V KVP keys (WUStatus, WURound, WULast, DomainJoined) - no guest credentials.
  Needs elevation OR membership of "Hyper-V Administrators".
#>
param([string]$VMName = '', [switch]$Watch, [int]$Seconds = 60, [switch]$PassThru)
# No name = the newest VM with the configured prefix.
if (-not $VMName) {
    . (Join-Path $PSScriptRoot 'lib\Config.ps1')
    $prefix = (Get-KitConfig $PSScriptRoot).NamePrefix
    $VMName = (Get-VM -Name "$prefix*" -ErrorAction SilentlyContinue | Sort-Object CreationTime -Descending | Select-Object -First 1).Name
    if (-not $VMName) { throw "No $prefix* VM found; pass -VMName." }
}

function Get-Status {
    $vm = Get-VM -Name $VMName -ErrorAction Stop
    $kvp = @{}
    $cs = Get-CimInstance -Namespace root\virtualization\v2 -ClassName Msvm_ComputerSystem -Filter "ElementName='$VMName'"
    if ($cs) {
        $comp = Get-CimAssociatedInstance -InputObject $cs -ResultClassName Msvm_KvpExchangeComponent -ErrorAction SilentlyContinue
        foreach ($item in @($comp.GuestExchangeItems)) {
            if (-not $item) { continue }
            $x = [xml]$item
            $n = ($x.INSTANCE.PROPERTY | Where-Object Name -eq 'Name').VALUE
            $v = ($x.INSTANCE.PROPERTY | Where-Object Name -eq 'Data').VALUE
            $kvp[$n] = $v
        }
    }
    [pscustomobject]@{
        Time         = Get-Date -Format 'HH:mm:ss'
        VM           = $vm.Name
        State        = $vm.State
        Uptime       = $vm.Uptime
        IP           = ($vm | Get-VMNetworkAdapter).IPAddresses -join ', '
        DomainJoined = $kvp['DomainJoined']
        AppsStatus   = $kvp['AppsStatus']
        FirstSignIn  = $kvp['FirstSignIn']
        WUStatus     = $kvp['WUStatus']
        WURound      = $kvp['WURound']
        WULast       = $kvp['WULast']
    }
}

if ($PassThru) { Get-Status }
elseif ($Watch) { while ($true) { $s = Get-Status; $s | Format-List; if ($s.WUStatus -like 'Done*') { break }; [System.Threading.Thread]::Sleep($Seconds * 1000) } }
else { Get-Status | Format-List }
