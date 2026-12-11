<#
  First-SignIn.ps1 - runs INSIDE the VM at each sign-in (task BPS-FirstSignIn), as the signed-in user, NOT elevated.
  Each step runs once per user (marker HKCU:\Software\BPS\FirstSignIn), so later sign-ins finish instantly.
    1. Claude Code  (per user: claude.exe install -> %USERPROFILE%\.local\bin)
    2. Claude desktop (per user installer)
    3. Black desktop background (C:\ProgramData\BPS\black.bmp, made by Set-LabSettings.ps1)
  Steps 1 and 2 run only when the installers were copied in (profile "ai").
  Log: C:\ProgramData\BPS\FirstSignIn.log
#>
$Log  = 'C:\ProgramData\BPS\FirstSignIn.log'
$Apps = 'C:\ProgramData\BPS\Apps'
$Mark = 'HKCU:\Software\BPS\FirstSignIn'
function Write-Log([string]$m) { try { "$(Get-Date -Format s)  [$env:USERNAME] $m" | Add-Content -Path $Log } catch {} }
function Test-Done([string]$step) { [bool](Get-ItemProperty -Path $Mark -Name $step -ErrorAction SilentlyContinue).$step }
function Set-Done([string]$step) { if (-not (Test-Path $Mark)) { New-Item -Path $Mark -Force | Out-Null }; Set-ItemProperty -Path $Mark -Name $step -Value 1 }

Write-Log 'First sign-in run starting.'

# 1. Claude Code
if (-not (Test-Done 'ClaudeCode') -and (Test-Path 'C:\ProgramData\BPS\Apps\ClaudeCode\claude.exe')) {
    $out = & 'C:\ProgramData\BPS\Apps\ClaudeCode\claude.exe' install 2>&1
    Write-Log "Claude Code install -> exit $LASTEXITCODE  $(($out | Select-Object -Last 2) -join ' / ')"
    if ($LASTEXITCODE -eq 0) { Set-Done 'ClaudeCode' }
}

# 2. Claude desktop
if (-not (Test-Done 'ClaudeDesktop') -and (Test-Path 'C:\ProgramData\BPS\Apps\Claude\Claude-Setup.exe')) {
    $p = Start-Process -FilePath 'C:\ProgramData\BPS\Apps\Claude\Claude-Setup.exe' -ArgumentList '--silent' -Wait -PassThru
    Write-Log "Claude desktop install -> exit $($p.ExitCode)"
    if ($p.ExitCode -eq 0) { Set-Done 'ClaudeDesktop' }
}

# 3. Black desktop background (the default-profile setting alone is replaced by the Windows 11 theme at first sign-in)
if (-not (Test-Done 'Background') -and (Test-Path 'C:\ProgramData\BPS\black.bmp')) {
    try {
        Set-ItemProperty -Path 'HKCU:\Control Panel\Desktop' -Name WallpaperStyle -Value '2'
        Set-ItemProperty -Path 'HKCU:\Control Panel\Desktop' -Name TileWallpaper -Value '0'
        Set-ItemProperty -Path 'HKCU:\Control Panel\Colors' -Name Background -Value '0 0 0'
        Add-Type -Namespace BPS -Name Wallpaper -MemberDefinition '[DllImport("user32.dll", CharSet = CharSet.Unicode, SetLastError = true)] public static extern bool SystemParametersInfo(int action, int param, string value, int flags);'
        # 20 = SPI_SETDESKWALLPAPER, 3 = save to the profile + tell running programs
        if ([BPS.Wallpaper]::SystemParametersInfo(20, 0, 'C:\ProgramData\BPS\black.bmp', 3)) { Set-Done 'Background'; Write-Log 'Desktop background set to black.' }
        else { Write-Log 'Desktop background: SystemParametersInfo returned false; will retry at next sign-in.' }
    } catch { Write-Log "Desktop background: $($_.Exception.Message)" }
}
Write-Log "First sign-in run finished. Done: ClaudeCode=$(Test-Done 'ClaudeCode') ClaudeDesktop=$(Test-Done 'ClaudeDesktop') Background=$(Test-Done 'Background')"
# Both Claude installs done -> marker for Report-FirstSignIn.ps1 (SYSTEM), which tells the host to take "Ready - apps"
if ((Test-Done 'ClaudeCode') -and (Test-Done 'ClaudeDesktop') -and -not (Test-Path 'C:\ProgramData\BPS\FirstSignIn.done')) {
    try { Set-Content -Path 'C:\ProgramData\BPS\FirstSignIn.done' -Value "$env:USERNAME $(Get-Date -Format s)" } catch { Write-Log "Could not write the done marker: $($_.Exception.Message)" }
}
