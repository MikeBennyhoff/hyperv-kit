# Config.ps1 - reads config.json (next to the scripts). Every host script dot-sources this.
# config.json is optional: without it the defaults below apply. Start from config.example.json.
function Get-KitConfig([string]$KitRoot) {
    $c = [ordered]@{
        DataRoot           = $(if (Test-Path -LiteralPath 'D:\') { 'D:\HyperVKit' } else { 'C:\HyperVKit' })     # VMs, base disks, updates and app installers go under here
        IsoPath            = ''                 # your Windows 11 ISO; blank = newest Win11*.iso in DataRoot\_ISO
        Edition            = 'Windows 11 Pro'
        NamePrefix         = 'W11-'
        SwitchName         = ''                 # blank = first External switch
        Domain             = ''                 # blank = workgroup VMs (no Active Directory needed)
        MachineOU          = ''
        DomainAdminUser    = ''                 # blank = your user name (domain VMs only)
        OrganizationName   = 'Lab'
        # Lab shortcuts. All OFF unless you turn them on: each one removes a protection from the VM.
        DisableDefender    = $false
        DisableFirewall    = $false
        NoUacPrompts       = $false
        NoDeviceEncryption = $false
    }
    $file = Join-Path $KitRoot 'config.json'
    if (Test-Path -LiteralPath $file) {
        $j = Get-Content -LiteralPath $file -Raw | ConvertFrom-Json
        foreach ($p in $j.PSObject.Properties) {
            if ($p.Name -like '_*') { continue }
            if (-not $c.Contains($p.Name)) { throw "config.json: unknown setting '$($p.Name)'." }
            $c[$p.Name] = if ($c[$p.Name] -is [bool]) { $p.Value -eq $true } else { "$($p.Value)" }
        }
    }
    if ($c.NamePrefix -notmatch '^[A-Za-z0-9-]{1,12}$') { throw 'config.json: NamePrefix must be 1-12 letters, digits or hyphens.' }
    $c.VmRoot      = $c.DataRoot.TrimEnd('\')
    $c.BaseRoot    = Join-Path $c.DataRoot '_Base'
    $c.UpdatesRoot = Join-Path $c.DataRoot '_Updates'
    $c.AppsRoot    = Join-Path $c.DataRoot '_Apps'
    if (-not $c.IsoPath) {
        $iso = Get-ChildItem -LiteralPath (Join-Path $c.DataRoot '_ISO') -Filter 'Win11*.iso' -ErrorAction SilentlyContinue | Sort-Object LastWriteTime -Descending | Select-Object -First 1
        $c.IsoPath = if ($iso) { $iso.FullName } else { Join-Path $c.DataRoot '_ISO\Win11.iso' }
    }
    if (-not $c.DomainAdminUser) { $c.DomainAdminUser = $env:USERNAME }
    $c.Workgroup = -not $c.Domain
    [pscustomobject]$c
}
