#Requires -Version 5.1
<#
.SYNOPSIS
  Create MilestoneReports tables if they do not already exist.

.EXAMPLE
  .\Initialize-MilestoneSchema.ps1
#>
[CmdletBinding()]
param(
    [string]$SettingsPath,
    [string]$SchemaPath
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

Import-Module (Join-Path $PSScriptRoot 'MilestoneSql.psm1') -Force

$settings = Get-MilestoneSettings -Path $SettingsPath
$cs = Get-MilestoneSqlConnectionString -Settings $settings

Write-Host ("Applying schema to {0} / {1} ..." -f $settings.SqlServer.Server, $settings.SqlServer.Database)
Initialize-MilestoneSchema -ConnectionString $cs -SchemaPath $SchemaPath
Write-Host 'Done.'
