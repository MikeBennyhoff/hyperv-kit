<#
  Win11Kit.ps1 - helpers dot-sourced by New-Win11Vm.ps1.
  Update Catalog lookup/download, and building the patched base disk (all on D:).
#>

$script:ReleaseByBuild = @{ 26200 = '25H2'; 26100 = '24H2'; 22631 = '23H2'; 22621 = '22H2' }
$script:CatalogUrl     = 'https://www.catalog.update.microsoft.com'

function Search-Catalog([string]$Query) {
    $ProgressPreference = 'SilentlyContinue'
    $html = (Invoke-WebRequest -UseBasicParsing -Uri "$script:CatalogUrl/Search.aspx?q=$([uri]::EscapeDataString($Query))").Content
    [regex]::Matches($html, "<a id=['""]([0-9a-f-]{36})_link['""][^>]*>\s*([^<]+?)\s*</a>") | ForEach-Object {
        [pscustomobject]@{ Id = $_.Groups[1].Value; Title = [Net.WebUtility]::HtmlDecode($_.Groups[2].Value) }
    }
}

function Get-CatalogFileUrls([string]$UpdateId) {
    $ProgressPreference = 'SilentlyContinue'
    $json = "[{`"size`":0,`"languages`":`"`",`"uidInfo`":`"$UpdateId`",`"updateID`":`"$UpdateId`"}]"
    $c = (Invoke-WebRequest -UseBasicParsing -Method Post -Uri "$script:CatalogUrl/DownloadDialog.aspx" `
            -Body ('updateIDs=' + [uri]::EscapeDataString($json)) -ContentType 'application/x-www-form-urlencoded').Content
    [regex]::Matches($c, "\.url\s*=\s*'([^']+)'") | ForEach-Object { $_.Groups[1].Value } | Select-Object -Unique
}

# Returns the newest cumulative update (+ its checkpoint prerequisites) and the newest .NET CU for a Win 11 build.
function Find-Win11Updates([int]$Build) {
    $rel = $script:ReleaseByBuild[$Build]
    if (-not $rel) { throw "Unknown Windows 11 build $Build - add it to `$ReleaseByBuild in lib\Win11Kit.ps1." }
    $out = @()

    $lcu = Search-Catalog "Cumulative Update for Windows 11, version $rel for x64-based Systems" |
        Where-Object { $_.Title -match "^\d{4}-\d{2} Cumulative Update for Windows 11,? [Vv]ersion $rel for x64-based Systems \(KB\d+\) \($Build\.\d+\)$" } |
        Sort-Object { [int]([regex]::Match($_.Title, "$Build\.(\d+)").Groups[1].Value) } -Descending | Select-Object -First 1
    if ($lcu) { $out += [pscustomobject]@{ Kind = 'Windows'; Title = $lcu.Title; Id = $lcu.Id; KB = [regex]::Match($lcu.Title, 'KB\d+').Value } }

    $net = Search-Catalog "Cumulative Update for .NET Framework for Windows 11, version $rel for x64" |
        Where-Object { $_.Title -match "^\d{4}-\d{2} Cumulative Update for \.NET Framework .* for Windows 11,? [Vv]ersion $rel for x64 \(KB\d+\)$" } |
        Sort-Object Title -Descending | Select-Object -First 1
    if ($net) { $out += [pscustomobject]@{ Kind = '.NET'; Title = $net.Title; Id = $net.Id; KB = [regex]::Match($net.Title, 'KB\d+').Value } }

    foreach ($u in $out) {
        $files = foreach ($url in Get-CatalogFileUrls $u.Id) {
            $len = 0; try { $len = [long]"$((Invoke-WebRequest -UseBasicParsing -Method Head -Uri $url).Headers['Content-Length'])" } catch {}
            [pscustomobject]@{ Url = $url; Name = Split-Path $url -Leaf; Bytes = $len }
        }
        $u | Add-Member -NotePropertyName Files -NotePropertyValue @($files)
    }
    [pscustomobject]@{ Release = $rel; Updates = $out }
}

