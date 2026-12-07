# Installs the Foldside helper on this PC: copies it to %LOCALAPPDATA%\FoldsideHelper,
# registers a logon task for the current user (it must run in your desktop session to see your
# windows) and starts it, listening on this PC's Tailscale address. Also adds
# "Send to > Foldside (iPhone)" to Explorer's right-click menu.
#
# Run in an elevated PowerShell for the firewall rule, which only admits Tailscale addresses
# (100.64.0.0/10). Without elevation everything else is still set up.
param(
    [int]$Port = 48500,
    [string]$TailscaleIp = ""
)
$ErrorActionPreference = "Stop"

if (-not $TailscaleIp) {
    $TailscaleIp = (& "C:\Program Files\Tailscale\tailscale.exe" ip -4 | Select-Object -First 1).Trim()
}
if ($TailscaleIp -notmatch '^100\.') { throw "No Tailscale IPv4 address found; pass -TailscaleIp." }

$pythonw = (Get-Command pythonw.exe -ErrorAction SilentlyContinue).Source
if (-not $pythonw) { throw "pythonw.exe not found on PATH (install Python 3)." }

$dest = Join-Path $env:LOCALAPPDATA "FoldsideHelper"
New-Item -ItemType Directory -Force -Path $dest | Out-Null
Copy-Item (Join-Path $PSScriptRoot "foldside_helper.py") $dest -Force
$script = Join-Path $dest "foldside_helper.py"

$action = New-ScheduledTaskAction -Execute $pythonw -Argument "`"$script`" --host $TailscaleIp --port $Port"
$trigger = New-ScheduledTaskTrigger -AtLogOn -User $env:USERNAME
$settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries `
    -ExecutionTimeLimit ([TimeSpan]::Zero) -RestartCount 3 -RestartInterval (New-TimeSpan -Minutes 1)
Register-ScheduledTask -TaskName "Foldside Helper" -Action $action -Trigger $trigger -Settings $settings `
    -Description "Tells Foldside where windows are and hands it files sent with Send to. Tailscale only." -Force | Out-Null
Stop-ScheduledTask -TaskName "Foldside Helper" -ErrorAction SilentlyContinue
Start-ScheduledTask -TaskName "Foldside Helper"

# Explorer: right-click a file or folder > Send to > Foldside (iPhone).
$sendTo = [Environment]::GetFolderPath("SendTo")
$link = (New-Object -ComObject WScript.Shell).CreateShortcut((Join-Path $sendTo "Foldside (iPhone).lnk"))
$link.TargetPath = $pythonw
$link.Arguments = "`"$script`" --send"
$link.Description = "Send to Foldside on your iPhone (arrives in its Files app)"
$link.Save()

$admin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole(
    [Security.Principal.WindowsBuiltInRole]::Administrator)
if ($admin) {
    Get-NetFirewallRule -DisplayName "Foldside Helper" -ErrorAction SilentlyContinue | Remove-NetFirewallRule
    New-NetFirewallRule -DisplayName "Foldside Helper" -Direction Inbound -Action Allow -Protocol TCP `
        -LocalPort $Port -RemoteAddress 100.64.0.0/10 -Program $pythonw -Profile Any | Out-Null
    "Firewall rule added (TCP $Port from Tailscale only)."
} else {
    "Not elevated: add the firewall rule from an elevated PowerShell (re-run this script)."
}
"Foldside Helper listening on http://${TailscaleIp}:$Port"
