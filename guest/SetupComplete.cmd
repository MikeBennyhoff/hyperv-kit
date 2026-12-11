@echo off
rem Runs once as SYSTEM at the end of Windows setup: lab settings, then registers the update/apps loop task.
"%WINDIR%\System32\WindowsPowerShell\v1.0\powershell.exe" -NoProfile -ExecutionPolicy Bypass -File "%WINDIR%\Setup\Scripts\Set-LabSettings.ps1" >> "%WINDIR%\Temp\SetupComplete.log" 2>&1
"%WINDIR%\System32\WindowsPowerShell\v1.0\powershell.exe" -NoProfile -ExecutionPolicy Bypass -File "%WINDIR%\Setup\Scripts\Invoke-WULoop.ps1" -Register >> "%WINDIR%\Temp\SetupComplete.log" 2>&1