# Downloads into <DataRoot>\Updates\<KB>\ (cached). Verifies the SHA1 that Microsoft puts in each .msu file name.
function Save-Win11Update($Update, [string]$UpdatesRoot) {
    $dir = Join-Path $UpdatesRoot $Update.KB
    New-Item -ItemType Directory -Path $dir -Force | Out-Null
    foreach ($f in $Update.Files) {
        $dest = Join-Path $dir $f.Name
        $expect = [regex]::Match($f.Name, '_([0-9a-f]{40})\.(msu|cab)$').Groups[1].Value
        if ((Test-Path $dest) -and $expect -and ((Get-FileHash $dest -Algorithm SHA1).Hash -eq $expect)) { Write-Host "  cached  $($f.Name)"; continue }
        Write-Host ("  download {0} ({1:N0} MB)" -f $f.Name, ($f.Bytes / 1MB))
        try { Start-BitsTransfer -Source $f.Url -Destination $dest -ErrorAction Stop }
        catch { $ProgressPreference = 'SilentlyContinue'; Invoke-WebRequest -UseBasicParsing -Uri $f.Url -OutFile $dest }
        if ($expect -and ((Get-FileHash $dest -Algorithm SHA1).Hash -ne $expect)) { Remove-Item $dest -Force; throw "SHA1 mismatch on $($f.Name) - deleted." }
    }
    # the file to hand DISM is the one carrying this update's own KB; checkpoint prerequisites sit beside it
    $target = Get-ChildItem $dir -Filter "*$($Update.KB.ToLower())*" | Select-Object -First 1
    if (-not $target) { throw "No file for $($Update.KB) in $dir" }
    $target.FullName
}

