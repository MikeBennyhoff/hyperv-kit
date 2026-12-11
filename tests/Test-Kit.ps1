<#
  Test-Kit.ps1 - quick tests of the kit's logic. No Hyper-V, no administrator, no downloads; takes seconds.
     powershell -NoProfile -ExecutionPolicy Bypass -File tests\Test-Kit.ps1
  They do NOT prove a build works. For that see tests\BUILD-TESTS.md.
#>
$ErrorActionPreference = 'Stop'
$Kit = Split-Path $PSScriptRoot -Parent
. (Join-Path $Kit 'lib\Config.ps1')
. (Join-Path $Kit 'lib\Win11Kit.ps1')
$script:failed = 0; $script:count = 0
function Test-Case([string]$Name, [scriptblock]$Body) {
    $script:count++
    try { & $Body; Write-Host "PASS  $Name" } catch { $script:failed++; Write-Host "FAIL  $Name : $($_.Exception.Message)" }
}
function Assert($Condition, [string]$Message) { if (-not $Condition) { throw $Message } }
function Assert-Throws([scriptblock]$Body, [string]$Like) {
    try { & $Body } catch { Assert ($_.Exception.Message -like $Like) "wrong error: $($_.Exception.Message)"; return }
    throw 'no error was raised'
}
$tmp = Join-Path $env:TEMP ('hvkit-test-' + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $tmp | Out-Null
function New-TestKit([string]$Json, [string]$Leaf = 'Kit') {
    $d = Join-Path $tmp ([guid]::NewGuid().ToString('N') + "\$Leaf")
    New-Item -ItemType Directory -Path $d -Force | Out-Null
    if ($Json) { Set-Content -LiteralPath (Join-Path $d 'config.json') -Value $Json }
    $d
}
try {
    Test-Case 'every PowerShell file parses' {
        foreach ($f in Get-ChildItem -LiteralPath $Kit -Recurse -Filter *.ps1) {
            $e = $null; [void][Management.Automation.Language.Parser]::ParseFile($f.FullName, [ref]$null, [ref]$e)
            Assert (-not $e) "$($f.Name): $($e[0].Message)"
        }
    }
    Test-Case 'defaults: workgroup, every protection on, one folder above Kit' {
        $d = New-TestKit
        $c = Get-KitConfig $d
        Assert $c.Workgroup 'not a workgroup'
        foreach ($p in 'DisableDefender', 'DisableFirewall', 'NoUacPrompts', 'NoDeviceEncryption') { Assert ($c.$p -eq $false) "$p is on" }
        Assert ($c.DataRoot -eq (Split-Path $d -Parent)) "DataRoot is $($c.DataRoot)"
        foreach ($n in 'VMs', 'Base', 'Updates', 'Apps') {
            $v = @{ VMs = $c.VmRoot; Base = $c.BaseRoot; Updates = $c.UpdatesRoot; Apps = $c.AppsRoot }[$n]
            Assert ($v -eq (Join-Path $c.DataRoot $n)) "$n is $v"
        }
    }
    Test-Case 'the newest Win11 ISO in the ISO folder is used' {
        $d = New-TestKit
        $iso = Join-Path (Split-Path $d -Parent) 'ISO'; New-Item -ItemType Directory -Path $iso | Out-Null
        foreach ($n in 'Win11_old.iso', 'Win11_new.iso') { Set-Content -LiteralPath (Join-Path $iso $n) -Value x }
        (Get-Item (Join-Path $iso 'Win11_old.iso')).LastWriteTime = (Get-Date).AddDays(-30)
        $got = (Get-KitConfig $d).IsoPath; Assert ((Split-Path $got -Leaf) -eq 'Win11_new.iso') "picked $got"
    }
    Test-Case 'a misspelled setting stops the build' { Assert-Throws { Get-KitConfig (New-TestKit '{ "DisableDefendor": true }') } '*unknown setting*' }
    Test-Case 'a bad name prefix stops the build' { Assert-Throws { Get-KitConfig (New-TestKit '{ "NamePrefix": "my vm " }') } '*NamePrefix*' }
    Test-Case 'the text "false" does not turn a protection off' {
        Assert ((Get-KitConfig (New-TestKit '{ "DisableDefender": "false" }')).DisableDefender -eq $false) 'it did'
    }
    Test-Case 'the example config loads' {
        [void](Get-KitConfig (New-TestKit (Get-Content -LiteralPath (Join-Path $Kit 'config.example.json') -Raw)))
    }

    $template = Get-Content -LiteralPath (Join-Path $Kit 'unattend-template.xml') -Raw
    $values = @{ ORG = 'A & B <Lab>'; COMPUTERNAME = 'W11-01'; TIMEZONE = 'Pacific Standard Time'; ODJBLOB = 'BLOB'
                 ADMINPW = 'cGFzcw=='; DOMAIN = 'example.test'; DOMAINUSER = 'someone' }
    Test-Case 'answer file, workgroup: valid XML, nothing about a domain, firewall on' {
        $x = Get-KitUnattend $template -Values $values -Workgroup $true -FirewallOff $false
        [void][xml]$x
        Assert ($x -notmatch '__[A-Z]+__') 'a placeholder is left'
        Assert ($x -notmatch 'example\.test|BLOB|UnattendedJoin|DomainAccount') 'domain settings are left'
        Assert ($x -match '<PublicProfile_EnableFirewall>true<') 'firewall is not on'
    }
    Test-Case 'answer file, domain: joins and adds the user' {
        $x = Get-KitUnattend $template -Values $values -Workgroup $false -FirewallOff $false
        [void][xml]$x
        Assert ($x -notmatch '__[A-Z]+__') 'a placeholder is left'
        Assert ($x -match 'BLOB' -and $x -match 'example\.test' -and $x -match 'someone') 'domain settings are missing'
    }
    Test-Case 'answer file: firewall off only when asked' {
        $x = Get-KitUnattend $template -Values $values -Workgroup $true -FirewallOff $true
        Assert ($x -match '<PrivateProfile_EnableFirewall>false<') 'firewall is still on'
    }

    Test-Case 'base disk: newest one for the same ISO and edition' {
        $b = Join-Path $tmp 'Base'; New-Item -ItemType Directory -Path $b | Out-Null
        function Add-Base($Name, $Iso, $Edition, $Created, [switch]$NoDisk) {
            if (-not $NoDisk) { Set-Content -LiteralPath (Join-Path $b "$Name.vhdx") -Value x }
            @{ Iso = $Iso; Edition = $Edition; Created = $Created } | ConvertTo-Json | Set-Content -LiteralPath (Join-Path $b "$Name.vhdx.json")
        }
        Add-Base 'older'      'a.iso' 'Pro'  '2026-01-01T00:00:00'
        Add-Base 'right'      'a.iso' 'Pro'  '2026-02-01T00:00:00'
        Add-Base 'other-iso'  'b.iso' 'Pro'  '2026-03-01T00:00:00'
        Add-Base 'other-ed'   'a.iso' 'Home' '2026-04-01T00:00:00'
        Add-Base 'no-disk'    'a.iso' 'Pro'  '2026-05-01T00:00:00' -NoDisk
        $got = Get-LatestWin11BaseDisk -IsoPath 'a.iso' -Edition 'Pro' -BaseRoot $b
        Assert ((Split-Path $got -Leaf) -eq 'right.vhdx') "picked $got"
        Assert ($null -eq (Get-LatestWin11BaseDisk -IsoPath 'c.iso' -Edition 'Pro' -BaseRoot $b)) 'used a disk from another ISO'
    }

    Test-Case 'profiles: known apps only, and AI apps only in the ai profile' {
        $p = Get-Content -LiteralPath (Join-Path $Kit 'profiles.json') -Raw | ConvertFrom-Json
        foreach ($n in $p.PSObject.Properties) {
            foreach ($a in $n.Value.apps) { Assert ('SSMS22', 'PowerShell', 'Git', 'NotepadPP', 'Claude', 'ClaudeCode' -contains $a) "$($n.Name): unknown app $a" }
            if ($n.Name -ne 'ai') { Assert (-not ($n.Value.apps -like 'Claude*')) "$($n.Name) installs an AI app" }
        }
    }
    Test-Case 'README states the real number of MCP tools' {
        $n = @(Select-String -LiteralPath (Join-Path $Kit 'mcp\server.py') -Pattern '^@mcp\.tool').Count
        Assert ((Get-Content -LiteralPath (Join-Path $Kit 'README.md') -Raw) -match "\b$n tools\b") "server.py has $n tools"
    }
}
finally { Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue }
Write-Host "`n$($script:count - $script:failed) of $($script:count) passed"
if ($script:failed) { exit 1 }
