# Lets devices on the local subnet reach FileTransferPlus.
# Keep this file next to file_transfer_plus.exe. Usage: firewall.ps1 [-Remove]
param([switch]$Remove)
$ErrorActionPreference = 'Stop'

$principal = [Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()
if (-not $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
    $arguments = "-NoProfile -ExecutionPolicy Bypass -File `"$PSCommandPath`""
    if ($Remove) { $arguments += ' -Remove' }
    Start-Process powershell -Verb RunAs -ArgumentList $arguments
    exit
}

$group = 'FileTransferPlus'
Get-NetFirewallRule -Group $group -ErrorAction SilentlyContinue | Remove-NetFirewallRule
if ($Remove) { exit }

$program = Join-Path $PSScriptRoot 'file_transfer_plus.exe'
if (-not (Test-Path $program)) { throw "Not found: $program" }
foreach ($protocol in 'TCP', 'UDP') {
    New-NetFirewallRule -DisplayName "FileTransferPlus ($protocol)" -Group $group `
        -Direction Inbound -Action Allow -Program $program -Protocol $protocol `
        -Profile Private, Domain -RemoteAddress LocalSubnet | Out-Null
}
