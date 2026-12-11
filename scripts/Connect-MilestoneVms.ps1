#Requires -Version 5.1
<#
.SYNOPSIS
  Connect to a Milestone XProtect Management Server using MilestonePSTools.

.DESCRIPTION
  Interactive or configured connection helper. Prefer Windows credentials /
  the MilestonePSTools saved connection profile for scheduled automation.
  Do not put XProtect passwords in settings.json or in source control.

.EXAMPLE
  .\Connect-MilestoneVms.ps1 -ShowDialog

.EXAMPLE
  .\Connect-MilestoneVms.ps1
#>
[CmdletBinding()]
param(
    [switch]$ShowDialog,
    [string]$SettingsPath,
    [string]$ServerAddress,
    [switch]$BasicUser,
    [switch]$AcceptEula
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

Import-Module (Join-Path $PSScriptRoot 'MilestoneSql.psm1') -Force

function Assert-MilestonePSTools {
    if (-not (Get-Module -ListAvailable -Name MilestonePSTools)) {
        throw @"
MilestonePSTools is not installed for this PowerShell host.

Install (Windows PowerShell 5.1 recommended for MIP SDK):
  Install-Module MilestonePSTools -Scope CurrentUser

Docs: https://milestonepstools.com/getting-started/
"@
    }
    Import-Module MilestonePSTools -ErrorAction Stop
}

Assert-MilestonePSTools

$settings = $null
try {
    $settings = Get-MilestoneSettings -Path $SettingsPath
}
catch {
    if (-not $ShowDialog -and -not $ServerAddress) {
        throw
    }
}

$vms = if ($settings) { $settings.Vms } else { $null }
$address = if ($ServerAddress) { $ServerAddress } elseif ($vms -and $vms.ServerAddress) { [string]$vms.ServerAddress } else { $null }
$useBasic = if ($BasicUser) { $true } elseif ($vms -and $vms.UseBasicUser) { [bool]$vms.UseBasicUser } else { $false }
$eula = if ($AcceptEula) { $true } elseif ($vms -and $null -ne $vms.AcceptEula) { [bool]$vms.AcceptEula } else { $true }

$connectParams = @{}
if ($eula) {
    $connectParams['AcceptEula'] = $true
}

if ($ShowDialog) {
    $connectParams['ShowDialog'] = $true
    Write-Host 'Opening Milestone login dialog...'
    Connect-Vms @connectParams
}
elseif ($address -and $address -notmatch 'YOUR-MANAGEMENT-SERVER') {
    $connectParams['ServerAddress'] = $address
    if ($useBasic) {
        $connectParams['BasicUser'] = $true
    }

    $credTarget = if ($vms -and $vms.CredentialTarget) { [string]$vms.CredentialTarget } else { 'Milestone/XProtect' }
    $credCmd = Get-Command Get-StoredCredential -Module CredentialManager -ErrorAction SilentlyContinue
    if ($credCmd) {
        $stored = & $credCmd -Target $credTarget -ErrorAction SilentlyContinue
        if ($stored) {
            $connectParams['Credential'] = $stored
            Write-Host "Connecting to $address using Credential Manager target '$credTarget'..."
            Connect-Vms @connectParams
            return
        }
    }

    Write-Host "Connecting to $address (credential prompt if no saved MilestonePSTools profile)..."
    Connect-Vms @connectParams
}
else {
    Write-Host 'Connecting with MilestonePSTools default connection profile (or login dialog)...'
    Connect-Vms @connectParams
}

Write-Host 'Connected to Milestone VMS.'
