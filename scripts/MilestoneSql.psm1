#Requires -Version 5.1
<#
.SYNOPSIS
  Shared SQL helpers for Milestone inventory export (parameterized SqlClient).
#>

Set-StrictMode -Version Latest

function Get-MilestoneRepoRoot {
    [CmdletBinding()]
    param()
    return (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
}

function Get-MilestoneSettingsPath {
    [CmdletBinding()]
    param(
        [string]$Path
    )

    $root = Get-MilestoneRepoRoot
    if (-not $Path) {
        $Path = Join-Path $root 'config\settings.json'
    }
    return [System.IO.Path]::GetFullPath($Path)
}

function Get-MilestoneSettings {
    [CmdletBinding()]
    param(
        [string]$Path
    )

    $Path = Get-MilestoneSettingsPath -Path $Path

    if (-not (Test-Path -LiteralPath $Path)) {
        $example = Join-Path (Get-MilestoneRepoRoot) 'config\settings.example.json'
        throw @"
Settings file not found: $Path

Copy the example and edit values (no passwords in the file):
  Copy-Item '$example' '$Path'
"@
    }

    $raw = Get-Content -LiteralPath $Path -Raw -Encoding UTF8
    return ($raw | ConvertFrom-Json)
}

function Get-MilestoneSqlConnectionString {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        $Settings
    )

    $sql = $Settings.SqlServer
    if (-not $sql -or -not $sql.Server -or -not $sql.Database) {
        throw 'SqlServer.Server and SqlServer.Database are required in settings.json.'
    }

    $builder = New-Object System.Data.SqlClient.SqlConnectionStringBuilder
    $builder['Data Source'] = [string]$sql.Server
    $builder['Initial Catalog'] = [string]$sql.Database
    $builder['Connect Timeout'] = if ($sql.ConnectionTimeoutSeconds) { [int]$sql.ConnectionTimeoutSeconds } else { 30 }

    if ($null -ne $sql.Encrypt) {
        $builder['Encrypt'] = [bool]$sql.Encrypt
    }
    else {
        $builder['Encrypt'] = $true
    }

    if ($null -ne $sql.TrustServerCertificate) {
        $builder['TrustServerCertificate'] = [bool]$sql.TrustServerCertificate
    }

    $useIntegrated = $true
    if ($null -ne $sql.IntegratedSecurity) {
        $useIntegrated = [bool]$sql.IntegratedSecurity
    }

    if ($useIntegrated) {
        $builder['Integrated Security'] = $true
    }
    else {
        if (-not $sql.Username) {
            throw 'SqlServer.Username is required when IntegratedSecurity is false.'
        }

        $target = [string]$Settings.SqlAuthCredentialTarget
        if (-not $target) {
            $target = 'MilestoneReports/SqlAuth'
        }

        $cred = Get-MilestoneSqlAuthCredential -Target $target
        $builder['Integrated Security'] = $false
        $builder['User ID'] = [string]$sql.Username
        $builder['Password'] = $cred.GetNetworkCredential().Password
    }

    return $builder.ConnectionString
}

function Get-MilestoneSqlAuthCredential {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string]$Target
    )

    $cmd = Get-Command Get-StoredCredential -Module CredentialManager -ErrorAction SilentlyContinue
    if ($cmd) {
        $cred = & $cmd -Target $Target -ErrorAction SilentlyContinue
        if ($cred) {
            return $cred
        }
    }

    throw @"
SQL auth password for target '$Target' was not found.
Install the CredentialManager module and save a credential, or switch to Windows Integrated Security:

  Install-Module CredentialManager -Scope CurrentUser
  New-StoredCredential -Target '$Target' -UserName '<sql-login>' -Password (Read-Host 'SQL password') -Persist LocalMachine

Preferred: set SqlServer.IntegratedSecurity = true and run the scheduled task as a Windows account with db_owner (or equivalent) on MilestoneReports.
"@
}

