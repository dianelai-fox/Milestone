#Requires -Version 5.1
<#
.SYNOPSIS
  Preflight-only check: connect to MilestoneReports and verify inventory tables.

.EXAMPLE
  .\Test-MilestoneSqlConnection.ps1
#>
[CmdletBinding()]
param(
    [string]$SettingsPath
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

Import-Module (Join-Path $PSScriptRoot 'MilestoneSql.psm1') -Force

$resolvedSettingsPath = Get-MilestoneSettingsPath -Path $SettingsPath
$settings = Get-MilestoneSettings -Path $resolvedSettingsPath
$cs = Get-MilestoneSqlConnectionString -Settings $settings

$conn = Test-MilestoneSqlPreflight `
    -ConnectionString $cs `
    -Settings $settings `
    -SettingsPath $resolvedSettingsPath `
    -Log { param($Message, $Level) Write-Host $Message }

try {
    $exportRuns = [int](Invoke-MilestoneSqlScalar -Connection $conn -CommandText 'SELECT COUNT_BIG(*) FROM dbo.ExportRun;')
    $cameras = [int](Invoke-MilestoneSqlScalar -Connection $conn -CommandText 'SELECT COUNT_BIG(*) FROM dbo.Camera;')
    $hardware = [int](Invoke-MilestoneSqlScalar -Connection $conn -CommandText 'SELECT COUNT_BIG(*) FROM dbo.Hardware;')
    Write-Host ("Row counts: ExportRun={0}; Camera={1}; Hardware={2}" -f $exportRuns, $cameras, $hardware)
    Write-Host 'SQL connection test succeeded.'
}
finally {
    $conn.Close()
    $conn.Dispose()
}
