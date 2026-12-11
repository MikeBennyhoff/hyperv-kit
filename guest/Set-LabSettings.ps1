<#
  Set-LabSettings.ps1 - runs INSIDE the VM once, as SYSTEM, from SetupComplete.cmd (before anyone signs in).
  Lab-VM settings. The ones that lower protection run only when lab-options.json says so. Log: C:\ProgramData\BPS\LabSettings.log
#>
$ErrorActionPreference = 'Continue'
$Log = 'C:\ProgramData\BPS\LabSettings.log'
New-Item -ItemType Directory -Path 'C:\ProgramData\BPS' -Force | Out-Null
function Write-Log([string]$m) { "$(Get-Date -Format s)  $m" | Add-Content -Path $Log }
function Set-Reg([string]$path, [string]$name, $value, [string]$type = 'DWord') {
    try { if (-not (Test-Path $path)) { New-Item -Path $path -Force | Out-Null }
          New-ItemProperty -Path $path -Name $name -Value $value -PropertyType $type -Force | Out-Null }
    catch { Write-Log "reg $path\$name failed: $($_.Exception.Message)" }
}
$reg = 'C:\Windows\System32\reg.exe'
$opt = $null; $optFile = Join-Path $PSScriptRoot 'lab-options.json'
if (Test-Path -LiteralPath $optFile) { $opt = Get-Content -LiteralPath $optFile -Raw | ConvertFrom-Json }

# 1. UAC: no prompts for admins (UAC itself stays on so Store apps keep working)
$sys = 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Policies\System'
if ($opt.NoUacPrompts) {
    Set-Reg $sys 'ConsentPromptBehaviorAdmin' 0
    Set-Reg $sys 'PromptOnSecureDesktop' 0
    Write-Log 'UAC prompts off for admins.'
}

# 2. Power: never sleep or hibernate; screen off after 15 min
& 'C:\Windows\System32\powercfg.exe' /change standby-timeout-ac 0
& 'C:\Windows\System32\powercfg.exe' /change hibernate-timeout-ac 0
& 'C:\Windows\System32\powercfg.exe' /change monitor-timeout-ac 15
& 'C:\Windows\System32\powercfg.exe' /hibernate off
Write-Log 'Power: no sleep, no hibernate.'

# 3. No first-sign-in animation or privacy screens
Set-Reg $sys 'EnableFirstLogonAnimation' 0
Set-Reg 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\OOBE' 'DisablePrivacyExperience' 1
Write-Log 'First-logon animation and privacy screens off.'

# 14. Telemetry minimum, ads / tips / consumer features off
Set-Reg 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\DataCollection' 'AllowTelemetry' 1
$cc = 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\CloudContent'
Set-Reg $cc 'DisableWindowsConsumerFeatures' 1
Set-Reg $cc 'DisableSoftLanding' 1
Set-Reg $cc 'DisableTailoredExperiencesWithDiagnosticData' 1
Set-Reg $cc 'DisableConsumerAccountStateContent' 1
Set-Reg 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\AdvertisingInfo' 'DisabledByGroupPolicy' 1
Write-Log 'Telemetry minimum; ads and tips off.'

# 8. No BitLocker auto (device) encryption
if ($opt.NoDeviceEncryption) {
    Set-Reg 'HKLM:\SYSTEM\CurrentControlSet\Control\BitLocker' 'PreventDeviceEncryption' 1
    Write-Log 'BitLocker device encryption blocked.'
}

# 7. Defender: NOT done here - Defender's script scanner blocks a script that turns Defender off and
#    then runs none of it. New-Win11Vm.ps1 writes the Defender settings into the offline registry instead.

# 15. Black desktop background: a plain black picture every account uses
try {
    Add-Type -AssemblyName System.Drawing
    $bmp = New-Object System.Drawing.Bitmap 64, 64
    $gfx = [System.Drawing.Graphics]::FromImage($bmp); $gfx.Clear([System.Drawing.Color]::Black); $gfx.Dispose()
    $bmp.Save('C:\ProgramData\BPS\black.bmp', [System.Drawing.Imaging.ImageFormat]::Bmp); $bmp.Dispose()
    Write-Log 'Black background picture written.'
} catch { Write-Log "Black background picture failed: $($_.Exception.Message)" }