# ---------- app cache: <DataRoot>\Apps ----------
# SSMS 22 offline layout, PowerShell 7, Git, Notepad++, and (profile "ai") Claude desktop and Claude Code.
# Downloads only what is asked for and missing (-Refresh re-downloads the installers).
function Update-Win11AppCache {
    param([Parameter(Mandatory)][string]$AppsRoot, [string[]]$Apps = @('SSMS22', 'PowerShell', 'Git', 'NotepadPP'), [switch]$Refresh)
    $ProgressPreference = 'SilentlyContinue'
    $dl = Join-Path $AppsRoot '_dl'
    New-Item -ItemType Directory -Path $AppsRoot, $dl -Force | Out-Null

    # SSMS 22 - offline layout (big, but makes each VM install fast)
    $ssms = Join-Path $AppsRoot 'SSMS22'
    if ($Apps -contains 'SSMS22' -and ($Refresh -or -not (Test-Path (Join-Path $ssms 'vs_SSMS.exe')))) {
        Write-Host 'SSMS 22: downloading bootstrapper and building offline layout (several minutes)...'
        $boot = Join-Path $dl 'vs_SSMS.exe'
        Invoke-WebRequest -UseBasicParsing -Uri 'https://aka.ms/ssms/22/release/vs_SSMS.exe' -OutFile $boot
        # it runs elevated on this PC: only if Microsoft signed it
        $sig = Get-AuthenticodeSignature -LiteralPath $boot
        if ($sig.Status -ne 'Valid' -or $sig.SignerCertificate.Subject -notmatch 'O=Microsoft Corporation') { throw 'vs_SSMS.exe is not signed by Microsoft; not run.' }
        $p = Start-Process -FilePath $boot -ArgumentList '--layout', "`"$ssms`"", '--lang', 'en-US', '--quiet', '--wait' -Wait -PassThru
        if ($p.ExitCode -ne 0) { throw "SSMS layout failed (exit $($p.ExitCode))." }
        Copy-Item -LiteralPath $boot -Destination (Join-Path $ssms 'vs_SSMS.exe') -Force
    } elseif ($Apps -contains 'SSMS22') { Write-Host 'SSMS 22: cached' }

    # winget and other native tools write to stderr; PowerShell 5.1 with Stop would throw on that
    $ErrorActionPreference = 'Continue'
    # PowerShell 7 + Git for Windows (Claude Code needs Git on Windows): newest GitHub release, re-downloaded when it changes
    # Fixed file names so the VM launches them by a literal path; version.txt records which release it is.
    foreach ($g in @(@{ Dir = 'PowerShell'; Repo = 'PowerShell/PowerShell'; Pattern = 'win-x64\.msi$';            File = 'PowerShell-x64.msi' },
                     @{ Dir = 'Git';        Repo = 'git-for-windows/git';   Pattern = '^Git-[\d.]+-64-bit\.exe$'; File = 'Git-Setup.exe' },
                     @{ Dir = 'NotepadPP';  Repo = 'notepad-plus-plus/notepad-plus-plus'; Pattern = '^npp\.[\d.]+\.Installer\.x64\.msi$'; File = 'NotepadPP-x64.msi' })) {
        if ($Apps -notcontains $g.Dir) { continue }
        try {
            # Newest non-prerelease release that still HAS a matching file.
            $rels = Invoke-RestMethod -Uri "https://api.github.com/repos/$($g.Repo)/releases?per_page=30" -Headers @{ 'User-Agent' = 'hyperv-kit' }
            $rel = $null; $a = $null
            foreach ($r in $rels) {
                if ($r.prerelease -or $r.draft) { continue }
                $a = $r.assets | Where-Object name -match $g.Pattern | Select-Object -First 1
                if ($a) { $rel = $r; break }
            }
            if (-not $a) { throw "no release in the last 30 has a file matching $($g.Pattern)" }
            $dir = Join-Path $AppsRoot $g.Dir; New-Item -ItemType Directory -Path $dir -Force | Out-Null
            $dest = Join-Path $dir $g.File; $verFile = Join-Path $dir 'version.txt'
            if ((Test-Path $dest) -and (Test-Path $verFile) -and ((Get-Content $verFile -Raw).Trim() -eq $a.name)) { Write-Host "$($g.Dir) $($rel.tag_name): cached" }
            else {
                Write-Host "$($g.Dir) $($rel.tag_name): downloading $($a.name) ($([math]::Round($a.size/1MB)) MB)..."
                $part = "$dest.part"   # download first; the cached copy is replaced only once the new one is complete
                Invoke-WebRequest -UseBasicParsing -Uri $a.browser_download_url -OutFile $part
                if ((Get-Item $part).Length -ne $a.size) { Remove-Item $part -Force; throw "download size mismatch for $($a.name)" }
                Move-Item -Path $part -Destination $dest -Force
                Set-Content -Path $verFile -Value $a.name
            }
        } catch { Write-Warning "$($g.Dir): $($_.Exception.Message) - keeping whatever is cached." }
    }

    # Claude desktop + Claude Code: official installer URL and SHA256 from the winget catalog (no winget needed in the VM)
    # from its install folder (only administrators can write there), not the per-user alias
    $winget = Get-ChildItem -Path 'C:\Program Files\WindowsApps\Microsoft.DesktopAppInstaller_*_x64__8wekyb3d8bbwe\winget.exe' -ErrorAction SilentlyContinue |
              Sort-Object { [version]($_.Directory.Name.Split('_')[1]) } -Descending | Select-Object -First 1 -ExpandProperty FullName
    foreach ($c in @(@{ Dir = 'Claude'; Id = 'Anthropic.Claude'; File = 'Claude-Setup.exe' },
                     @{ Dir = 'ClaudeCode'; Id = 'Anthropic.ClaudeCode'; File = 'claude.exe' })) {
        if ($Apps -notcontains $c.Dir) { continue }
        try {
            if (-not $winget) { throw 'winget not found on this PC' }
            $info = (& $winget show --id $c.Id --exact --accept-source-agreements --disable-interactivity 2>&1) -join "`n"
            $ver  = [regex]::Match($info, '(?m)^Version:\s*(\S+)').Groups[1].Value
            $url  = [regex]::Match($info, 'Installer Url:\s*(\S+)').Groups[1].Value
            $sha  = [regex]::Match($info, 'Installer SHA256:\s*([0-9A-Fa-f]{64})').Groups[1].Value
            if (-not $url) { throw "no installer URL from winget for $($c.Id)" }
            $dir = Join-Path $AppsRoot $c.Dir; New-Item -ItemType Directory -Path $dir -Force | Out-Null
            $dest = Join-Path $dir $c.File; $verFile = Join-Path $dir 'version.txt'
            if ((Test-Path $dest) -and (Test-Path $verFile) -and ((Get-Content $verFile -Raw).Trim() -eq $ver)) { Write-Host "$($c.Dir) ${ver}: cached" }
            else {
                Write-Host "$($c.Dir) ${ver}: downloading..."
                Invoke-WebRequest -UseBasicParsing -Uri $url -OutFile $dest
                if ($sha -and (Get-FileHash $dest -Algorithm SHA256).Hash -ne $sha) { Remove-Item $dest -Force; throw "SHA256 mismatch on $($c.File) - deleted." }
                Set-Content -Path $verFile -Value $ver
            }
        } catch { Write-Warning "$($c.Dir): $($_.Exception.Message) - keeping whatever is cached." }
    }

    Remove-Item -Path $dl -Recurse -Force -ErrorAction SilentlyContinue
}