function New-MilestoneSqlConnection {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string]$ConnectionString
    )

    $conn = New-Object System.Data.SqlClient.SqlConnection $ConnectionString
    $conn.Open()
    return $conn
}

function Add-MilestoneSqlParameter {
    param(
        [Parameter(Mandatory)]
        [System.Data.SqlClient.SqlCommand]$Command,
        [Parameter(Mandatory)]
        [string]$Name,
        $Value
    )

    if ($null -eq $Value) {
        [void]$Command.Parameters.AddWithValue($Name, [DBNull]::Value)
        return
    }

    # Explicit UniqueIdentifier avoids rare AddWithValue GUID inference issues.
    if ($Value -is [guid]) {
        $p = $Command.Parameters.Add($Name, [System.Data.SqlDbType]::UniqueIdentifier)
        $p.Value = $Value
        return
    }

    [void]$Command.Parameters.AddWithValue($Name, $Value)
}

function Invoke-MilestoneSqlNonQuery {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [System.Data.SqlClient.SqlConnection]$Connection,
        [Parameter(Mandatory)]
        [string]$CommandText,
        [hashtable]$Parameters,
        [System.Data.SqlClient.SqlTransaction]$Transaction
    )

    $cmd = $Connection.CreateCommand()
    $cmd.CommandText = $CommandText
    $cmd.CommandTimeout = 120
    if ($Transaction) {
        $cmd.Transaction = $Transaction
    }

    if ($Parameters) {
        foreach ($key in $Parameters.Keys) {
            Add-MilestoneSqlParameter -Command $cmd -Name $key -Value $Parameters[$key]
        }
    }

    return $cmd.ExecuteNonQuery()
}

function Invoke-MilestoneSqlScalar {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [System.Data.SqlClient.SqlConnection]$Connection,
        [Parameter(Mandatory)]
        [string]$CommandText,
        [hashtable]$Parameters,
        [System.Data.SqlClient.SqlTransaction]$Transaction
    )

    $cmd = $Connection.CreateCommand()
    $cmd.CommandText = $CommandText
    $cmd.CommandTimeout = 120
    if ($Transaction) {
        $cmd.Transaction = $Transaction
    }

    if ($Parameters) {
        foreach ($key in $Parameters.Keys) {
            Add-MilestoneSqlParameter -Command $cmd -Name $key -Value $Parameters[$key]
        }
    }

    return $cmd.ExecuteScalar()
}

function Initialize-MilestoneSchema {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string]$ConnectionString,
        [string]$SchemaPath
    )

    if (-not $SchemaPath) {
        $SchemaPath = Join-Path (Get-MilestoneRepoRoot) 'sql\001_CreateSchema.sql'
    }

    if (-not (Test-Path -LiteralPath $SchemaPath)) {
        throw "Schema file not found: $SchemaPath"
    }

    $batchScript = Get-Content -LiteralPath $SchemaPath -Raw -Encoding UTF8
    # Split on GO batch separators (line-based).
    $batches = [regex]::Split($batchScript, '(?m)^\s*GO\s*$') |
        Where-Object { $_ -and $_.Trim().Length -gt 0 }

    $conn = New-MilestoneSqlConnection -ConnectionString $ConnectionString
    try {
        foreach ($batch in $batches) {
            $cmd = $conn.CreateCommand()
            $cmd.CommandText = $batch
            $cmd.CommandTimeout = 120
            [void]$cmd.ExecuteNonQuery()
        }
    }
    finally {
        $conn.Close()
        $conn.Dispose()
    }
}

function Get-MilestoneSqlSettingsSummary {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        $Settings,
        [string]$SettingsPath
    )

    $sql = $Settings.SqlServer
    $integrated = $true
    if ($null -ne $sql.IntegratedSecurity) {
        $integrated = [bool]$sql.IntegratedSecurity
    }

    return [pscustomobject]@{
        SettingsPath        = $SettingsPath
        Server              = [string]$sql.Server
        Database            = [string]$sql.Database
        IntegratedSecurity  = $integrated
        Username            = if ($sql.Username) { [string]$sql.Username } else { $null }
        Encrypt             = if ($null -ne $sql.Encrypt) { [bool]$sql.Encrypt } else { $true }
        TrustServerCertificate = if ($null -ne $sql.TrustServerCertificate) { [bool]$sql.TrustServerCertificate } else { $null }
        ConnectionTimeoutSeconds = if ($sql.ConnectionTimeoutSeconds) { [int]$sql.ConnectionTimeoutSeconds } else { 30 }
    }
}

