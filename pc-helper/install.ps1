<#
Installs (or updates) the Windows PC stats helper so it runs whenever the PC is on.
Run in an administrator PowerShell, from this folder:

    powershell -ExecutionPolicy Bypass -File .\install.ps1

It makes three changes, and -Uninstall undoes all three:
  1. copies stats_server.ps1 to C:\ProgramData\lcars-pc-helper
  2. a firewall rule letting the home network (Private profile only) reach TCP 8089
  3. a scheduled task "LCARS PC helper" that starts it at boot as SYSTEM, at low priority,
     and starts it again within 5 minutes if it ever stops

-AllowFrom narrows who may connect, e.g. -AllowFrom 192.168.0.10 (your dashboard server).
#>
#Requires -RunAsAdministrator
param(
    [switch]$Uninstall,
    [string[]]$AllowFrom = @('LocalSubnet'),
    [int]$Port = 8089
)
$ErrorActionPreference = 'Stop'

$Dest = Join-Path $env:ProgramData 'lcars-pc-helper'
$TaskName = 'LCARS PC helper'
$RuleName = 'LCARS PC helper (TCP)'

# Remove any earlier install first, so this also works as "update"
if (Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue) {
    Stop-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue
    Unregister-ScheduledTask -TaskName $TaskName -Confirm:$false
}
Get-NetFirewallRule -DisplayName $RuleName -ErrorAction SilentlyContinue | Remove-NetFirewallRule

if ($Uninstall) {
    if (Test-Path $Dest) { Remove-Item $Dest -Recurse -Force }
    "PC helper removed (task, firewall rule and $Dest)."
    return
}

New-Item -ItemType Directory -Force -Path $Dest | Out-Null
Copy-Item (Join-Path $PSScriptRoot 'stats_server.ps1') $Dest -Force

New-NetFirewallRule -DisplayName $RuleName -Direction Inbound -Action Allow -Protocol TCP `
    -LocalPort $Port -Profile Private -RemoteAddress $AllowFrom `
    -Description 'Lets the LCARS dashboard read this PC''s stats.' | Out-Null

$action = New-ScheduledTaskAction -Execute 'powershell.exe' `
    -Argument "-NoProfile -NonInteractive -ExecutionPolicy Bypass -WindowStyle Hidden -File `"$Dest\stats_server.ps1`" -Port $Port"
$triggers = @(
    (New-ScheduledTaskTrigger -AtStartup),
    # Keep-alive: every 5 minutes, start it if it isn't running (a running copy makes this a no-op)
    (New-ScheduledTaskTrigger -Once -At (Get-Date).AddMinutes(1) -RepetitionInterval (New-TimeSpan -Minutes 5))
)
$principal = New-ScheduledTaskPrincipal -UserId 'SYSTEM' -LogonType ServiceAccount -RunLevel Highest
$settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries `
    -ExecutionTimeLimit ([TimeSpan]::Zero) -MultipleInstances IgnoreNew -Priority 7 -StartWhenAvailable
Register-ScheduledTask -TaskName $TaskName -Action $action -Trigger $triggers -Principal $principal `
    -Settings $settings -Description 'Stats for the LCARS dashboard (http://this-pc:8089/stats).' | Out-Null
Start-ScheduledTask -TaskName $TaskName

# Wait for the first reading (it needs two rounds, about 6 s)
$deadline = (Get-Date).AddSeconds(30)
while ((Get-Date) -lt $deadline) {
    try {
        $r = Invoke-WebRequest "http://localhost:$Port/stats" -UseBasicParsing -TimeoutSec 3
        if ($r.StatusCode -eq 200) { "PC helper running on port $Port"; return }
    } catch { }
    Start-Sleep -Seconds 1
}
"Installed, but no reading yet. See $Dest\helper.log"