# Lays out GPT/UEFI partitions on a mounted disk. Returns @{ Efi=<partition>; OsLetter=<char>; EfiLetter=<char> }.
function Initialize-UefiDisk([int]$DiskNumber) {
    Initialize-Disk -Number $DiskNumber -PartitionStyle GPT
    Get-Partition -DiskNumber $DiskNumber -ErrorAction SilentlyContinue | Remove-Partition -Confirm:$false -ErrorAction SilentlyContinue
    $basic = '{ebd0a0a2-b9e5-4433-87c0-68b6b72699c7}'
    $efi = New-Partition -DiskNumber $DiskNumber -Size 260MB -GptType $basic   # basic-data first so it can take a letter
    Format-Volume -Partition $efi -FileSystem FAT32 -NewFileSystemLabel 'System' -Confirm:$false | Out-Null
    $efi | Add-PartitionAccessPath -AssignDriveLetter
    New-Partition -DiskNumber $DiskNumber -Size 16MB -GptType '{e3c9e316-0b5c-4db8-817d-f92df00215ae}' | Out-Null
    $os = New-Partition -DiskNumber $DiskNumber -UseMaximumSize -GptType $basic
    Format-Volume -Partition $os -FileSystem NTFS -NewFileSystemLabel 'Windows' -Confirm:$false | Out-Null
    $os | Add-PartitionAccessPath -AssignDriveLetter
    $efiL = (Get-Partition -DiskNumber $DiskNumber -PartitionNumber $efi.PartitionNumber).DriveLetter
    $osL  = (Get-Partition -DiskNumber $DiskNumber -PartitionNumber $os.PartitionNumber).DriveLetter
    if (-not $efiL -or -not $osL) { throw 'Could not get drive letters for the new partitions.' }
    @{ Efi = $efi; EfiLetter = $efiL; OsLetter = $osL }
}