function Test-MilestoneSqlPreflight {
    <#
      Verify SQL connectivity, apply schema if needed, and confirm inventory tables exist.
      Returns an open SqlConnection on success (caller must dispose).
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string]$ConnectionString,
        [Parameter(Mandatory)]
        $Settings,
        [string]$SettingsPath,
        [string]$SchemaPath,
        [scriptblock]$Log = { param($Message, $Level) Write-Host $Message }
    )

    $summary = Get-MilestoneSqlSettingsSummary -Settings $Settings -SettingsPath $SettingsPath
    & $Log ("SQL preflight: settings file = {0}" -f $(if ($summary.SettingsPath) { $summary.SettingsPath } else { '(default config\\settings.json)' }))
    & $Log ("SQL preflight: Server={0}; Database={1}; IntegratedSecurity={2}; Encrypt={3}; TrustServerCertificate={4}; Timeout={5}s" -f `
        $summary.Server, $summary.Database, $summary.IntegratedSecurity, $summary.Encrypt, $summary.TrustServerCertificate, $summary.ConnectionTimeoutSeconds)
    if (-not $summary.IntegratedSecurity -and $summary.Username) {
        & $Log ("SQL preflight: SQL auth Username={0} (password from Credential Manager, not logged)" -f $summary.Username)
    }

    if ($summary.Server -match '(?i)Surveillance|XProtect' -or $summary.Database -match '(?i)^Surveillance') {
        throw "Refusing to write to suspected XProtect database '$($summary.Server)/$($summary.Database)'."
    }

    & $Log 'SQL preflight: opening connection...'
    $probe = $null
    try {
        $probe = New-MilestoneSqlConnection -ConnectionString $ConnectionString
        $dbName = [string](Invoke-MilestoneSqlScalar -Connection $probe -CommandText 'SELECT DB_NAME();')
        $serverName = [string](Invoke-MilestoneSqlScalar -Connection $probe -CommandText 'SELECT @@SERVERNAME;')
        $loginName = [string](Invoke-MilestoneSqlScalar -Connection $probe -CommandText 'SELECT SUSER_SNAME();')
        & $Log ("SQL preflight: connected. @@SERVERNAME={0}; DB_NAME()={1}; SUSER_SNAME()={2}" -f $serverName, $dbName, $loginName)

        if ($dbName -ne $summary.Database) {
            throw "Connected database DB_NAME()='$dbName' does not match settings Database='$($summary.Database)'."
        }
    }
    catch {
        if ($probe) {
            try { $probe.Close(); $probe.Dispose() } catch { }
        }
        throw @"
SQL preflight FAILED to connect to $($summary.Server) / $($summary.Database).
Windows account: $env:USERDOMAIN\$env:USERNAME
Error: $($_.Exception.Message)

Checks:
  1) config\settings.json SqlServer.Server / Database are correct
  2) host reachable (Test-NetConnection $($summary.Server) -Port 1433)
  3) Windows auth login exists on SQL with rights to MilestoneReports
  4) if Encrypt issues: set Encrypt=true and TrustServerCertificate=true in settings.json
"@
    }
    finally {
        if ($probe) {
            try { $probe.Close(); $probe.Dispose() } catch { }
        }
    }

    & $Log 'SQL preflight: ensuring schema (ExportRun/Camera/Hardware)...'
    try {
        Initialize-MilestoneSchema -ConnectionString $ConnectionString -SchemaPath $SchemaPath
    }
    catch {
        throw @"
SQL preflight FAILED while creating/verifying schema on $($summary.Server) / $($summary.Database).
Error: $($_.Exception.Message)
Ensure the login can CREATE TABLE in MilestoneReports (db_owner or ddl admin).
"@
    }

    $conn = New-MilestoneSqlConnection -ConnectionString $ConnectionString
    try {
        $required = @('ExportRun', 'Camera', 'Hardware')
        foreach ($table in $required) {
            $exists = [int](Invoke-MilestoneSqlScalar -Connection $conn -CommandText @'
SELECT CASE WHEN OBJECT_ID(N'dbo.' + @TableName, 'U') IS NULL THEN 0 ELSE 1 END;
'@ -Parameters @{ '@TableName' = $table })
            # Some servers disallow OBJECT_ID concatenation via parameter; use catalog view.
            if ($exists -ne 1) {
                $exists = [int](Invoke-MilestoneSqlScalar -Connection $conn -CommandText @'
SELECT COUNT(*) FROM sys.tables t
INNER JOIN sys.schemas s ON s.schema_id = t.schema_id
WHERE s.name = N'dbo' AND t.name = @TableName;
'@ -Parameters @{ '@TableName' = $table })
            }
            if ($exists -lt 1) {
                throw "SQL preflight: table dbo.$table is missing in database '$($summary.Database)' after schema apply."
            }
            $count = [int](Invoke-MilestoneSqlScalar -Connection $conn -CommandText ("SELECT COUNT_BIG(*) FROM dbo.[{0}];" -f $table))
            & $Log ("SQL preflight: dbo.{0} exists (current rows={1})" -f $table, $count)
        }

        & $Log 'SQL preflight: PASSED'
        return $conn
    }
    catch {
        try { $conn.Close(); $conn.Dispose() } catch { }
        throw
    }
}

function ConvertTo-SqlBit {
    param($Value)
    if ($null -eq $Value -or $Value -eq '') { return $null }
    return [bool]$Value
}

function ConvertTo-SqlDateTime {
    param($Value)
    if ($null -eq $Value -or $Value -eq '') { return $null }
    try {
        return [datetime]$Value
    }
    catch {
        return $null
    }
}

function ConvertTo-SqlGuid {
    param($Value)
    if ($null -eq $Value -or $Value -eq '') { return $null }
    try {
        return [guid]$Value
    }
    catch {
        return $null
    }
}

function ConvertTo-SqlInt {
    param($Value)
    if ($null -eq $Value -or $Value -eq '') { return $null }
    try {
        if ($Value -is [timespan]) {
            return [int][math]::Round($Value.TotalSeconds)
        }
        if ($Value -is [bool]) {
            return $(if ($Value) { 1 } else { 0 })
        }
        return [int][math]::Round([double]$Value)
    }
    catch {
        return $null
    }
}

function ConvertTo-SqlFloat {
    param($Value)
    if ($null -eq $Value -or $Value -eq '') { return $null }
    try {
        return [double]$Value
    }
    catch {
        return $null
    }
}

function ConvertTo-SqlString {
    param($Value, [int]$MaxLength = 0)
    if ($null -eq $Value) { return $null }
    $text = [string]$Value
    if ($MaxLength -gt 0 -and $text.Length -gt $MaxLength) {
        $text = $text.Substring(0, $MaxLength)
    }
    return $text
}

Export-ModuleMember -Function @(
    'Get-MilestoneRepoRoot',
    'Get-MilestoneSettingsPath',
    'Get-MilestoneSettings',
    'Get-MilestoneSqlConnectionString',
    'Get-MilestoneSqlSettingsSummary',
    'New-MilestoneSqlConnection',
    'Invoke-MilestoneSqlNonQuery',
    'Invoke-MilestoneSqlScalar',
    'Initialize-MilestoneSchema',
    'Test-MilestoneSqlPreflight',
    'ConvertTo-SqlBit',
    'ConvertTo-SqlDateTime',
    'ConvertTo-SqlGuid',
    'ConvertTo-SqlInt',
    'ConvertTo-SqlFloat',
    'ConvertTo-SqlString'
)