# 4 (+3, 14, 15). Default user profile - applies to every account's first sign-in
& $reg load 'HKU\BPSDefault' 'C:\Users\Default\NTUSER.DAT' | Out-Null
if ($LASTEXITCODE -eq 0) {
    $adv = 'HKU\BPSDefault\Software\Microsoft\Windows\CurrentVersion\Explorer\Advanced'
    & $reg add $adv /v HideFileExt /t REG_DWORD /d 0 /f | Out-Null          # show file extensions
    & $reg add $adv /v Hidden /t REG_DWORD /d 1 /f | Out-Null               # show hidden files
    & $reg add $adv /v LaunchTo /t REG_DWORD /d 1 /f | Out-Null             # Explorer opens This PC
    & $reg add 'HKU\BPSDefault\Software\Microsoft\Windows\CurrentVersion\UserProfileEngagement' /v ScoobeSystemSettingEnabled /t REG_DWORD /d 0 /f | Out-Null
    $cdm = 'HKU\BPSDefault\Software\Microsoft\Windows\CurrentVersion\ContentDeliveryManager'
    foreach ($v in 'SilentInstalledAppsEnabled', 'SystemPaneSuggestionsEnabled', 'SoftLandingEnabled', 'SubscribedContent-338388Enabled',
                   'SubscribedContent-338389Enabled', 'SubscribedContent-353694Enabled', 'SubscribedContent-353696Enabled', 'SubscribedContent-310093Enabled') {
        & $reg add $cdm /v $v /t REG_DWORD /d 0 /f | Out-Null
    }
    & $reg add 'HKU\BPSDefault\Software\Microsoft\Windows\CurrentVersion\AdvertisingInfo' /v Enabled /t REG_DWORD /d 0 /f | Out-Null
    # black desktop background (First-SignIn.ps1 sets it again per user, because the Windows 11 theme can replace it)
    & $reg add 'HKU\BPSDefault\Control Panel\Colors' /v Background /t REG_SZ /d '0 0 0' /f | Out-Null
    if (Test-Path 'C:\ProgramData\BPS\black.bmp') {
        & $reg add 'HKU\BPSDefault\Control Panel\Desktop' /v Wallpaper /t REG_SZ /d 'C:\ProgramData\BPS\black.bmp' /f | Out-Null
        & $reg add 'HKU\BPSDefault\Control Panel\Desktop' /v WallpaperStyle /t REG_SZ /d 2 /f | Out-Null
        & $reg add 'HKU\BPSDefault\Control Panel\Desktop' /v TileWallpaper /t REG_SZ /d 0 /f | Out-Null
    }
    [gc]::Collect(); Start-Sleep -Seconds 2
    & $reg unload 'HKU\BPSDefault' | Out-Null
    Write-Log 'Default profile: extensions + hidden files shown, suggestions off, black background.'
} else { Write-Log 'Could not load the default user hive.' }

# 5. Remove bloat apps (provisioned, so no account gets them)
$bloat = 'Microsoft.GamingApp', 'Microsoft.XboxGamingOverlay', 'Microsoft.XboxIdentityProvider', 'Microsoft.XboxSpeechToTextOverlay',
         'Microsoft.Xbox.TCUI', 'Microsoft.MicrosoftSolitaireCollection', 'Clipchamp.Clipchamp', 'Microsoft.BingNews', 'Microsoft.BingWeather',
         'Microsoft.BingSearch', 'MSTeams', 'MicrosoftTeams', 'Microsoft.GetHelp', 'Microsoft.Getstarted', 'Microsoft.MicrosoftOfficeHub',
         'Microsoft.People', 'Microsoft.PowerAutomateDesktop', 'Microsoft.Todos', 'Microsoft.WindowsFeedbackHub', 'Microsoft.YourPhone',
         'Microsoft.ZuneMusic', 'Microsoft.ZuneVideo', 'Microsoft.WindowsMaps', 'Microsoft.549981C3F5F10', 'Microsoft.OutlookForWindows',
         'Microsoft.MicrosoftStickyNotes', 'Microsoft.WindowsSoundRecorder', 'Microsoft.WindowsAlarms', 'MicrosoftCorporationII.QuickAssist',
         'Microsoft.MicrosoftJournal', 'MicrosoftCorporationII.MicrosoftFamily'
Get-AppxProvisionedPackage -Online | Where-Object { $bloat -contains $_.DisplayName } | ForEach-Object {
    try { Remove-AppxProvisionedPackage -Online -PackageName $_.PackageName -ErrorAction Stop | Out-Null; Write-Log "Removed $($_.DisplayName)" }
    catch { Write-Log "Could not remove $($_.DisplayName): $($_.Exception.Message)" }
}
Write-Log 'Lab settings done.'