# Newest finished base disk already on D: for this ISO + edition (no Catalog lookup, no download). $null if none.
# Used by "VM first, patches after": the VM starts from it, the in-VM Windows Update loop closes the gap.
# The unattend.xml for one VM. Workgroup drops the <!--DOMAIN--> blocks; __NAME__ comes from $Values.NAME.
function Get-KitUnattend {
    param([string]$Template, [hashtable]$Values, [bool]$Workgroup, [bool]$FirewallOff)
    $xml = $Template
    if ($Workgroup) { $xml = [regex]::Replace($xml, '(?s)<!--DOMAIN-->.*?<!--/DOMAIN-->', '') }
    foreach ($k in $Values.Keys) {
        $v = "$($Values[$k])"
        if ($k -eq 'ORG') { $v = [Security.SecurityElement]::Escape($v) }
        $xml = $xml.Replace("__${k}__", $v)
    }
    $xml.Replace('__FWENABLED__', $(if ($FirewallOff) { 'false' } else { 'true' }))
}

function Get-LatestWin11BaseDisk {
    param([string]$IsoPath, [string]$Edition, [string]$BaseRoot)
    if (-not (Test-Path $BaseRoot)) { return $null }
    $best = $null; $bestTime = [datetime]::MinValue
    foreach ($j in Get-ChildItem -Path $BaseRoot -Filter '*.vhdx.json' -File) {
        $vhd = $j.FullName -replace '\.json$', ''
        if (-not (Test-Path $vhd)) { continue }
        try { $m = Get-Content -Path $j.FullName -Raw | ConvertFrom-Json } catch { continue }
        if ($m.Iso -ne $IsoPath -or $m.Edition -ne $Edition) { continue }
        $t = try { [datetime]$m.Created } catch { $j.LastWriteTime }
        if ($t -gt $bestTime) { $best = $vhd; $bestTime = $t }
    }
    return $best
}

