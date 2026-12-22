#Requires -Version 5.1
<#
.SYNOPSIS
  Register a Windows Scheduled Task that runs the daily Milestone → SQL export.

.DESCRIPTION
  Creates (or updates) a task that launches Windows PowerShell with
  Export-MilestoneInventoryToSql.ps1. Run this elevated if the task account
  needs "Log on as a batch job". Prefer a service/task account that:
  - Can Connect-Vms (saved MilestonePSTools profile or Credential Manager)
  - Has Windows auth rights on FOXUSWDMSDB308.corp.fox / MilestoneReports

.EXAMPLE
  .\Register-DailyExportTask.ps1 -DailyAt '02:30'

.EXAMPLE
  .\Register-DailyExportTask.ps1 -DailyAt '02:30' -RunAsUser 'DOMAIN\svc_milestone'
#>
[CmdletBinding()]
param(
    [string]$TaskName = 'Milestone Inventory Export to SQL',
    [string]$DailyAt = '02:30',
    [string]$SettingsPath,
    [string]$RunAsUser,
    [switch]$HighestAvailable
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$exportScript = Join-Path $PSScriptRoot 'Export-MilestoneInventoryToSql.ps1'
if (-not (Test-Path -LiteralPath $exportScript)) {
    throw "Export script not found: $exportScript"
}

$settingsArg = ''
if ($SettingsPath) {
    $settingsArg = " -SettingsPath `"$SettingsPath`""
}

# Use Windows PowerShell 5.1 for MilestonePSTools / MIP SDK compatibility.
$psExe = Join-Path $env:WINDIR 'System32\WindowsPowerShell\v1.0\powershell.exe'
$arguments = "-NoProfile -ExecutionPolicy Bypass -File `"$exportScript`"$settingsArg"

$action = New-ScheduledTaskAction -Execute $psExe -Argument $arguments -WorkingDirectory (Split-Path -Parent $PSScriptRoot)
$trigger = New-ScheduledTaskTrigger -Daily -At $DailyAt

$settingsObj = New-ScheduledTaskSettingsSet `
    -AllowStartIfOnBatteries `
    -DontStopIfGoingOnBatteries `
    -StartWhenAvailable `
    -ExecutionTimeLimit (New-TimeSpan -Hours 2)

if ($HighestAvailable) {
    $settingsObj.Compatibility = 'Win8'
}

$principalParams = @{
    LogonType = 'Interactive'
    RunLevel  = 'Limited'
}
if ($RunAsUser) {
    $principalParams['UserId'] = $RunAsUser
    $principalParams['LogonType'] = 'Password'
}
else {
    $principalParams['UserId'] = "$env:USERDOMAIN\$env:USERNAME"
}

$principal = New-ScheduledTaskPrincipal @principalParams

Register-ScheduledTask `
    -TaskName $TaskName `
    -Action $action `
    -Trigger $trigger `
    -Settings $settingsObj `
    -Principal $principal `
    -Force | Out-Null

Write-Host "Scheduled task '$TaskName' registered to run daily at $DailyAt."
Write-Host "Action: $psExe $arguments"
Write-Host ''
Write-Host 'Notes:'
Write-Host '  - Confirm the task account can reach the Management Server and SQL Server.'
Write-Host '  - After first interactive Connect-Vms as that account, scheduled runs can reuse the saved profile.'
Write-Host ("  - Test once: Start-ScheduledTask -TaskName '{0}'" -f $TaskName)
