#Requires -Version 5.1
<#
.SYNOPSIS
  Export Milestone XProtect cameras and hardware into SQL Server (MilestoneReports).

.DESCRIPTION
  Daily-safe inventory sync:
  - Ensures dbo.Camera / dbo.Hardware / dbo.ExportRun exist (idempotent)
  - Reads cameras via Get-VmsCameraReport, with automatic fallback to
    Get-VmsCamera (+ parent hardware / recording-server cmdlets) when the
    report cmdlet fails on older or incompatible XProtect builds
    (e.g. FillChildren / hw.IDRecorder error 4104) or returns no rows
  - Reads hardware via Get-VmsHardware (+ optional settings for MAC/firmware)
  - MERGE/upserts rows with parameterized SqlClient commands
  - Optionally marks rows missing from this run as IsPresentInLastExport = 0

  Destination defaults to AWSCORP-BT8RC7C / MilestoneReports with Windows auth.
  Never writes to XProtect's own SQL databases.

.EXAMPLE
  .\Export-MilestoneInventoryToSql.ps1 -ShowDialog

.EXAMPLE
  .\Export-MilestoneInventoryToSql.ps1 -ForceCameraCmdlet
#>
[CmdletBinding()]
param(
    [string]$SettingsPath,
    [switch]$ShowDialog,
    [switch]$SkipConnect,
    [switch]$ForceCameraCmdlet,
    [switch]$WhatIf
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$ScriptVersion = '1.1.1'

Import-Module (Join-Path $PSScriptRoot 'MilestoneSql.psm1') -Force

function Write-ExportLog {
    param([string]$Message, [string]$Level = 'INFO')
    $line = '{0:u} [{1}] {2}' -f (Get-Date).ToUniversalTime(), $Level, $Message
    Write-Host $line
    if ($script:LogFile) {
        Add-Content -LiteralPath $script:LogFile -Value $line -Encoding UTF8
    }
}

function Assert-MilestonePSTools {
    if (-not (Get-Module -ListAvailable -Name MilestonePSTools)) {
        throw 'MilestonePSTools is not installed. Run: Install-Module MilestonePSTools -Scope CurrentUser'
    }
    Import-Module MilestonePSTools -ErrorAction Stop
}

function Get-PropertyValue {
    param($Object, [string]$Name)
    if ($null -eq $Object) { return $null }
    $prop = $Object.PSObject.Properties[$Name]
    if ($prop) { return $prop.Value }
    return $null
}

function Resolve-VmsGuid {
    <#
      ConfigurationItem objects can expose Id as Guid and/or as a path string like Camera[guid].
    #>
    param($Value)
    if ($null -eq $Value -or $Value -eq '') { return $null }
    if ($Value -is [guid]) { return [guid]$Value }

    $text = [string]$Value
    try {
        return [guid]$text
    }
    catch {
        # continue
    }

    if ($text -match '\[([0-9a-fA-F]{8}-(?:[0-9a-fA-F]{4}-){3}[0-9a-fA-F]{12})\]') {
        return [guid]$Matches[1]
    }
    if ($text -match '([0-9a-fA-F]{8}-(?:[0-9a-fA-F]{4}-){3}[0-9a-fA-F]{12})') {
        return [guid]$Matches[1]
    }
    return $null
}

function Get-RowObjectGuid {
    param(
        $Object,
        [string[]]$PropertyNames = @('Id', 'CameraId', 'HardwareId')
    )
    if ($null -eq $Object) { return $null }

    # Nested array from a bad return path — not a camera row.
    if ($Object -is [System.Array]) { return $null }

    foreach ($name in $PropertyNames) {
        $guid = Resolve-VmsGuid (Get-PropertyValue $Object $name)
        if ($guid) { return $guid }
    }

    # Prefer direct member access; PowerShell may bind the Guid Id overload.
    try {
        $guid = Resolve-VmsGuid $Object.Id
        if ($guid) { return $guid }
    }
    catch {
        # ignore
    }

    $fqid = Get-PropertyValue $Object 'FQID'
    if ($fqid) {
        $guid = Resolve-VmsGuid (Get-PropertyValue $fqid 'ObjectId')
        if ($guid) { return $guid }
        try {
            $guid = Resolve-VmsGuid $fqid.ObjectId
            if ($guid) { return $guid }
        }
        catch {
            # ignore
        }
    }

    # Only accept Path values that look like ConfigurationItem paths (avoid wrong parent GUIDs).
    $path = Get-PropertyValue $Object 'Path'
    if ($path -and $path -match '^(Camera|Hardware|RecordingServer)\[') {
        $guid = Resolve-VmsGuid $path
        if ($guid) { return $guid }
    }

    return $null
}

function ConvertTo-FlatObjectArray {
    <#
      Flatten one level of accidental nesting from pipeline return quirks.
      Returns object[] without going through the pipeline (avoids unwrap bugs).
    #>
    param($InputObject)

    $list = New-Object System.Collections.Generic.List[object]
    foreach ($item in @($InputObject)) {
        if ($null -eq $item) { continue }
        if (($item -is [System.Array] -or ($item -is [System.Collections.IList])) -and -not ($item -is [string]) -and -not ($item -is [System.Collections.IDictionary])) {
            # Nested array of rows (the v1.1.0 Write-Output -NoEnumerate bug).
            if ($item.Count -gt 0 -and $null -ne (Get-PropertyValue $item[0] 'Id')) {
                foreach ($child in $item) {
                    if ($null -ne $child) { [void]$list.Add($child) }
                }
                continue
            }
        }
        [void]$list.Add($item)
    }
    return $list.ToArray()
}

function Test-IsCameraReportIncompatibleError {
    param(
        [Parameter(Mandatory)]
        [System.Management.Automation.ErrorRecord]$ErrorRecord
    )

    $parts = New-Object System.Collections.Generic.List[string]
    $ex = $ErrorRecord.Exception
    while ($ex) {
        [void]$parts.Add([string]$ex.Message)
        $ex = $ex.InnerException
    }
    if ($ErrorRecord.ErrorDetails -and $ErrorRecord.ErrorDetails.Message) {
        [void]$parts.Add([string]$ErrorRecord.ErrorDetails.Message)
    }

    $text = ($parts -join ' ')
    return [bool]($text -match 'FillChildren|IDRecorder|error code\s*4104|multi-part identifier')
}

function New-CameraInventoryRow {
    param(
        $Camera,
        $Hardware,
        $Recorder,
        $HardwareSettings
    )

    $mac = $null
    $firmware = $null
    if ($HardwareSettings) {
        $mac = Get-PropertyValue $HardwareSettings 'MACAddress'
        if (-not $mac) { $mac = Get-PropertyValue $HardwareSettings 'MacAddress' }
        $firmware = Get-PropertyValue $HardwareSettings 'Firmware'
        if (-not $firmware) { $firmware = Get-PropertyValue $HardwareSettings 'FirmwareVersion' }
    }

    $recorderUri = $null
    if ($Recorder) {
        $recorderUri = Get-PropertyValue $Recorder 'WebServerUri'
        if (-not $recorderUri) { $recorderUri = Get-PropertyValue $Recorder 'Uri' }
    }

    $cameraId = Get-RowObjectGuid -Object $Camera -PropertyNames @('Id', 'CameraId')

    return [pscustomobject]@{
        Id                           = $cameraId
        Name                         = Get-PropertyValue $Camera 'Name'
        Channel                      = Get-PropertyValue $Camera 'Channel'
        Enabled                      = Get-PropertyValue $Camera 'Enabled'
        State                        = Get-PropertyValue $Camera 'State'
        LastModified                 = Get-PropertyValue $Camera 'LastModified'
        IsStarted                    = $null
        IsMotionDetected             = $null
        IsRecording                  = $null
        IsInOverflow                 = $null
        ErrorNotLicensed             = $null
        ErrorNoConnection            = $null
        StatusTime                   = $null
        GpsCoordinates               = Get-PropertyValue $Camera 'GpsCoordinates'
        HardwareName                 = if ($Hardware) { Get-PropertyValue $Hardware 'Name' } else { $null }
        HardwareId                   = if ($Hardware) { Get-RowObjectGuid -Object $Hardware -PropertyNames @('Id', 'HardwareId') } else { $null }
        Model                        = if ($Hardware) { Get-PropertyValue $Hardware 'Model' } else { $null }
        Address                      = if ($Hardware) { Get-PropertyValue $Hardware 'Address' } else { $null }
        MAC                          = $mac
        Firmware                     = $firmware
        DriverFamily                 = if ($Hardware) { Get-PropertyValue $Hardware 'DriverFamily' } else { $null }
        Driver                       = if ($Hardware) {
            $driver = Get-PropertyValue $Hardware 'DriverName'
            if (-not $driver) { $driver = Get-PropertyValue $Hardware 'Driver' }
            $driver
        } else { $null }
        RecorderName                 = if ($Recorder) { Get-PropertyValue $Recorder 'Name' } else { $null }
        RecorderUri                  = $recorderUri
        RecorderId                   = if ($Recorder) { Get-RowObjectGuid -Object $Recorder -PropertyNames @('Id', 'RecorderId') } else { $null }
        LiveStream                   = $null
        LiveStreamMode               = $null
        ConfiguredLiveResolution     = $null
        ConfiguredLiveCodec          = $null
        ConfiguredLiveFPS            = $null
        RecordedStream               = $null
        RecordedStreamMode           = $null
        ConfiguredRecordedResolution = $null
        ConfiguredRecordedCodec      = $null
        ConfiguredRecordedFPS        = $null
        RecordingEnabled             = Get-PropertyValue $Camera 'RecordingEnabled'
        RecordKeyframesOnly          = $null
        PrebufferEnabled             = $null
        PrebufferSeconds             = $null
        RecordingStorageName         = $null
        RecordingPath                = $null
        ExpectedRetentionDays        = $null
        PercentRecordedOneWeek       = $null
        MediaDatabaseBegin           = $null
        MediaDatabaseEnd             = $null
        UsedSpaceInGB                = $null
        ActualRetentionDays          = $null
        MeetsRetentionPolicy         = $null
        MotionEnabled                = $null
        PrivacyMaskEnabled           = $null
    }
}

function Get-CameraRowsFromVmsCamera {
    <#
      Build dbo.Camera-compatible rows without Get-VmsCameraReport.
      Walks RecordingServer → Hardware → Camera when possible; falls back to a flat Get-VmsCamera pass.
    #>
    param(
        [Parameter(Mandatory)]
        [string]$EnableFilter
    )

    $rows = New-Object System.Collections.Generic.List[object]

    $recorders = @()
    try {
        $recorders = @(Get-VmsRecordingServer -ErrorAction Stop)
    }
    catch {
        Write-ExportLog ("Get-VmsRecordingServer failed ({0}); using flat Get-VmsCamera." -f $_.Exception.Message) -Level 'WARN'
    }

    foreach ($recorder in $recorders) {
        $hardwareList = @()
        try {
            $hardwareList = @($recorder | Get-VmsHardware -EnableFilter $EnableFilter -ErrorAction Stop)
        }
        catch {
            try {
                $hardwareList = @(Get-VmsHardware -RecordingServer $recorder -EnableFilter $EnableFilter -ErrorAction Stop)
            }
            catch {
                Write-ExportLog ("Hardware lookup failed for recorder '{0}': {1}" -f $recorder.Name, $_.Exception.Message) -Level 'WARN'
                continue
            }
        }

        foreach ($hw in $hardwareList) {
            $hwSettings = $null
            try {
                $hwSettings = $hw | Get-HardwareSetting -ErrorAction Stop
            }
            catch {
                # optional
            }

            $camerasOnHw = @()
            try {
                $camerasOnHw = @($hw | Get-VmsCamera -EnableFilter $EnableFilter -ErrorAction Stop)
            }
            catch {
                try {
                    $camerasOnHw = @(Get-VmsCamera -Hardware $hw -EnableFilter $EnableFilter -ErrorAction Stop)
                }
                catch {
                    Write-ExportLog ("Camera lookup failed for hardware '{0}': {1}" -f $hw.Name, $_.Exception.Message) -Level 'WARN'
                    continue
                }
            }

            foreach ($cam in $camerasOnHw) {
                [void]$rows.Add((New-CameraInventoryRow -Camera $cam -Hardware $hw -Recorder $recorder -HardwareSettings $hwSettings))
            }
        }
    }

    if ($rows.Count -eq 0) {
        Write-ExportLog 'Hierarchical camera walk returned 0 rows; trying Get-VmsCamera -EnableFilter...' -Level 'WARN'
        foreach ($cam in @(Get-VmsCamera -EnableFilter $EnableFilter -ErrorAction Stop)) {
            $hw = $null
            $recorder = $null
            $hwSettings = $null
            try { $hw = $cam | Get-VmsParentItem -ErrorAction Stop } catch { }
            if ($hw) {
                try { $recorder = $hw | Get-VmsParentItem -ErrorAction Stop } catch { }
                try { $hwSettings = $hw | Get-HardwareSetting -ErrorAction Stop } catch { }
            }
            [void]$rows.Add((New-CameraInventoryRow -Camera $cam -Hardware $hw -Recorder $recorder -HardwareSettings $hwSettings))
        }
    }

    # Unary comma prevents PowerShell from enumerating the List into the pipeline
    # (otherwise `$x = Get-CameraRowsFromVmsCamera` would keep only the last camera).
    return , $rows
}

function Get-CameraInventoryRows {
    param(
        [Parameter(Mandatory)]
        [string]$EnableFilter,
        [bool]$IncludeRetentionInfo,
        [bool]$IncludeRecordingStats,
        [bool]$ForceCameraCmdlet
    )

    # Always assign through $script:CameraInventoryRows to avoid pipeline array unwrap bugs
    # (v1.1.0 used Write-Output -NoEnumerate, which nested the array and caused 0 dbo.Camera MERGEs).
    $script:CameraInventoryRows = New-Object System.Collections.Generic.List[object]
    $script:CameraInventorySource = 'none'

    if ($ForceCameraCmdlet) {
        Write-ExportLog "Collecting cameras via Get-VmsCamera fallback (-ForceCameraCmdlet, EnableFilter=$EnableFilter)..."
        $fallbackRows = Get-CameraRowsFromVmsCamera -EnableFilter $EnableFilter
        foreach ($row in $fallbackRows) { [void]$script:CameraInventoryRows.Add($row) }
        $script:CameraInventorySource = 'Get-VmsCamera (-ForceCameraCmdlet)'
        Write-ExportLog "Camera source: $($script:CameraInventorySource)"
        return
    }

    Write-ExportLog "Collecting cameras (Get-VmsCameraReport, EnableFilter=$EnableFilter)..."
    $cameraParams = @{ EnableFilter = $EnableFilter }
    if ($IncludeRetentionInfo) { $cameraParams['IncludeRetentionInfo'] = $true }
    if ($IncludeRecordingStats) { $cameraParams['IncludeRecordingStats'] = $true }

    try {
        $reportRows = @(Get-VmsCameraReport @cameraParams -ErrorAction Stop)
        if ($reportRows.Count -eq 0) {
            Write-ExportLog 'Get-VmsCameraReport returned 0 rows; trying Get-VmsCamera fallback...' -Level 'WARN'
            $fallbackRows = Get-CameraRowsFromVmsCamera -EnableFilter $EnableFilter
            if ($fallbackRows.Count -gt 0) {
                foreach ($row in $fallbackRows) { [void]$script:CameraInventoryRows.Add($row) }
                $script:CameraInventorySource = 'Get-VmsCamera (empty-report fallback)'
                Write-ExportLog "Camera source: $($script:CameraInventorySource)"
                return
            }
        }

        foreach ($row in $reportRows) { [void]$script:CameraInventoryRows.Add($row) }
        $script:CameraInventorySource = 'Get-VmsCameraReport'
        Write-ExportLog "Camera source: $($script:CameraInventorySource)"
        return
    }
    catch {
        $compatible = Test-IsCameraReportIncompatibleError -ErrorRecord $_
        Write-ExportLog ("Get-VmsCameraReport failed ({0}); attempting Get-VmsCamera fallback." -f $_.Exception.Message) -Level 'WARN'
        $fallbackRows = Get-CameraRowsFromVmsCamera -EnableFilter $EnableFilter
        foreach ($row in $fallbackRows) { [void]$script:CameraInventoryRows.Add($row) }
        $script:CameraInventorySource = 'Get-VmsCamera (error fallback)'
        Write-ExportLog "Camera source: $($script:CameraInventorySource); fallback rows=$($script:CameraInventoryRows.Count)"

        if ($script:CameraInventoryRows.Count -eq 0 -and -not $compatible) {
            throw
        }
    }
}

function Merge-CameraRow {
    param(
        $Connection,
        $Transaction,
        $Row,
        [long]$ExportRunId,
        [datetime]$SeenUtc
    )

    $cameraId = Get-RowObjectGuid -Object $Row -PropertyNames @('Id', 'CameraId')
    if (-not $cameraId) {
        $rowName = ConvertTo-SqlString (Get-PropertyValue $Row 'Name') 128
        Write-ExportLog ("Skipping camera MERGE; no usable CameraId (Name='$rowName').") -Level 'WARN'
        return 0
    }

    $sql = @'
MERGE dbo.Camera AS t
USING (SELECT @CameraId AS CameraId) AS s
ON t.CameraId = s.CameraId
WHEN MATCHED THEN UPDATE SET
    Name = @Name,
    Channel = @Channel,
    Enabled = @Enabled,
    State = @State,
    LastModified = @LastModified,
    IsStarted = @IsStarted,
    IsMotionDetected = @IsMotionDetected,
    IsRecording = @IsRecording,
    IsInOverflow = @IsInOverflow,
    ErrorNotLicensed = @ErrorNotLicensed,
    ErrorNoConnection = @ErrorNoConnection,
    StatusTime = @StatusTime,
    GpsCoordinates = @GpsCoordinates,
    HardwareName = @HardwareName,
    HardwareId = @HardwareId,
    Model = @Model,
    Address = @Address,
    MAC = @MAC,
    Firmware = @Firmware,
    DriverFamily = @DriverFamily,
    Driver = @Driver,
    RecorderName = @RecorderName,
    RecorderUri = @RecorderUri,
    RecorderId = @RecorderId,
    LiveStream = @LiveStream,
    LiveStreamMode = @LiveStreamMode,
    ConfiguredLiveResolution = @ConfiguredLiveResolution,
    ConfiguredLiveCodec = @ConfiguredLiveCodec,
    ConfiguredLiveFPS = @ConfiguredLiveFPS,
    RecordedStream = @RecordedStream,
    RecordedStreamMode = @RecordedStreamMode,
    ConfiguredRecordedResolution = @ConfiguredRecordedResolution,
    ConfiguredRecordedCodec = @ConfiguredRecordedCodec,
    ConfiguredRecordedFPS = @ConfiguredRecordedFPS,
    RecordingEnabled = @RecordingEnabled,
    RecordKeyframesOnly = @RecordKeyframesOnly,
    PrebufferEnabled = @PrebufferEnabled,
    PrebufferSeconds = @PrebufferSeconds,
    RecordingStorageName = @RecordingStorageName,
    RecordingPath = @RecordingPath,
    ExpectedRetentionDays = @ExpectedRetentionDays,
    PercentRecordedOneWeek = @PercentRecordedOneWeek,
    MediaDatabaseBegin = @MediaDatabaseBegin,
    MediaDatabaseEnd = @MediaDatabaseEnd,
    UsedSpaceInGB = @UsedSpaceInGB,
    ActualRetentionDays = @ActualRetentionDays,
    MeetsRetentionPolicy = @MeetsRetentionPolicy,
    MotionEnabled = @MotionEnabled,
    PrivacyMaskEnabled = @PrivacyMaskEnabled,
    IsPresentInLastExport = 1,
    LastSeenUtc = @LastSeenUtc,
    LastExportRunId = @LastExportRunId
WHEN NOT MATCHED THEN INSERT (
    CameraId, Name, Channel, Enabled, State, LastModified,
    IsStarted, IsMotionDetected, IsRecording, IsInOverflow, ErrorNotLicensed, ErrorNoConnection, StatusTime,
    GpsCoordinates, HardwareName, HardwareId, Model, Address, MAC, Firmware, DriverFamily, Driver,
    RecorderName, RecorderUri, RecorderId,
    LiveStream, LiveStreamMode, ConfiguredLiveResolution, ConfiguredLiveCodec, ConfiguredLiveFPS,
    RecordedStream, RecordedStreamMode, ConfiguredRecordedResolution, ConfiguredRecordedCodec, ConfiguredRecordedFPS,
    RecordingEnabled, RecordKeyframesOnly, PrebufferEnabled, PrebufferSeconds, RecordingStorageName, RecordingPath,
    ExpectedRetentionDays, PercentRecordedOneWeek, MediaDatabaseBegin, MediaDatabaseEnd, UsedSpaceInGB,
    ActualRetentionDays, MeetsRetentionPolicy, MotionEnabled, PrivacyMaskEnabled,
    IsPresentInLastExport, FirstSeenUtc, LastSeenUtc, LastExportRunId
) VALUES (
    @CameraId, @Name, @Channel, @Enabled, @State, @LastModified,
    @IsStarted, @IsMotionDetected, @IsRecording, @IsInOverflow, @ErrorNotLicensed, @ErrorNoConnection, @StatusTime,
    @GpsCoordinates, @HardwareName, @HardwareId, @Model, @Address, @MAC, @Firmware, @DriverFamily, @Driver,
    @RecorderName, @RecorderUri, @RecorderId,
    @LiveStream, @LiveStreamMode, @ConfiguredLiveResolution, @ConfiguredLiveCodec, @ConfiguredLiveFPS,
    @RecordedStream, @RecordedStreamMode, @ConfiguredRecordedResolution, @ConfiguredRecordedCodec, @ConfiguredRecordedFPS,
    @RecordingEnabled, @RecordKeyframesOnly, @PrebufferEnabled, @PrebufferSeconds, @RecordingStorageName, @RecordingPath,
    @ExpectedRetentionDays, @PercentRecordedOneWeek, @MediaDatabaseBegin, @MediaDatabaseEnd, @UsedSpaceInGB,
    @ActualRetentionDays, @MeetsRetentionPolicy, @MotionEnabled, @PrivacyMaskEnabled,
    1, @LastSeenUtc, @LastSeenUtc, @LastExportRunId
);
'@

    $params = @{
        '@CameraId'                     = $cameraId
        '@Name'                         = ConvertTo-SqlString (Get-PropertyValue $Row 'Name') 512
        '@Channel'                      = ConvertTo-SqlInt (Get-PropertyValue $Row 'Channel')
        '@Enabled'                      = ConvertTo-SqlBit (Get-PropertyValue $Row 'Enabled')
        '@State'                        = ConvertTo-SqlString (Get-PropertyValue $Row 'State') 128
        '@LastModified'                 = ConvertTo-SqlDateTime (Get-PropertyValue $Row 'LastModified')
        '@IsStarted'                    = ConvertTo-SqlBit (Get-PropertyValue $Row 'IsStarted')
        '@IsMotionDetected'             = ConvertTo-SqlBit (Get-PropertyValue $Row 'IsMotionDetected')
        '@IsRecording'                  = ConvertTo-SqlBit (Get-PropertyValue $Row 'IsRecording')
        '@IsInOverflow'                 = ConvertTo-SqlBit (Get-PropertyValue $Row 'IsInOverflow')
        '@ErrorNotLicensed'             = ConvertTo-SqlBit (Get-PropertyValue $Row 'ErrorNotLicensed')
        '@ErrorNoConnection'            = ConvertTo-SqlBit (Get-PropertyValue $Row 'ErrorNoConnection')
        '@StatusTime'                   = ConvertTo-SqlDateTime (Get-PropertyValue $Row 'StatusTime')
        '@GpsCoordinates'               = ConvertTo-SqlString (Get-PropertyValue $Row 'GpsCoordinates') 128
        '@HardwareName'                 = ConvertTo-SqlString (Get-PropertyValue $Row 'HardwareName') 512
        '@HardwareId'                   = (Resolve-VmsGuid (Get-PropertyValue $Row 'HardwareId'))
        '@Model'                        = ConvertTo-SqlString (Get-PropertyValue $Row 'Model') 256
        '@Address'                      = ConvertTo-SqlString (Get-PropertyValue $Row 'Address') 1024
        '@MAC'                          = ConvertTo-SqlString (Get-PropertyValue $Row 'MAC') 64
        '@Firmware'                     = ConvertTo-SqlString (Get-PropertyValue $Row 'Firmware') 256
        '@DriverFamily'                 = ConvertTo-SqlString (Get-PropertyValue $Row 'DriverFamily') 256
        '@Driver'                       = ConvertTo-SqlString (Get-PropertyValue $Row 'Driver') 256
        '@RecorderName'                 = ConvertTo-SqlString (Get-PropertyValue $Row 'RecorderName') 512
        '@RecorderUri'                  = ConvertTo-SqlString (Get-PropertyValue $Row 'RecorderUri') 1024
        '@RecorderId'                   = (Resolve-VmsGuid (Get-PropertyValue $Row 'RecorderId'))
        '@LiveStream'                   = ConvertTo-SqlString (Get-PropertyValue $Row 'LiveStream') 256
        '@LiveStreamMode'               = ConvertTo-SqlString (Get-PropertyValue $Row 'LiveStreamMode') 64
        '@ConfiguredLiveResolution'     = ConvertTo-SqlString (Get-PropertyValue $Row 'ConfiguredLiveResolution') 64
        '@ConfiguredLiveCodec'          = ConvertTo-SqlString (Get-PropertyValue $Row 'ConfiguredLiveCodec') 64
        '@ConfiguredLiveFPS'            = ConvertTo-SqlString (Get-PropertyValue $Row 'ConfiguredLiveFPS') 64
        '@RecordedStream'               = ConvertTo-SqlString (Get-PropertyValue $Row 'RecordedStream') 256
        '@RecordedStreamMode'           = ConvertTo-SqlString (Get-PropertyValue $Row 'RecordedStreamMode') 64
        '@ConfiguredRecordedResolution' = ConvertTo-SqlString (Get-PropertyValue $Row 'ConfiguredRecordedResolution') 64
        '@ConfiguredRecordedCodec'      = ConvertTo-SqlString (Get-PropertyValue $Row 'ConfiguredRecordedCodec') 64
        '@ConfiguredRecordedFPS'        = ConvertTo-SqlString (Get-PropertyValue $Row 'ConfiguredRecordedFPS') 64
        '@RecordingEnabled'             = ConvertTo-SqlBit (Get-PropertyValue $Row 'RecordingEnabled')
        '@RecordKeyframesOnly'          = ConvertTo-SqlBit (Get-PropertyValue $Row 'RecordKeyframesOnly')
        '@PrebufferEnabled'             = ConvertTo-SqlBit (Get-PropertyValue $Row 'PrebufferEnabled')
        '@PrebufferSeconds'             = ConvertTo-SqlInt (Get-PropertyValue $Row 'PrebufferSeconds')
        '@RecordingStorageName'         = ConvertTo-SqlString (Get-PropertyValue $Row 'RecordingStorageName') 512
        '@RecordingPath'                = ConvertTo-SqlString (Get-PropertyValue $Row 'RecordingPath') 1024
        '@ExpectedRetentionDays'        = ConvertTo-SqlInt (Get-PropertyValue $Row 'ExpectedRetentionDays')
        '@PercentRecordedOneWeek'       = ConvertTo-SqlFloat (Get-PropertyValue $Row 'PercentRecordedOneWeek')
        '@MediaDatabaseBegin'           = ConvertTo-SqlDateTime (Get-PropertyValue $Row 'MediaDatabaseBegin')
        '@MediaDatabaseEnd'             = ConvertTo-SqlDateTime (Get-PropertyValue $Row 'MediaDatabaseEnd')
        '@UsedSpaceInGB'                = ConvertTo-SqlFloat (Get-PropertyValue $Row 'UsedSpaceInGB')
        '@ActualRetentionDays'          = ConvertTo-SqlFloat (Get-PropertyValue $Row 'ActualRetentionDays')
        '@MeetsRetentionPolicy'         = ConvertTo-SqlBit (Get-PropertyValue $Row 'MeetsRetentionPolicy')
        '@MotionEnabled'                = ConvertTo-SqlBit (Get-PropertyValue $Row 'MotionEnabled')
        '@PrivacyMaskEnabled'           = ConvertTo-SqlBit (Get-PropertyValue $Row 'PrivacyMaskEnabled')
        '@LastSeenUtc'                  = $SeenUtc
        '@LastExportRunId'              = $ExportRunId
    }

    return Invoke-MilestoneSqlNonQuery -Connection $Connection -Transaction $Transaction -CommandText $sql -Parameters $params
}

function Merge-HardwareRow {
    param(
        $Connection,
        $Transaction,
        $Row,
        [long]$ExportRunId,
        [datetime]$SeenUtc
    )

    $hardwareId = Get-RowObjectGuid -Object $Row -PropertyNames @('Id', 'HardwareId')
    if (-not $hardwareId) {
        $rowName = ConvertTo-SqlString (Get-PropertyValue $Row 'Name') 128
        Write-ExportLog ("Skipping hardware MERGE; no usable HardwareId (Name='$rowName').") -Level 'WARN'
        return 0
    }

    $address = ConvertTo-SqlString (Get-PropertyValue $Row 'Address') 1024
    $addressHost = $null
    if ($address) {
        try { $addressHost = ([uri]$address).Host } catch { $addressHost = $null }
    }

    $sql = @'
MERGE dbo.Hardware AS t
USING (SELECT @HardwareId AS HardwareId) AS s
ON t.HardwareId = s.HardwareId
WHEN MATCHED THEN UPDATE SET
    Name = @Name,
    Description = @Description,
    Enabled = @Enabled,
    Address = @Address,
    AddressHost = @AddressHost,
    Model = @Model,
    Username = @Username,
    MACAddress = @MACAddress,
    Firmware = @Firmware,
    DriverNumber = @DriverNumber,
    DriverName = @DriverName,
    RecordingServerName = @RecordingServerName,
    RecordingServerId = @RecordingServerId,
    IsPresentInLastExport = 1,
    LastSeenUtc = @LastSeenUtc,
    LastExportRunId = @LastExportRunId
WHEN NOT MATCHED THEN INSERT (
    HardwareId, Name, Description, Enabled, Address, AddressHost, Model, Username,
    MACAddress, Firmware, DriverNumber, DriverName, RecordingServerName, RecordingServerId,
    IsPresentInLastExport, FirstSeenUtc, LastSeenUtc, LastExportRunId
) VALUES (
    @HardwareId, @Name, @Description, @Enabled, @Address, @AddressHost, @Model, @Username,
    @MACAddress, @Firmware, @DriverNumber, @DriverName, @RecordingServerName, @RecordingServerId,
    1, @LastSeenUtc, @LastSeenUtc, @LastExportRunId
);
'@

    $params = @{
        '@HardwareId'          = $hardwareId
        '@Name'                = ConvertTo-SqlString (Get-PropertyValue $Row 'Name') 512
        '@Description'         = ConvertTo-SqlString (Get-PropertyValue $Row 'Description') 1024
        '@Enabled'             = ConvertTo-SqlBit (Get-PropertyValue $Row 'Enabled')
        '@Address'             = $address
        '@AddressHost'         = ConvertTo-SqlString $addressHost 256
        '@Model'               = ConvertTo-SqlString (Get-PropertyValue $Row 'Model') 256
        '@Username'            = ConvertTo-SqlString (Get-PropertyValue $Row 'Username') 256
        '@MACAddress'          = ConvertTo-SqlString (Get-PropertyValue $Row 'MACAddress') 64
        '@Firmware'            = ConvertTo-SqlString (Get-PropertyValue $Row 'Firmware') 256
        '@DriverNumber'        = ConvertTo-SqlInt (Get-PropertyValue $Row 'DriverNumber')
        '@DriverName'          = ConvertTo-SqlString (Get-PropertyValue $Row 'DriverName') 256
        '@RecordingServerName' = ConvertTo-SqlString (Get-PropertyValue $Row 'RecordingServerName') 512
        '@RecordingServerId'   = (Resolve-VmsGuid (Get-PropertyValue $Row 'RecordingServerId'))
        '@LastSeenUtc'         = $SeenUtc
        '@LastExportRunId'     = $ExportRunId
    }

    return Invoke-MilestoneSqlNonQuery -Connection $Connection -Transaction $Transaction -CommandText $sql -Parameters $params
}

# --- main ---
$script:LogFile = $null
$root = Get-MilestoneRepoRoot
$settings = Get-MilestoneSettings -Path $SettingsPath
$export = $settings.Export

$logDirRelative = if ($export -and $export.LogDirectory) { [string]$export.LogDirectory } else { 'logs' }
$logDir = if ([System.IO.Path]::IsPathRooted($logDirRelative)) { $logDirRelative } else { Join-Path $root $logDirRelative }
if (-not (Test-Path -LiteralPath $logDir)) {
    New-Item -ItemType Directory -Path $logDir -Force | Out-Null
}
$script:LogFile = Join-Path $logDir ("export-{0:yyyyMMdd-HHmmss}.log" -f (Get-Date))

Write-ExportLog "Milestone inventory export starting (script $ScriptVersion)"
Write-ExportLog "Repo root: $root"

Assert-MilestonePSTools

$connectionString = Get-MilestoneSqlConnectionString -Settings $settings
$serverName = [string]$settings.SqlServer.Server
$dbName = [string]$settings.SqlServer.Database
Write-ExportLog "SQL target: $serverName / $dbName (reporting DB only)"

if ($serverName -match '(?i)Surveillance|XProtect' -or $dbName -match '(?i)^Surveillance') {
    throw "Refusing to write to suspected XProtect database '$serverName/$dbName'. Use MilestoneReports (or another dedicated reporting DB)."
}

if ($WhatIf) {
    Write-ExportLog 'WhatIf: would initialize schema and export cameras/hardware.' -Level 'WHATIF'
    return
}

Write-ExportLog 'Ensuring schema exists...'
Initialize-MilestoneSchema -ConnectionString $connectionString

if (-not $SkipConnect) {
    $connectScript = Join-Path $PSScriptRoot 'Connect-MilestoneVms.ps1'
    if ($ShowDialog) {
        & $connectScript -SettingsPath $SettingsPath -ShowDialog
    }
    else {
        & $connectScript -SettingsPath $SettingsPath
    }
}

$enableFilter = if ($export -and $export.EnableFilter) { [string]$export.EnableFilter } else { 'All' }
$includeRetention = ($export -and $export.IncludeRetentionInfo)
$includeRecordingStats = ($export -and $export.IncludeRecordingStats)
$markMissing = if ($export -and $null -ne $export.MarkMissingAsAbsent) { [bool]$export.MarkMissingAsAbsent } else { $true }

$script:CameraInventoryRows = $null
$script:CameraInventorySource = 'none'
Get-CameraInventoryRows `
    -EnableFilter $enableFilter `
    -IncludeRetentionInfo ([bool]$includeRetention) `
    -IncludeRecordingStats ([bool]$includeRecordingStats) `
    -ForceCameraCmdlet:$ForceCameraCmdlet | Out-Null

$cameras = @($script:CameraInventoryRows)
# Defense in depth against a nested array from older return patterns.
if ($cameras.Count -eq 1 -and ($cameras[0] -is [System.Array] -or $cameras[0] -is [System.Collections.IList]) -and -not ($cameras[0] -is [string])) {
    Write-ExportLog 'Flattening nested camera array from inventory collector.' -Level 'WARN'
    $cameras = @(ConvertTo-FlatObjectArray -InputObject $cameras)
}

Write-ExportLog ("Cameras returned: {0} (source={1})" -f $cameras.Count, $script:CameraInventorySource)
if ($cameras.Count -gt 0) {
    $sample = $cameras[0]
    Write-ExportLog ("Camera sample: Name='{0}' Id='{1}'" -f `
        (ConvertTo-SqlString (Get-PropertyValue $sample 'Name') 128), `
        (Get-RowObjectGuid -Object $sample -PropertyNames @('Id', 'CameraId')))
}

Write-ExportLog "Collecting hardware (Get-VmsHardware, EnableFilter=$enableFilter)..."
$hardwareItems = @(Get-VmsHardware -EnableFilter $enableFilter)
$hardwareRows = foreach ($hw in $hardwareItems) {
    $mac = $null
    $firmware = $null
    try {
        $hwSettings = $hw | Get-HardwareSetting -ErrorAction Stop
        $mac = Get-PropertyValue $hwSettings 'MACAddress'
        if (-not $mac) { $mac = Get-PropertyValue $hwSettings 'MacAddress' }
        $firmware = Get-PropertyValue $hwSettings 'Firmware'
        if (-not $firmware) { $firmware = Get-PropertyValue $hwSettings 'FirmwareVersion' }
    }
    catch {
        # Settings may be unavailable for some drivers; continue with core properties.
    }

    $parentName = $null
    $parentId = $null
    try {
        $parent = $hw | Get-VmsParentItem -ErrorAction Stop
        $parentName = Get-PropertyValue $parent 'Name'
        $parentId = Get-PropertyValue $parent 'Id'
    }
    catch {
        # Parent recording server lookup is best-effort.
    }

    [pscustomobject]@{
        Id                   = Get-RowObjectGuid -Object $hw -PropertyNames @('Id', 'HardwareId')
        Name                 = $hw.Name
        Description          = Get-PropertyValue $hw 'Description'
        Enabled              = Get-PropertyValue $hw 'Enabled'
        Address              = Get-PropertyValue $hw 'Address'
        Model                = Get-PropertyValue $hw 'Model'
        Username             = Get-PropertyValue $hw 'Username'
        MACAddress           = $mac
        Firmware             = $firmware
        DriverNumber         = Get-PropertyValue $hw 'DriverNumber'
        DriverName           = Get-PropertyValue $hw 'DriverName'
        RecordingServerName  = $parentName
        RecordingServerId    = Resolve-VmsGuid $parentId
    }
}
Write-ExportLog ("Hardware returned: {0}" -f @($hardwareRows).Count)

$seenUtc = (Get-Date).ToUniversalTime()
$conn = New-MilestoneSqlConnection -ConnectionString $connectionString
$exportRunId = $null
$cameraUpserts = 0
$cameraSkipped = 0
$hardwareUpserts = 0
$hardwareSkipped = 0
$camerasAbsent = 0
$hardwareAbsent = 0

try {
    $exportRunId = [long](Invoke-MilestoneSqlScalar -Connection $conn -CommandText @'
INSERT INTO dbo.ExportRun (StartedUtc, Status, HostName, ScriptVersion)
OUTPUT INSERTED.ExportRunId
VALUES (@StartedUtc, @Status, @HostName, @ScriptVersion);
'@ -Parameters @{
        '@StartedUtc'    = $seenUtc
        '@Status'        = 'Running'
        '@HostName'      = $env:COMPUTERNAME
        '@ScriptVersion' = $ScriptVersion
    })

    Write-ExportLog "ExportRunId=$exportRunId"

    $tx = $conn.BeginTransaction()
    try {
        foreach ($cam in $cameras) {
            $merged = [int](Merge-CameraRow -Connection $conn -Transaction $tx -Row $cam -ExportRunId $exportRunId -SeenUtc $seenUtc)
            if ($merged -gt 0) {
                $cameraUpserts += $merged
            }
            else {
                $cameraSkipped++
            }
        }

        foreach ($hw in $hardwareRows) {
            $merged = [int](Merge-HardwareRow -Connection $conn -Transaction $tx -Row $hw -ExportRunId $exportRunId -SeenUtc $seenUtc)
            if ($merged -gt 0) {
                $hardwareUpserts += $merged
            }
            else {
                $hardwareSkipped++
            }
        }

        if ($cameras.Count -gt 0 -and $cameraUpserts -eq 0) {
            throw @"
Collected $($cameras.Count) camera object(s) from $($script:CameraInventorySource) but MERGE wrote 0 dbo.Camera rows (skipped=$cameraSkipped).
Likely CameraId mapping failure. Confirm script version is $ScriptVersion and inspect the camera sample log line.
"@
        }

        if ($markMissing) {
            $camerasAbsent = [int](Invoke-MilestoneSqlNonQuery -Connection $conn -Transaction $tx -CommandText @'
UPDATE dbo.Camera
SET IsPresentInLastExport = 0
WHERE LastExportRunId <> @ExportRunId OR LastExportRunId IS NULL;
'@ -Parameters @{ '@ExportRunId' = $exportRunId })

            $hardwareAbsent = [int](Invoke-MilestoneSqlNonQuery -Connection $conn -Transaction $tx -CommandText @'
UPDATE dbo.Hardware
SET IsPresentInLastExport = 0
WHERE LastExportRunId <> @ExportRunId OR LastExportRunId IS NULL;
'@ -Parameters @{ '@ExportRunId' = $exportRunId })
        }

        $tx.Commit()
    }
    catch {
        $tx.Rollback()
        throw
    }

    [void](Invoke-MilestoneSqlNonQuery -Connection $conn -CommandText @'
UPDATE dbo.ExportRun
SET CompletedUtc = @CompletedUtc,
    Status = @Status,
    CameraRowsUpserted = @CameraRowsUpserted,
    HardwareRowsUpserted = @HardwareRowsUpserted,
    CamerasMarkedAbsent = @CamerasMarkedAbsent,
    HardwareMarkedAbsent = @HardwareMarkedAbsent,
    Message = @Message
WHERE ExportRunId = @ExportRunId;
'@ -Parameters @{
        '@CompletedUtc'           = (Get-Date).ToUniversalTime()
        '@Status'                 = 'Succeeded'
        '@CameraRowsUpserted'     = $cameraUpserts
        '@HardwareRowsUpserted'   = $hardwareUpserts
        '@CamerasMarkedAbsent'    = $camerasAbsent
        '@HardwareMarkedAbsent'  = $hardwareAbsent
        '@Message'                = "Cameras=$($cameras.Count); CameraSource=$($script:CameraInventorySource); CameraSkipped=$cameraSkipped; Hardware=$(@($hardwareRows).Count); HardwareSkipped=$hardwareSkipped"
        '@ExportRunId'            = $exportRunId
    })

    Write-ExportLog "Succeeded. Camera MERGE statements=$cameraUpserts (skipped=$cameraSkipped); Hardware MERGE statements=$hardwareUpserts (skipped=$hardwareSkipped); CamerasMarkedAbsent=$camerasAbsent; HardwareMarkedAbsent=$hardwareAbsent"
}
catch {
    Write-ExportLog ("FAILED: {0}" -f $_.Exception.Message) -Level 'ERROR'
    if ($conn.State -eq 'Open' -and $exportRunId) {
        try {
            [void](Invoke-MilestoneSqlNonQuery -Connection $conn -CommandText @'
UPDATE dbo.ExportRun
SET CompletedUtc = @CompletedUtc,
    Status = @Status,
    Message = @Message
WHERE ExportRunId = @ExportRunId;
'@ -Parameters @{
                '@CompletedUtc' = (Get-Date).ToUniversalTime()
                '@Status'       = 'Failed'
                '@Message'      = (ConvertTo-SqlString $_.Exception.Message 2000)
                '@ExportRunId'  = $exportRunId
            })
        }
        catch {
            Write-ExportLog ("Could not update ExportRun failure row: {0}" -f $_.Exception.Message) -Level 'ERROR'
        }
    }
    throw
}
finally {
    if ($conn) {
        $conn.Close()
        $conn.Dispose()
    }
}

Write-ExportLog "Log file: $script:LogFile"
