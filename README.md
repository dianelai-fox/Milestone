# Milestone

Daily export of Milestone XProtect **cameras** and **hardware** into a dedicated SQL Server reporting database using [MilestonePSTools](https://milestonepstools.com/).

| | |
|---|---|
| **Source** | Milestone XProtect (Management Server) via `Connect-Vms`, `Get-VmsCameraReport`, `Get-VmsHardware` |
| **Destination** | `FOXUSWDMSDB308.corp.fox` → database `MilestoneReports` |
| **Auth (default)** | Windows Integrated Security for SQL; Milestone connection via interactive login or saved profile / Credential Manager |
| **Safety** | Scripts refuse suspected XProtect/`Surveillance` DB names and never store passwords in the repo |

> Do **not** write inventory tables into XProtect’s own SQL databases. Use `MilestoneReports` (or another reporting-only database you own).

## Repository layout

```
config/settings.example.json   # copy → settings.json (gitignored)
sql/001_CreateSchema.sql       # idempotent dbo.Camera / dbo.Hardware / dbo.ExportRun
scripts/
  Connect-MilestoneVms.ps1
  Initialize-MilestoneSchema.ps1
  Export-MilestoneInventoryToSql.ps1   # main daily job
  Register-DailyExportTask.ps1
  MilestoneSql.psm1
logs/                          # runtime logs (gitignored except .gitkeep)
```

## Prerequisites

1. **Windows** host with network access to the XProtect Management Server and to `FOXUSWDMSDB308.corp.fox`.
2. **Windows PowerShell 5.1** (recommended for MilestonePSTools / MIP SDK).
3. Modules:
   ```powershell
   Install-Module MilestonePSTools -Scope CurrentUser
   # Optional (only if you must use SQL auth instead of Windows auth):
   Install-Module CredentialManager -Scope CurrentUser
   ```
4. SQL login rights on **`MilestoneReports`** for the Windows account that will run the job (db_owner or rights to create tables + read/write the export tables).
5. Create the empty database once (DBA), if it does not exist:
   ```sql
   CREATE DATABASE MilestoneReports;
   ```

## Configuration (no secrets in git)

```powershell
cd D:\src\milestone
Copy-Item .\config\settings.example.json .\config\settings.json
notepad .\config\settings.json
```

Set at least:

- `SqlServer.Server` → `FOXUSWDMSDB308.corp.fox`
- `SqlServer.Database` → `MilestoneReports`
- `SqlServer.IntegratedSecurity` → `true` (preferred)
- `Vms.ServerAddress` → your Management Server URL (e.g. `https://vms.example.com`)

**Passwords:** leave them out of `settings.json`. For SQL auth only, store the password in Windows Credential Manager under the target named by `SqlAuthCredentialTarget`. For XProtect, prefer an interactive `Connect-Vms -ShowDialog` once as the task account (MilestonePSTools saves a connection profile under `%AppData%\MilestonePSTools`), or a Credential Manager entry named by `Vms.CredentialTarget`.

## First run

From an elevated or normal PowerShell session as the account that will own the schedule:

```powershell
cd D:\src\milestone\scripts

# 1) Connect interactively (saves profile for later non-interactive runs)
.\Connect-MilestoneVms.ps1 -ShowDialog

# 2) Create tables if missing (also runs automatically inside the export)
.\Initialize-MilestoneSchema.ps1

# 3) Full export → MERGE into MilestoneReports
.\Export-MilestoneInventoryToSql.ps1 -ShowDialog
```

Non-interactive (after a saved VMS profile exists for this user):

```powershell
.\Export-MilestoneInventoryToSql.ps1
```

Optional dry check of settings/path only:

```powershell
.\Export-MilestoneInventoryToSql.ps1 -WhatIf
```

## What gets written

| Table | Source | Key | Behavior |
|---|---|---|---|
| `dbo.Camera` | `Get-VmsCameraReport`, with automatic fallback to `Get-VmsCamera` (+ parent hardware / recording server) when the report cmdlet hits XProtect incompatibilities such as `FillChildren` / `hw.IDRecorder` error 4104 | `CameraId` (VMS GUID) | Parameterized `MERGE` upsert |
| `dbo.Hardware` | `Get-VmsHardware` (+ settings/parent lookups) | `HardwareId` | Parameterized `MERGE` upsert |
| `dbo.ExportRun` | script | identity | One row per run with counts/status |

Fallback rows still populate identity, enablement, hardware, and recorder fields. When `Get-VmsCameraReport` fails (or you force `-CameraSource Camera`), **v1.3.2+** fills recording/storage/retention columns via alternate MilestonePSTools APIs:

| `dbo.Camera` column | Fallback source |
|---|---|
| `RecordKeyframesOnly`, `PrebufferEnabled`, `PrebufferSeconds` | Camera CLR properties from `Get-VmsCamera` |
| `MAC`, `Firmware`, `Model` | `Get-HardwareSetting` (`MacAddress`, `FirmwareVersion`, `DeviceModelName`) |
| Live/recorded codec, resolution, FPS | `Get-VmsCameraStream` (`.Settings` hashtable) — not deprecated `Get-Stream` / `Get-CameraSetting` |
| `RecordingStorageName`, `RecordingPath`, `ExpectedRetentionDays` | `Camera.RecordingStorage` path string → `Get-VmsStorage -ItemPath` + `Get-VmsStorageRetention` |
| `MediaDatabaseBegin`, `MediaDatabaseEnd`, `ActualRetentionDays`, `MeetsRetentionPolicy` | `Get-PlaybackInfo` (toggle with `Export.IncludePlaybackInfo`) |
| `UsedSpaceInGB` | `Get-VideoDeviceStatistics` / `Get-RecorderStatusService2` (toggle with `Export.IncludeUsedSpace`) |
| `IsStarted`, `IsMotionDetected`, `IsRecording`, `IsInOverflow`, `ErrorNotLicensed`, `ErrorNoConnection`, `StatusTime` | `Get-VmsDeviceStatus` (RecorderStatusService2; toggle with `Export.IncludeDeviceStatus`; needs recorder port 7563) |
| `PercentRecordedOneWeek` | Report-only — stays null on the fallback path |

Force the fallback with:

```powershell
.\Export-MilestoneInventoryToSql.ps1 -ShowDialog -ForceCameraCmdlet
```

Script **v1.3.0+** runs a SQL preflight (connect + create/verify tables) and inserts `dbo.ExportRun` **before** VMS collection, so failures still leave an audit row. Prefer:

```powershell
.\Test-MilestoneSqlConnection.ps1
.\Export-MilestoneInventoryToSql.ps1 -ShowDialog -CameraSource Camera
```

Confirm the log shows `script 1.3.5+`, `SQL preflight: PASSED`, `Device-status cache:… via Get-VmsDeviceStatus`, `Sample properties [Get-VmsDeviceStatus]`, and `Camera sample mapped filled/blank` covering `IsStarted`, `IsRecording`, `MAC`, `Firmware`, `PrebufferSeconds`, and `RecordingStorageName`.

Rows not seen in the latest successful collection are marked `IsPresentInLastExport = 0` (configurable via `Export.MarkMissingAsAbsent`). They are **not** hard-deleted.

Hardware passwords are **never** exported. Camera report passwords are not requested (`-IncludePlainTextPasswords` is not used).

## Schedule daily (Task Scheduler)

### Option A — helper script

```powershell
cd D:\src\milestone\scripts
.\Register-DailyExportTask.ps1 -DailyAt '02:30'
# Or as a dedicated account (you will be prompted for the password by Task Scheduler APIs when required):
.\Register-DailyExportTask.ps1 -DailyAt '02:30' -RunAsUser 'DOMAIN\svc_milestone'
```

Test:

```powershell
Start-ScheduledTask -TaskName 'Milestone Inventory Export to SQL'
Get-ScheduledTaskInfo -TaskName 'Milestone Inventory Export to SQL'
```

### Option B — Task Scheduler GUI

1. Create Task → Run whether user is logged on or not (service account recommended).
2. Trigger: Daily at your chosen time.
3. Action: Start a program  
   - Program: `%SystemRoot%\System32\WindowsPowerShell\v1.0\powershell.exe`  
   - Arguments: `-NoProfile -ExecutionPolicy Bypass -File "D:\src\milestone\scripts\Export-MilestoneInventoryToSql.ps1"`  
   - Start in: `D:\src\milestone`
4. Ensure that account has already run `Connect-MilestoneVms.ps1 -ShowDialog` once (or has Credential Manager entries).

Logs are written under `logs\export-yyyyMMdd-HHmmss.log`.

## SQL auth alternative (not preferred)

In `settings.json`:

```json
"SqlServer": {
  "Server": "FOXUSWDMSDB308.corp.fox",
  "Database": "MilestoneReports",
  "IntegratedSecurity": false,
  "Username": "YOUR_SQL_LOGIN"
}
```

Then store the password outside the repo:

```powershell
Install-Module CredentialManager -Scope CurrentUser
New-StoredCredential -Target 'MilestoneReports/SqlAuth' -UserName 'YOUR_SQL_LOGIN' -Password (Read-Host 'SQL password') -Persist LocalMachine
```

You can also apply `sql\001_CreateSchema.sql` with SSMS or:

```powershell
Invoke-Sqlcmd -ServerInstance FOXUSWDMSDB308.corp.fox -Database MilestoneReports -InputFile .\sql\001_CreateSchema.sql -TrustServerCertificate
```

(`SqlServer` PowerShell module optional — the export script applies the same schema via parameterized `SqlClient`.)

## References

- [MilestonePSTools getting started](https://milestonepstools.com/getting-started/)
- [`Get-VmsCameraReport`](https://milestonepstools.com/commands/en-US/Get-VmsCameraReport/)
- [`Get-VmsHardware`](https://milestonepstools.com/commands/en-US/Get-VmsHardware/)
- [`Export-VmsHardware`](https://milestonepstools.com/commands/en-US/Export-VmsHardware/) (CSV/XLSX alternative; this repo loads hardware via `Get-VmsHardware` directly into SQL)