# Returns the path of a patched, never-booted base VHDX for this ISO + edition, building it if needed.
function Get-Win11BaseDisk {
    param([string]$IsoPath, [string]$Edition, [long]$DiskBytes, [string]$BaseRoot, [string]$UpdatesRoot, [switch]$SkipUpdates)

    $iso = Mount-DiskImage -ImagePath $IsoPath -PassThru
    try {
        $isoL = ($iso | Get-Volume).DriveLetter
        $wim  = @("${isoL}:\sources\install.wim", "${isoL}:\sources\install.esd") | Where-Object { Test-Path $_ } | Select-Object -First 1
        if (-not $wim) { throw 'No install.wim / install.esd in the ISO.' }
        $img = Get-WindowsImage -ImagePath $wim | Where-Object ImageName -eq $Edition
        if (-not $img) { throw "Edition '$Edition' not in image. Found: $((Get-WindowsImage -ImagePath $wim).ImageName -join ', ')" }
        $ver   = [version](Get-WindowsImage -ImagePath $wim -Index $img.ImageIndex).Version
        $build = $ver.Build
        Write-Host "ISO image: $Edition $ver"

        # ----- which updates exist right now -----
        $found = $null; $chosen = @()
        if (-not $SkipUpdates) {
            try {
                $found = Find-Win11Updates -Build $build
                $chosen = @($found.Updates)
                foreach ($u in $chosen) { Write-Host "  latest $($u.Kind): $($u.Title)" }
            } catch { Write-Warning "Update Catalog lookup failed ($($_.Exception.Message)). Building unpatched; Windows Update in the VM will catch up." }
        }
        $rel  = if ($found) { $found.Release } else { "$build" }
        $tag  = if ($chosen.Count) { ($chosen | ForEach-Object KB) -join '-' } else { 'unpatched' }
        $name = "Win11-$($Edition -replace '^Windows 11 ','' -replace '\s','')-$rel-$tag"
        $base = Join-Path $BaseRoot "$name.vhdx"
        if (Test-Path $base) { Write-Host "Reusing patched base disk $base"; return $base }

        # ----- download (asks first) -----
        $targets = @()
        if ($chosen.Count) {
            $need = 0; foreach ($u in $chosen) { foreach ($f in $u.Files) { if (-not (Test-Path (Join-Path (Join-Path $UpdatesRoot $u.KB) $f.Name))) { $need += $f.Bytes } } }
            Write-Host ("New base disk needed. Downloading {0:N1} GB of updates (cached files reused) into {1}" -f ($need / 1GB), $UpdatesRoot)
            foreach ($u in $chosen) { Write-Host "$($u.Kind) $($u.KB):"; $targets += Save-Win11Update -Update $u -UpdatesRoot $UpdatesRoot }
        }

        # ----- build the base disk -----
        New-Item -ItemType Directory -Path $BaseRoot -Force | Out-Null
        $tmp = $base -replace '\.vhdx$', '.building.vhdx'   # Hyper-V insists on a .vhdx extension
        if (Test-Path $tmp) { Remove-Item $tmp -Force }
        New-VHD -Path $tmp -SizeBytes $DiskBytes -Dynamic | Out-Null
        $mounted = $false; $built = $false
        try {
            $disk = Mount-VHD -Path $tmp -Passthru | Get-Disk; $mounted = $true
            $p = Initialize-UefiDisk -DiskNumber $disk.Number
            Write-Host "Applying $Edition (index $($img.ImageIndex)) - a few minutes..."
            Expand-WindowsImage -ImagePath $wim -Index $img.ImageIndex -ApplyPath "$($p.OsLetter):\" | Out-Null
            & 'C:\Windows\System32\bcdboot.exe' "$($p.OsLetter):\Windows" /s "$($p.EfiLetter):" /f UEFI | Out-Host
            if ($LASTEXITCODE -ne 0) { throw 'bcdboot failed.' }

            # Scratch must be on the IMAGE's own volume: 2026-11+ CUs carry a .mumx.esd that CBS MOVES from scratch into
            # \Windows\Servicing\MumX, and a move across volumes (D: -> mounted VHDX) fails with 0x80070005 Access denied.
            Remove-Item -Path (Join-Path $UpdatesRoot '_scratch') -Recurse -Force -ErrorAction SilentlyContinue   # old location
            $scratch = "$($p.OsLetter):\_dism_scratch"
            New-Item -ItemType Directory -Path $scratch -Force | Out-Null
            foreach ($t in $targets) {
                Write-Host "Adding $(Split-Path $t -Leaf) offline - the Windows cumulative update takes 15-40 min..."
                & 'C:\Windows\System32\Dism.exe' "/Image:$($p.OsLetter):\" /Add-Package "/PackagePath:$t" "/ScratchDir:$scratch" | Out-Host
                if ($LASTEXITCODE -notin 0, 3010) { throw "DISM failed adding $t (exit $LASTEXITCODE)." }
            }
            Remove-Item -Path $scratch -Recurse -Force -ErrorAction SilentlyContinue

            $p.Efi | Remove-PartitionAccessPath -AccessPath "$($p.EfiLetter):\"
            Set-Partition -DiskNumber $disk.Number -PartitionNumber $p.Efi.PartitionNumber -GptType '{c12a7328-f81f-11d2-ba4b-00a0c93ec93b}'
            $built = $true
        } finally {
            if ($mounted) { Dismount-VHD -Path $tmp }
            if (-not $built) {   # a failed bake leaves nothing behind; the newest finished base disk stays in use
                Remove-Item -Path $tmp -Force -ErrorAction SilentlyContinue
            }
        }

        Rename-Item -Path $tmp -NewName (Split-Path $base -Leaf)
        @{ Iso = $IsoPath; Edition = $Edition; ImageVersion = "$ver"; Updates = @($chosen | ForEach-Object { $_.Title }); Created = (Get-Date -Format s) } |
            ConvertTo-Json | Set-Content -Path "$base.json"
        Set-ItemProperty -Path $base -Name IsReadOnly -Value $true
        Write-Host "Base disk ready: $base"
        return $base
    }
    finally { Dismount-DiskImage -ImagePath $IsoPath | Out-Null }
}
