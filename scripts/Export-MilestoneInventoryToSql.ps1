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
  - On the Get-VmsCamera path, enriches recording/storage/retention via
    Get-VmsStorage, Get-VmsStorageRetention, Get-PlaybackInfo, and
    Get-VideoDeviceStatistics (see Export.IncludePlaybackInfo / IncludeUsedSpace)
  - Stream settings via Get-VmsCameraStream (not deprecated Get-Stream /
    Get-CameraSetting); RecordingStorage resolved as a Storage[guid] path string
  - Live status (IsStarted…StatusTime) via Get-VmsDeviceStatus when the report
    cmdlet is unavailable (see Export.IncludeDeviceStatus)
  - Reads hardware via Get-VmsHardware (+ optional settings for MAC/firmware)
  - MERGE/upserts rows with parameterized SqlClient commands
  - Optionally marks rows missing from this run as IsPresentInLastExport = 0

  Destination defaults to FOXUSWDMSDB308.corp.fox / MilestoneReports with Windows auth.
  Never writes to XProtect's own SQL databases.

.EXAMPLE
  .\Export-MilestoneInventoryToSql.ps1 -ShowDialog

.EXAMPLE
  .\Export-MilestoneInventoryToSql.ps1 -ForceCameraCmdlet

.EXAMPLE
  .\Export-MilestoneInventoryToSql.ps1 -ShowDialog -CameraSource Camera
#>
[CmdletBinding()]
param(
    [string]$SettingsPath,
    [switch]$ShowDialog,
    [switch]$SkipConnect,
    [switch]$ForceCameraCmdlet,
    [ValidateSet('Auto', 'Report', 'Camera')]
    [string]$CameraSource = 'Auto',
    [switch]$AllowEmptyCameraExport,
    [switch]$WhatIf
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$ScriptVersion = '1.3.5'
$script:LoggedPropertySamples = New-Object System.Collections.Generic.List[string]
$script:CameraUsedSpaceById = @{}
$script:CameraDeviceStatusById = @{}
$script:IncludePlaybackInfo = $true
$script:IncludeUsedSpace = $true
$script:IncludeDeviceStatus = $true
$script:PlaybackInfoAttempted = 0
$script:PlaybackInfoSucceeded = 0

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

function Test-IsBlankValue {
    param($Value)
    if ($null -eq $Value) { return $true }
    # Keep $false / 0 — those are real values for BIT/INT columns.
    if ($Value -is [bool] -or $Value -is [int] -or $Value -is [long] -or $Value -is [double] -or $Value -is [decimal] -or $Value -is [guid] -or $Value -is [datetime]) {
        return $false
    }
    if ($Value -is [string] -and $Value.Trim().Length -eq 0) { return $true }
    return $false
}

function Get-ExportSettingValue {
    <#
      Safe under Set-StrictMode: missing Export.* note-properties must not throw PropertyNotFoundStrict.
    #>
    param(
        $Export,
        [Parameter(Mandatory)]
        [string]$Name,
        $Default = $null
    )
    if ($null -eq $Export -or [string]::IsNullOrWhiteSpace($Name)) { return $Default }
    $prop = $Export.PSObject.Properties[$Name]
    if (-not $prop) { return $Default }
    if ($null -eq $prop.Value) { return $Default }
    return $prop.Value
}

function Get-CameraClrProperty {
    <#
      Force CLR property read on ConfigurationItems (avoids empty PSObject note-property bags).
    #>
    param($Object, [string]$Name)
    if ($null -eq $Object -or [string]::IsNullOrWhiteSpace($Name)) { return $null }
    try {
        $prop = $Object.GetType().GetProperty($Name)
        if ($prop) {
            return $prop.GetValue($Object, $null)
        }
    }
    catch { }
    return (Get-PropertyValue -Object $Object -Name $Name)
}

function Get-PropertyValue {
    <#
      MIP ConfigurationItem CLR properties often do not appear in PSObject.Properties.
      Try note-properties first, then direct member access, then case-insensitive match.
    #>
    param($Object, [string]$Name)
    if ($null -eq $Object -or [string]::IsNullOrWhiteSpace($Name)) { return $null }

    $prop = $Object.PSObject.Properties[$Name]
    if ($prop -and -not (Test-IsBlankValue $prop.Value)) {
        return $prop.Value
    }

    try {
        $direct = $Object.$Name
        if (-not (Test-IsBlankValue $direct)) {
            return $direct
        }
    }
    catch {
        # ignore missing members
    }

    foreach ($p in $Object.PSObject.Properties) {
        if ($p.Name -and $p.Name.Equals($Name, [System.StringComparison]::OrdinalIgnoreCase) -and -not (Test-IsBlankValue $p.Value)) {
            return $p.Value
        }
    }

    return $null
}

function Get-FirstPropertyValue {
    param($Object, [string[]]$Names)
    foreach ($name in $Names) {
        $value = Get-PropertyValue -Object $Object -Name $name
        if (-not (Test-IsBlankValue $value)) {
            return $value
        }
    }
    return $null
}

function Write-SamplePropertyNames {
    param(
        [Parameter(Mandatory)]
        [string]$Label,
        $Object
    )
    if ($null -eq $Object) { return }
    if ($script:LoggedPropertySamples -contains $Label) { return }
    [void]$script:LoggedPropertySamples.Add($Label)

    # Strings (e.g. RecordingStorage path) only expose Length — log the value instead.
    if ($Object -is [string]) {
        $preview = if ($Object.Length -gt 160) { $Object.Substring(0, 160) + '...' } else { $Object }
        Write-ExportLog ("Sample value [{0}] (string): {1}" -f $Label, $preview)
        return
    }

    $names = @()
    try {
        if ($Object -is [System.Collections.IDictionary]) {
            $names = @($Object.Keys | ForEach-Object { [string]$_ } | Sort-Object -Unique)
        }
        else {
            $names = @($Object.PSObject.Properties | ForEach-Object { $_.Name } | Sort-Object -Unique)
        }
    }
    catch { }

    if ($names.Count -eq 0) {
        try {
            $names = @($Object | Get-Member -MemberType Properties, NoteProperty, Property -ErrorAction SilentlyContinue | Select-Object -ExpandProperty Name | Sort-Object -Unique)
        }
        catch { }
    }

    $preview = if ($names.Count -gt 40) {
        (($names | Select-Object -First 40) -join ', ') + ', ...'
    }
    else {
        $names -join ', '
    }
    Write-ExportLog ("Sample properties [{0}] ({1}): {2}" -f $Label, $names.Count, $preview)
}

function Get-DictionaryOrPropertyValue {
    param($Object, [string]$Name)
    if ($null -eq $Object -or [string]::IsNullOrWhiteSpace($Name)) { return $null }

    if ($Object -is [System.Collections.IDictionary]) {
        foreach ($key in $Object.Keys) {
            if ([string]$key -eq $Name -or ([string]$key).Equals($Name, [System.StringComparison]::OrdinalIgnoreCase)) {
                return $Object[$key]
            }
        }
        return $null
    }

    return (Get-PropertyValue -Object $Object -Name $Name)
}

function Get-StreamSettingValue {
    param($Settings, [string[]]$CandidateNames)
    if ($null -eq $Settings) { return $null }

    foreach ($name in $CandidateNames) {
        $direct = Get-DictionaryOrPropertyValue -Object $Settings -Name $name
        if (-not (Test-IsBlankValue $direct)) { return $direct }
    }

    # Hashtable / IDictionary key fuzzy match
    if ($Settings -is [System.Collections.IDictionary]) {
        foreach ($key in $Settings.Keys) {
            $keyText = [string]$key
            foreach ($candidate in $CandidateNames) {
                if ($keyText -and $keyText -match [regex]::Escape($candidate)) {
                    $val = $Settings[$key]
                    if (-not (Test-IsBlankValue $val)) { return $val }
                }
            }
        }
        return $null
    }

    foreach ($p in $Settings.PSObject.Properties) {
        foreach ($candidate in $CandidateNames) {
            if ($p.Name -and $p.Name -match [regex]::Escape($candidate)) {
                if (-not (Test-IsBlankValue $p.Value)) { return $p.Value }
            }
        }
    }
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

    # Nested array/list from a bad return path — not a camera row.
    if (($Object -is [System.Array] -or $Object -is [System.Collections.IList]) -and -not ($Object -is [string])) {
        return $null
    }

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

function Add-CameraInventoryRow {
    param($Row)
    if ($null -eq $Row) { return }
    # Never add nested collections as a single "row".
    if (($Row -is [System.Array] -or $Row -is [System.Collections.IList]) -and -not ($Row -is [string])) {
        foreach ($child in $Row) {
            Add-CameraInventoryRow -Row $child
        }
        return
    }
    [void]$script:CameraInventoryRows.Add($Row)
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

function Read-VmsCameraStreamFields {
    param($Stream, [ValidateSet('Live', 'Recorded')]$Role)

    $out = [ordered]@{
        Name       = $null
        Mode       = $null
        Codec      = $null
        Resolution = $null
        FPS        = $null
    }
    if ($null -eq $Stream) { return [pscustomobject]$out }

    $out.Name = Get-FirstPropertyValue -Object $Stream -Names @('DisplayName', 'Name', 'StreamName')
    if ($Role -eq 'Live') {
        $out.Mode = Get-FirstPropertyValue -Object $Stream -Names @('LiveMode', 'Mode', 'StreamMode')
    }
    else {
        $out.Mode = Get-FirstPropertyValue -Object $Stream -Names @('RecordingTrack', 'Mode', 'StreamMode', 'LiveMode')
    }

    $settings = $null
    try { $settings = $Stream.Settings } catch { }
    if ($null -eq $settings) {
        $settings = Get-PropertyValue -Object $Stream -Name 'Settings'
    }
    if ($settings) {
        Write-SamplePropertyNames -Label ("Get-VmsCameraStream.Settings/{0}" -f $Role) -Object $settings
        $out.Codec = Get-StreamSettingValue -Settings $settings -CandidateNames @('Codec', 'Compression', 'VideoCodec')
        $out.Resolution = Get-StreamSettingValue -Settings $settings -CandidateNames @('Resolution', 'DisplayResolution')
        $out.FPS = Get-StreamSettingValue -Settings $settings -CandidateNames @('FPS', 'Framerate', 'FrameRate', 'Fps')
    }
    else {
        # Some older wrappers flatten settings onto the stream object.
        $out.Codec = Get-FirstPropertyValue -Object $Stream -Names @('Codec', 'Compression', 'VideoCodec')
        $out.Resolution = Get-FirstPropertyValue -Object $Stream -Names @('Resolution', 'DisplayResolution')
        $out.FPS = Get-FirstPropertyValue -Object $Stream -Names @('FPS', 'Framerate', 'FrameRate', 'Fps')
    }

    return [pscustomobject]$out
}

function Get-CameraStreamSnapshot {
    param($Camera)

    $result = [ordered]@{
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
    }
    if ($null -eq $Camera) { return [pscustomobject]$result }

    # Prefer non-deprecated Get-VmsCameraStream (replaces Get-Stream / Get-CameraSetting -Stream).
    if (Get-Command Get-VmsCameraStream -ErrorAction SilentlyContinue) {
        try {
            $liveStream = $Camera | Get-VmsCameraStream -LiveDefault -ErrorAction Stop
            Write-SamplePropertyNames -Label 'Get-VmsCameraStream -LiveDefault' -Object $liveStream
            $liveFields = Read-VmsCameraStreamFields -Stream $liveStream -Role Live
            $result.LiveStream = $liveFields.Name
            $result.LiveStreamMode = $liveFields.Mode
            $result.ConfiguredLiveCodec = $liveFields.Codec
            $result.ConfiguredLiveResolution = $liveFields.Resolution
            $result.ConfiguredLiveFPS = $liveFields.FPS
        }
        catch { }

        try {
            $recStream = $Camera | Get-VmsCameraStream -Recorded -ErrorAction Stop
            Write-SamplePropertyNames -Label 'Get-VmsCameraStream -Recorded' -Object $recStream
            $recFields = Read-VmsCameraStreamFields -Stream $recStream -Role Recorded
            $result.RecordedStream = $recFields.Name
            $result.RecordedStreamMode = $recFields.Mode
            $result.ConfiguredRecordedCodec = $recFields.Codec
            $result.ConfiguredRecordedResolution = $recFields.Resolution
            $result.ConfiguredRecordedFPS = $recFields.FPS
        }
        catch { }

        if ((Test-IsBlankValue $result.ConfiguredRecordedCodec) -and -not (Test-IsBlankValue $result.ConfiguredLiveCodec)) {
            $result.ConfiguredRecordedCodec = $result.ConfiguredLiveCodec
            $result.ConfiguredRecordedResolution = $result.ConfiguredLiveResolution
            $result.ConfiguredRecordedFPS = $result.ConfiguredLiveFPS
        }

        # Camera-level RecordingFramerate as last-resort FPS when stream Settings omit it.
        if (Test-IsBlankValue $result.ConfiguredRecordedFPS) {
            $result.ConfiguredRecordedFPS = Get-CameraClrProperty -Object $Camera -Name 'RecordingFramerate'
        }
        if (Test-IsBlankValue $result.ConfiguredLiveFPS) {
            $result.ConfiguredLiveFPS = $result.ConfiguredRecordedFPS
        }

        return [pscustomobject]$result
    }

    # Legacy fallback only when Get-VmsCameraStream is unavailable.
    try {
        $liveStream = $Camera | Get-Stream -LiveDefault -ErrorAction Stop
        Write-SamplePropertyNames -Label 'Get-Stream -LiveDefault (legacy)' -Object $liveStream
        $result.LiveStream = Get-FirstPropertyValue -Object $liveStream -Names @('Name', 'StreamName', 'DisplayName')
        $result.LiveStreamMode = Get-FirstPropertyValue -Object $liveStream -Names @('Mode', 'StreamMode', 'LiveMode')
    }
    catch { }

    try {
        $recStream = $Camera | Get-Stream -Recorded -ErrorAction Stop
        Write-SamplePropertyNames -Label 'Get-Stream -Recorded (legacy)' -Object $recStream
        $result.RecordedStream = Get-FirstPropertyValue -Object $recStream -Names @('Name', 'StreamName', 'DisplayName')
        $result.RecordedStreamMode = Get-FirstPropertyValue -Object $recStream -Names @('Mode', 'StreamMode', 'RecordingMode')
    }
    catch { }

    return [pscustomobject]$result
}

function New-CameraInventoryRow {
    param(
        $Camera,
        $Hardware,
        $Recorder,
        $HardwareSettings
    )

    Write-SamplePropertyNames -Label 'Get-VmsCamera' -Object $Camera
    Write-SamplePropertyNames -Label 'Get-VmsHardware' -Object $Hardware
    Write-SamplePropertyNames -Label 'Get-HardwareSetting' -Object $HardwareSettings
    Write-SamplePropertyNames -Label 'Get-VmsRecordingServer' -Object $Recorder

    # Get-HardwareSetting returns MacAddress / FirmwareVersion / DeviceModelName (display values).
    $mac = Get-FirstPropertyValue -Object $HardwareSettings -Names @('MacAddress', 'MACAddress', 'MAC', 'Mac', 'SerialNumber')
    $firmware = Get-FirstPropertyValue -Object $HardwareSettings -Names @('FirmwareVersion', 'Firmware', 'FirmwareName')
    if ((Test-IsBlankValue $mac) -and $HardwareSettings) {
        try { $mac = $HardwareSettings.MacAddress } catch { }
    }
    if ((Test-IsBlankValue $firmware) -and $HardwareSettings) {
        try { $firmware = $HardwareSettings.FirmwareVersion } catch { }
    }

    $model = Get-FirstPropertyValue -Object $Hardware -Names @('Model', 'DeviceModel')
    if (Test-IsBlankValue $model) {
        $model = Get-FirstPropertyValue -Object $HardwareSettings -Names @(
            'DeviceModelName', 'DetectedModelName', 'Model', 'ProductName', 'DeviceModel', 'ProductID'
        )
    }

    $driver = Get-FirstPropertyValue -Object $Hardware -Names @('DriverName', 'Driver', 'DisplayName')
    $driverFamily = Get-FirstPropertyValue -Object $Hardware -Names @('DriverFamily', 'GroupName', 'DriverGroup')
    try {
        if ((Test-IsBlankValue $driver) -and $Hardware -and (Get-Command Get-VmsDeviceDriver -ErrorAction SilentlyContinue)) {
            $drv = $Hardware | Get-VmsDeviceDriver -ErrorAction Stop
            Write-SamplePropertyNames -Label 'Get-VmsDeviceDriver' -Object $drv
            $driver = Get-FirstPropertyValue -Object $drv -Names @('Name', 'DriverName', 'DisplayName')
            if (Test-IsBlankValue $driverFamily) {
                $driverFamily = Get-FirstPropertyValue -Object $drv -Names @('GroupName', 'Family', 'DriverFamily')
            }
        }
    }
    catch { }

    $recorderUri = Get-FirstPropertyValue -Object $Recorder -Names @('WebServerUri', 'Uri', 'ServerUri', 'Hostname')
    $gps = Get-FirstPropertyValue -Object $Camera -Names @('GpsCoordinates', 'GisPoint', 'GPS')
    $enabled = Get-PropertyValue -Object $Camera -Name 'Enabled'
    if ($null -eq $enabled -and $Hardware) {
        $enabled = Get-PropertyValue -Object $Hardware -Name 'Enabled'
    }
    elseif ($Hardware) {
        $hwEnabled = Get-PropertyValue -Object $Hardware -Name 'Enabled'
        if ($null -ne $enabled -and $null -ne $hwEnabled) {
            $enabled = [bool]$enabled -and [bool]$hwEnabled
        }
    }

    $streams = Get-CameraStreamSnapshot -Camera $Camera
    $recording = Get-CameraRecordingEnrichment -Camera $Camera
    $cameraId = Get-RowObjectGuid -Object $Camera -PropertyNames @('Id', 'CameraId')

    $usedSpaceGb = $null
    if ($cameraId -and $script:CameraUsedSpaceById.ContainsKey([string]$cameraId)) {
        $usedSpaceGb = $script:CameraUsedSpaceById[[string]$cameraId]
    }
    if ($null -eq $usedSpaceGb) {
        $usedSpaceGb = $recording.UsedSpaceInGB
    }

    $liveStatus = $null
    if ($cameraId -and $script:CameraDeviceStatusById.ContainsKey([string]$cameraId)) {
        $liveStatus = $script:CameraDeviceStatusById[[string]$cameraId]
    }

    return [pscustomobject]@{
        Id                           = $cameraId
        Name                         = Get-FirstPropertyValue -Object $Camera -Names @('Name', 'DisplayName')
        Channel                      = Get-CameraClrProperty -Object $Camera -Name 'Channel'
        Enabled                      = $enabled
        State                        = Get-FirstPropertyValue -Object $Camera -Names @('State', 'ItemState')
        LastModified                 = Get-CameraClrProperty -Object $Camera -Name 'LastModified'
        IsStarted                    = $(if ($liveStatus) { $liveStatus.IsStarted } else { $null })
        IsMotionDetected             = $(if ($liveStatus) { $liveStatus.IsMotionDetected } else { $null })
        IsRecording                  = $(if ($liveStatus) { $liveStatus.IsRecording } else { $null })
        IsInOverflow                 = $(if ($liveStatus) { $liveStatus.IsInOverflow } else { $null })
        ErrorNotLicensed             = $(if ($liveStatus) { $liveStatus.ErrorNotLicensed } else { $null })
        ErrorNoConnection            = $(if ($liveStatus) { $liveStatus.ErrorNoConnection } else { $null })
        StatusTime                   = $(if ($liveStatus) { $liveStatus.StatusTime } else { $null })
        GpsCoordinates               = $gps
        HardwareName                 = Get-FirstPropertyValue -Object $Hardware -Names @('Name', 'DisplayName')
        HardwareId                   = Get-RowObjectGuid -Object $Hardware -PropertyNames @('Id', 'HardwareId')
        Model                        = $model
        Address                      = Get-FirstPropertyValue -Object $Hardware -Names @('Address', 'Uri', 'Url')
        MAC                          = $mac
        Firmware                     = $firmware
        DriverFamily                 = $driverFamily
        Driver                       = $driver
        RecorderName                 = Get-FirstPropertyValue -Object $Recorder -Names @('Name', 'DisplayName', 'HostName')
        RecorderUri                  = $recorderUri
        RecorderId                   = Get-RowObjectGuid -Object $Recorder -PropertyNames @('Id', 'RecorderId')
        LiveStream                   = $streams.LiveStream
        LiveStreamMode               = $streams.LiveStreamMode
        ConfiguredLiveResolution     = $streams.ConfiguredLiveResolution
        ConfiguredLiveCodec          = $streams.ConfiguredLiveCodec
        ConfiguredLiveFPS            = $streams.ConfiguredLiveFPS
        RecordedStream               = $streams.RecordedStream
        RecordedStreamMode           = $streams.RecordedStreamMode
        ConfiguredRecordedResolution = $streams.ConfiguredRecordedResolution
        ConfiguredRecordedCodec      = $streams.ConfiguredRecordedCodec
        ConfiguredRecordedFPS        = $streams.ConfiguredRecordedFPS
        RecordingEnabled             = Get-CameraClrProperty -Object $Camera -Name 'RecordingEnabled'
        RecordKeyframesOnly          = $recording.RecordKeyframesOnly
        PrebufferEnabled             = $recording.PrebufferEnabled
        PrebufferSeconds             = $recording.PrebufferSeconds
        RecordingStorageName         = $recording.RecordingStorageName
        RecordingPath                = $recording.RecordingPath
        ExpectedRetentionDays        = $recording.ExpectedRetentionDays
        PercentRecordedOneWeek       = $null  # report-only statistic; no stable non-report API
        MediaDatabaseBegin           = $recording.MediaDatabaseBegin
        MediaDatabaseEnd             = $recording.MediaDatabaseEnd
        UsedSpaceInGB                = $usedSpaceGb
        ActualRetentionDays          = $recording.ActualRetentionDays
        MeetsRetentionPolicy         = $recording.MeetsRetentionPolicy
        MotionEnabled                = Get-FirstPropertyValue -Object $Camera -Names @('MotionEnabled', 'MotionDetectionEnabled')
        PrivacyMaskEnabled           = Get-FirstPropertyValue -Object $Camera -Names @('PrivacyMaskEnabled', 'PrivacyProtectionEnabled')
    }
}

function Get-CameraRecordingEnrichment {
    <#
      Populate report-equivalent recording/storage/retention fields without Get-VmsCameraReport.
      Uses Camera CLR properties, Get-VmsStorage, Get-VmsStorageRetention, and optional Get-PlaybackInfo.
    #>
    param($Camera)

    $result = [ordered]@{
        RecordKeyframesOnly   = $null
        PrebufferEnabled      = $null
        PrebufferSeconds      = $null
        RecordingStorageName  = $null
        RecordingPath         = $null
        ExpectedRetentionDays = $null
        MediaDatabaseBegin    = $null
        MediaDatabaseEnd      = $null
        UsedSpaceInGB         = $null
        ActualRetentionDays   = $null
        MeetsRetentionPolicy  = $null
    }
    if ($null -eq $Camera) { return [pscustomobject]$result }

    $result.RecordKeyframesOnly = Get-CameraClrProperty -Object $Camera -Name 'RecordKeyframesOnly'
    $result.PrebufferEnabled = Get-CameraClrProperty -Object $Camera -Name 'PrebufferEnabled'
    $result.PrebufferSeconds = Get-CameraClrProperty -Object $Camera -Name 'PrebufferSeconds'
    # PrebufferSeconds is an int on Camera; coerce common wrappers / numeric strings.
    if (-not (Test-IsBlankValue $result.PrebufferSeconds) -and -not ($result.PrebufferSeconds -is [int])) {
        try {
            if ($result.PrebufferSeconds -is [timespan]) {
                $result.PrebufferSeconds = [int][math]::Round($result.PrebufferSeconds.TotalSeconds)
            }
            else {
                $result.PrebufferSeconds = [int]$result.PrebufferSeconds
            }
        }
        catch { }
    }

    # RecordingStorage is a Configuration API path string like Storage[guid] — never treat it as an object.
    $storagePathValue = Get-CameraClrProperty -Object $Camera -Name 'RecordingStorage'
    if ($storagePathValue -is [string] -and -not [string]::IsNullOrWhiteSpace($storagePathValue)) {
        Write-SamplePropertyNames -Label 'Camera.RecordingStorage' -Object ([string]$storagePathValue)
    }

    $storage = $null
    if (Get-Command Get-VmsStorage -ErrorAction SilentlyContinue) {
        if (-not (Test-IsBlankValue $storagePathValue)) {
            try {
                $storage = Get-VmsStorage -ItemPath ([string]$storagePathValue) -ErrorAction Stop
            }
            catch { }
        }
        if (-not $storage) {
            try {
                # Pipeline uses -ItemPath alias RecordingStorage by property name.
                $storage = $Camera | Get-VmsStorage -ErrorAction Stop
            }
            catch { }
        }
    }

    if ($storage) {
        Write-SamplePropertyNames -Label 'Get-VmsStorage' -Object $storage
        $result.RecordingStorageName = Get-FirstPropertyValue -Object $storage -Names @('Name', 'DisplayName')
        # Prefer DiskPath — Storage.Path is often the Configuration API path (Storage[guid]), not a filesystem path.
        $diskPath = Get-FirstPropertyValue -Object $storage -Names @('DiskPath', 'Directory')
        if (Test-IsBlankValue $diskPath) {
            $maybePath = Get-FirstPropertyValue -Object $storage -Names @('Path')
            if (-not (Test-IsBlankValue $maybePath) -and ([string]$maybePath) -notmatch '^Storage\[') {
                $diskPath = $maybePath
            }
        }
        $storageId = Get-RowObjectGuid -Object $storage -PropertyNames @('Id')
        if (-not $storageId) {
            $storageId = Get-FirstPropertyValue -Object $storage -Names @('Id')
        }
        if (-not (Test-IsBlankValue $diskPath) -and -not (Test-IsBlankValue $storageId)) {
            try {
                $result.RecordingPath = [System.IO.Path]::Combine([string]$diskPath, [string]$storageId)
            }
            catch {
                $result.RecordingPath = "{0}\{1}" -f $diskPath, $storageId
            }
        }
        elseif (-not (Test-IsBlankValue $diskPath)) {
            $result.RecordingPath = [string]$diskPath
        }

        try {
            if (Get-Command Get-VmsStorageRetention -ErrorAction SilentlyContinue) {
                $retention = $storage | Get-VmsStorageRetention -ErrorAction Stop
                if ($retention -is [timespan]) {
                    $result.ExpectedRetentionDays = [int][math]::Round($retention.TotalDays)
                }
                else {
                    $result.ExpectedRetentionDays = Get-FirstPropertyValue -Object $retention -Names @('TotalDays', 'Days', 'RetainDays')
                    if ($result.ExpectedRetentionDays -is [double] -or $result.ExpectedRetentionDays -is [decimal]) {
                        $result.ExpectedRetentionDays = [int][math]::Round([double]$result.ExpectedRetentionDays)
                    }
                }
            }
        }
        catch {
            $retainMinutes = Get-FirstPropertyValue -Object $storage -Names @('RetainMinutes', 'RetentionMinutes')
            if (-not (Test-IsBlankValue $retainMinutes)) {
                try { $result.ExpectedRetentionDays = [int][math]::Round(([double]$retainMinutes) / 1440.0) } catch { }
            }
        }
    }

    if ($script:IncludePlaybackInfo -and (Get-Command Get-PlaybackInfo -ErrorAction SilentlyContinue)) {
        $script:PlaybackInfoAttempted++
        try {
            # Prefer -Device (current parameter set); fall back to pipeline / deprecated -Camera.
            $playback = $null
            try {
                $playback = Get-PlaybackInfo -Device $Camera -ErrorAction Stop
            }
            catch {
                $playback = $Camera | Get-PlaybackInfo -ErrorAction Stop
            }
            Write-SamplePropertyNames -Label 'Get-PlaybackInfo' -Object $playback
            $script:PlaybackInfoSucceeded++
            $result.MediaDatabaseBegin = Get-FirstPropertyValue -Object $playback -Names @('Begin', 'MediaDatabaseBegin', 'OldestImageUtc')
            $result.MediaDatabaseEnd = Get-FirstPropertyValue -Object $playback -Names @('End', 'MediaDatabaseEnd', 'LatestImageUtc')
            if (-not (Test-IsBlankValue $result.MediaDatabaseBegin) -and -not (Test-IsBlankValue $result.MediaDatabaseEnd)) {
                try {
                    $result.ActualRetentionDays = [math]::Round(([datetime]$result.MediaDatabaseEnd - [datetime]$result.MediaDatabaseBegin).TotalDays, 2)
                }
                catch {
                    try {
                        $result.ActualRetentionDays = [math]::Round(((Get-Date).ToUniversalTime() - [datetime]$result.MediaDatabaseBegin).TotalDays, 2)
                    }
                    catch { }
                }
            }
            elseif (-not (Test-IsBlankValue $result.MediaDatabaseBegin)) {
                try {
                    $result.ActualRetentionDays = [math]::Round(((Get-Date).ToUniversalTime() - [datetime]$result.MediaDatabaseBegin).TotalDays, 2)
                }
                catch { }
            }
            if (-not (Test-IsBlankValue $result.ExpectedRetentionDays) -and -not (Test-IsBlankValue $result.ActualRetentionDays)) {
                $result.MeetsRetentionPolicy = [double]$result.ActualRetentionDays -ge ([double]$result.ExpectedRetentionDays * 0.95)
            }
        }
        catch {
            # Playback/recorder connectivity often fails; leave nulls.
        }
    }

    return [pscustomobject]$result
}

function Initialize-CameraDeviceStatusCache {
    <#
      Live status fields from Get-VmsCameraReport (IsStarted…StatusTime) come from
      RecorderStatusService2.GetCurrentDeviceStatus. Get-VmsDeviceStatus is the
      MilestonePSTools wrapper — works without the report cmdlet.
    #>
    param($RecordingServers)

    $script:CameraDeviceStatusById = @{}
    if (-not $script:IncludeDeviceStatus) { return }

    if (-not (Get-Command Get-VmsDeviceStatus -ErrorAction SilentlyContinue)) {
        Write-ExportLog 'Device-status cache skipped (Get-VmsDeviceStatus not available).' -Level 'WARN'
        return
    }

    try {
        $rows = @()
        if ($RecordingServers -and $RecordingServers.Count -gt 0) {
            $rows = @($RecordingServers | Get-VmsDeviceStatus -DeviceType Camera -ErrorAction Stop)
        }
        else {
            $rows = @(Get-VmsDeviceStatus -DeviceType Camera -ErrorAction Stop)
        }

        if ($rows.Count -gt 0) {
            Write-SamplePropertyNames -Label 'Get-VmsDeviceStatus' -Object $rows[0]
        }

        $skippedEmptyId = 0
        foreach ($row in $rows) {
            $id = Get-RowObjectGuid -Object $row -PropertyNames @('DeviceId', 'CameraId', 'Id')
            if (-not $id -or $id -eq [guid]::Empty) {
                $skippedEmptyId++
                continue
            }

            $status = [pscustomobject]@{
                IsStarted         = Get-FirstPropertyValue -Object $row -Names @('Started', 'IsStarted')
                IsMotionDetected  = Get-FirstPropertyValue -Object $row -Names @('Motion', 'IsMotionDetected', 'MotionDetected')
                IsRecording       = Get-FirstPropertyValue -Object $row -Names @('Recording', 'IsRecording')
                IsInOverflow      = Get-FirstPropertyValue -Object $row -Names @('ErrorOverflow', 'IsInOverflow', 'Overflow')
                ErrorNotLicensed  = Get-FirstPropertyValue -Object $row -Names @('ErrorNotLicensed', 'NotLicensed')
                ErrorNoConnection = Get-FirstPropertyValue -Object $row -Names @('ErrorNoConnection', 'NoConnection')
                StatusTime        = Get-FirstPropertyValue -Object $row -Names @('Time', 'StatusTime', 'Timestamp')
            }
            $script:CameraDeviceStatusById[[string]$id] = $status
        }

        Write-ExportLog ("Device-status cache: {0} camera(s) via Get-VmsDeviceStatus{1}." -f `
            $script:CameraDeviceStatusById.Count, `
            $(if ($skippedEmptyId -gt 0) { " ($skippedEmptyId empty DeviceId skipped)" } else { '' }))
    }
    catch {
        Write-ExportLog ("Get-VmsDeviceStatus failed (recorders may be unreachable on port 7563): {0}" -f $_.Exception.Message) -Level 'WARN'
    }
}

function Initialize-CameraUsedSpaceCache {
    param($RecordingServers)

    $script:CameraUsedSpaceById = @{}
    if (-not $script:IncludeUsedSpace) { return }

    # Prefer the built-in Get-VideoDeviceStatistics cmdlet when present.
    if (Get-Command Get-VideoDeviceStatistics -ErrorAction SilentlyContinue) {
        try {
            $rows = @()
            if ($RecordingServers -and $RecordingServers.Count -gt 0) {
                $ids = @()
                foreach ($rs in $RecordingServers) {
                    $rid = Get-RowObjectGuid -Object $rs -PropertyNames @('Id', 'RecorderId')
                    if ($rid) { $ids += $rid }
                }
                if ($ids.Count -gt 0) {
                    $rows = @(Get-VideoDeviceStatistics -RecordingServerId $ids -ErrorAction Stop)
                }
                else {
                    $rows = @(Get-VideoDeviceStatistics -ErrorAction Stop)
                }
            }
            else {
                $rows = @(Get-VideoDeviceStatistics -ErrorAction Stop)
            }
            foreach ($row in $rows) {
                $id = Get-RowObjectGuid -Object $row -PropertyNames @('DeviceId', 'CameraId', 'Id')
                $bytes = Get-FirstPropertyValue -Object $row -Names @('UsedSpaceInBytes', 'UsedSpace')
                if ($id -and -not (Test-IsBlankValue $bytes)) {
                    $script:CameraUsedSpaceById[[string]$id] = [math]::Round(([double]$bytes) / 1GB, 3)
                }
            }
            Write-ExportLog ("Used-space cache: {0} camera(s) via Get-VideoDeviceStatistics." -f $script:CameraUsedSpaceById.Count)
            return
        }
        catch {
            Write-ExportLog ("Get-VideoDeviceStatistics failed: {0}" -f $_.Exception.Message) -Level 'WARN'
        }
    }

    # Fallback: RecorderStatusService2.GetVideoDeviceStatistics (same source as the docs example).
    if (-not (Get-Command Get-RecorderStatusService2 -ErrorAction SilentlyContinue)) {
        Write-ExportLog 'Used-space cache skipped (no Get-VideoDeviceStatistics / Get-RecorderStatusService2).' -Level 'WARN'
        return
    }

    $recorders = @($RecordingServers)
    if ($recorders.Count -eq 0) {
        try { $recorders = @(Get-VmsRecordingServer -ErrorAction Stop) } catch { $recorders = @() }
    }

    foreach ($recorder in $recorders) {
        $svc = $null
        try {
            $svc = $recorder | Get-RecorderStatusService2 -ErrorAction Stop
            $token = $null
            try { $token = Get-VmsToken -ErrorAction Stop } catch { }
            $cameras = @($recorder | Get-VmsHardware -EnableFilter All -ErrorAction SilentlyContinue | Get-VmsCamera -EnableFilter All -ErrorAction SilentlyContinue)
            $deviceIds = @()
            foreach ($cam in $cameras) {
                $id = Get-RowObjectGuid -Object $cam -PropertyNames @('Id', 'CameraId')
                if ($id) { $deviceIds += $id }
            }
            if ($deviceIds.Count -eq 0) { continue }
            $stats = $null
            if ($null -ne $token) {
                $stats = $svc.GetVideoDeviceStatistics($token, $deviceIds)
            }
            else {
                $stats = $svc.GetVideoDeviceStatistics($deviceIds)
            }
            foreach ($stat in @($stats)) {
                $id = Get-FirstPropertyValue -Object $stat -Names @('DeviceId', 'CameraId', 'Id')
                $bytes = Get-FirstPropertyValue -Object $stat -Names @('UsedSpaceInBytes', 'UsedSpace')
                $guid = Resolve-VmsGuid $id
                if ($guid -and -not (Test-IsBlankValue $bytes)) {
                    $script:CameraUsedSpaceById[[string]$guid] = [math]::Round(([double]$bytes) / 1GB, 3)
                }
            }
        }
        catch {
            Write-ExportLog ("Used-space stats failed for recorder '{0}': {1}" -f $recorder.Name, $_.Exception.Message) -Level 'WARN'
        }
        finally {
            if ($svc) {
                try { $svc.Dispose() } catch { }
            }
        }
    }
    Write-ExportLog ("Used-space cache: {0} camera(s) via RecorderStatusService2." -f $script:CameraUsedSpaceById.Count)
}

function ConvertTo-NormalizedCameraRow {
    <#
      Normalize Get-VmsCameraReport rows (or already-normalized rows) into the MERGE shape.
      Fills blank hardware/recorder fields when parent objects are supplied.
    #>
    param(
        $Row,
        $Hardware = $null,
        $Recorder = $null,
        $HardwareSettings = $null
    )

    if ($null -eq $Row) { return $null }
    Write-SamplePropertyNames -Label 'CameraInventoryRow/Report' -Object $Row

    $id = Get-RowObjectGuid -Object $Row -PropertyNames @('Id', 'CameraId')
    $mac = Get-FirstPropertyValue -Object $Row -Names @('MAC', 'MacAddress', 'MACAddress')
    if (Test-IsBlankValue $mac) {
        $mac = Get-FirstPropertyValue -Object $HardwareSettings -Names @('MacAddress', 'MACAddress', 'MAC', 'SerialNumber')
    }
    $firmware = Get-FirstPropertyValue -Object $Row -Names @('Firmware', 'FirmwareVersion')
    if (Test-IsBlankValue $firmware) {
        $firmware = Get-FirstPropertyValue -Object $HardwareSettings -Names @('FirmwareVersion', 'Firmware', 'FirmwareName')
    }

    $hardwareName = Get-FirstPropertyValue -Object $Row -Names @('HardwareName')
    if (Test-IsBlankValue $hardwareName) { $hardwareName = Get-FirstPropertyValue -Object $Hardware -Names @('Name') }

    $hardwareId = Get-RowObjectGuid -Object $Row -PropertyNames @('HardwareId')
    if (-not $hardwareId) { $hardwareId = Get-RowObjectGuid -Object $Hardware -PropertyNames @('Id', 'HardwareId') }

    $model = Get-FirstPropertyValue -Object $Row -Names @('Model')
    if (Test-IsBlankValue $model) { $model = Get-FirstPropertyValue -Object $Hardware -Names @('Model') }

    $address = Get-FirstPropertyValue -Object $Row -Names @('Address')
    if (Test-IsBlankValue $address) { $address = Get-FirstPropertyValue -Object $Hardware -Names @('Address') }

    $recorderName = Get-FirstPropertyValue -Object $Row -Names @('RecorderName')
    if (Test-IsBlankValue $recorderName) { $recorderName = Get-FirstPropertyValue -Object $Recorder -Names @('Name') }

    $recorderUri = Get-FirstPropertyValue -Object $Row -Names @('RecorderUri')
    if (Test-IsBlankValue $recorderUri) { $recorderUri = Get-FirstPropertyValue -Object $Recorder -Names @('WebServerUri', 'Uri') }

    $recorderId = Get-RowObjectGuid -Object $Row -PropertyNames @('RecorderId')
    if (-not $recorderId) { $recorderId = Get-RowObjectGuid -Object $Recorder -PropertyNames @('Id', 'RecorderId') }

    return [pscustomobject]@{
        Id                           = $id
        Name                         = Get-FirstPropertyValue -Object $Row -Names @('Name', 'DisplayName')
        Channel                      = Get-FirstPropertyValue -Object $Row -Names @('Channel')
        Enabled                      = Get-FirstPropertyValue -Object $Row -Names @('Enabled')
        State                        = Get-FirstPropertyValue -Object $Row -Names @('State')
        LastModified                 = Get-FirstPropertyValue -Object $Row -Names @('LastModified')
        IsStarted                    = Get-FirstPropertyValue -Object $Row -Names @('IsStarted')
        IsMotionDetected             = Get-FirstPropertyValue -Object $Row -Names @('IsMotionDetected')
        IsRecording                  = Get-FirstPropertyValue -Object $Row -Names @('IsRecording')
        IsInOverflow                 = Get-FirstPropertyValue -Object $Row -Names @('IsInOverflow')
        ErrorNotLicensed             = Get-FirstPropertyValue -Object $Row -Names @('ErrorNotLicensed')
        ErrorNoConnection            = Get-FirstPropertyValue -Object $Row -Names @('ErrorNoConnection')
        StatusTime                   = Get-FirstPropertyValue -Object $Row -Names @('StatusTime')
        GpsCoordinates               = Get-FirstPropertyValue -Object $Row -Names @('GpsCoordinates', 'GisPoint')
        HardwareName                 = $hardwareName
        HardwareId                   = $hardwareId
        Model                        = $model
        Address                      = $address
        MAC                          = $mac
        Firmware                     = $firmware
        DriverFamily                 = Get-FirstPropertyValue -Object $Row -Names @('DriverFamily')
        Driver                       = Get-FirstPropertyValue -Object $Row -Names @('Driver', 'DriverName')
        RecorderName                 = $recorderName
        RecorderUri                  = $recorderUri
        RecorderId                   = $recorderId
        LiveStream                   = Get-FirstPropertyValue -Object $Row -Names @('LiveStream')
        LiveStreamMode               = Get-FirstPropertyValue -Object $Row -Names @('LiveStreamMode')
        ConfiguredLiveResolution     = Get-FirstPropertyValue -Object $Row -Names @('ConfiguredLiveResolution', 'LiveResolution')
        ConfiguredLiveCodec          = Get-FirstPropertyValue -Object $Row -Names @('ConfiguredLiveCodec', 'LiveCodec')
        ConfiguredLiveFPS            = Get-FirstPropertyValue -Object $Row -Names @('ConfiguredLiveFPS', 'LiveFPS')
        RecordedStream               = Get-FirstPropertyValue -Object $Row -Names @('RecordedStream', 'RecordingStream')
        RecordedStreamMode           = Get-FirstPropertyValue -Object $Row -Names @('RecordedStreamMode')
        ConfiguredRecordedResolution = Get-FirstPropertyValue -Object $Row -Names @('ConfiguredRecordedResolution', 'RecordingResolution')
        ConfiguredRecordedCodec      = Get-FirstPropertyValue -Object $Row -Names @('ConfiguredRecordedCodec', 'RecordingCodec')
        ConfiguredRecordedFPS        = Get-FirstPropertyValue -Object $Row -Names @('ConfiguredRecordedFPS', 'RecordingFPS')
        RecordingEnabled             = Get-FirstPropertyValue -Object $Row -Names @('RecordingEnabled')
        RecordKeyframesOnly          = Get-FirstPropertyValue -Object $Row -Names @('RecordKeyframesOnly')
        PrebufferEnabled             = Get-FirstPropertyValue -Object $Row -Names @('PrebufferEnabled', 'PreBufferEnabled')
        PrebufferSeconds             = Get-FirstPropertyValue -Object $Row -Names @('PrebufferSeconds', 'PreBufferSeconds')
        RecordingStorageName         = Get-FirstPropertyValue -Object $Row -Names @('RecordingStorageName', 'StorageName')
        RecordingPath                = Get-FirstPropertyValue -Object $Row -Names @('RecordingPath', 'StoragePath')
        ExpectedRetentionDays        = Get-FirstPropertyValue -Object $Row -Names @('ExpectedRetentionDays')
        PercentRecordedOneWeek       = Get-FirstPropertyValue -Object $Row -Names @('PercentRecordedOneWeek')
        MediaDatabaseBegin           = Get-FirstPropertyValue -Object $Row -Names @('MediaDatabaseBegin')
        MediaDatabaseEnd             = Get-FirstPropertyValue -Object $Row -Names @('MediaDatabaseEnd')
        UsedSpaceInGB                = Get-FirstPropertyValue -Object $Row -Names @('UsedSpaceInGB')
        ActualRetentionDays          = Get-FirstPropertyValue -Object $Row -Names @('ActualRetentionDays')
        MeetsRetentionPolicy         = Get-FirstPropertyValue -Object $Row -Names @('MeetsRetentionPolicy')
        MotionEnabled                = Get-FirstPropertyValue -Object $Row -Names @('MotionEnabled')
        PrivacyMaskEnabled           = Get-FirstPropertyValue -Object $Row -Names @('PrivacyMaskEnabled')
    }
}

function Import-CameraRowsFromVmsCamera {
    <#
      Append dbo.Camera-compatible rows using Get-VmsCamera (+ parents).
      Writes only into $script:CameraInventoryRows — never returns collections
      through the pipeline (avoids PowerShell unwrap/nesting bugs).
    #>
    param(
        [Parameter(Mandatory)]
        [string]$EnableFilter
    )

    $before = $script:CameraInventoryRows.Count
    $recorders = @()
    try {
        $recorders = @(Get-VmsRecordingServer -ErrorAction Stop)
        Write-ExportLog ("Get-VmsRecordingServer returned {0} recorder(s)." -f $recorders.Count)
    }
    catch {
        Write-ExportLog ("Get-VmsRecordingServer failed ({0}); using flat Get-VmsCamera." -f $_.Exception.Message) -Level 'WARN'
    }

    Initialize-CameraDeviceStatusCache -RecordingServers $recorders
    Initialize-CameraUsedSpaceCache -RecordingServers $recorders
    Write-ExportLog ("Recording enrichment: IncludeDeviceStatus={0}, IncludePlaybackInfo={1}, IncludeUsedSpace={2}" -f `
        $script:IncludeDeviceStatus, $script:IncludePlaybackInfo, $script:IncludeUsedSpace)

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

        Write-ExportLog ("Recorder '{0}': {1} hardware device(s)." -f $recorder.Name, $hardwareList.Count)

        foreach ($hw in $hardwareList) {
            $hwSettings = $null
            try { $hwSettings = $hw | Get-HardwareSetting -ErrorAction Stop } catch { }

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
                Add-CameraInventoryRow -Row (New-CameraInventoryRow -Camera $cam -Hardware $hw -Recorder $recorder -HardwareSettings $hwSettings)
            }
        }
    }

    if ($script:CameraInventoryRows.Count -eq $before) {
        Write-ExportLog 'Hierarchical camera walk added 0 rows; trying flat Get-VmsCamera...' -Level 'WARN'
        $flat = @()
        try {
            $flat = @(Get-VmsCamera -EnableFilter $EnableFilter -ErrorAction Stop)
        }
        catch {
            Write-ExportLog ("Get-VmsCamera -EnableFilter $EnableFilter failed: {0}" -f $_.Exception.Message) -Level 'WARN'
        }
        if ($flat.Count -eq 0 -and $EnableFilter -ne 'Enabled') {
            try {
                $flat = @(Get-VmsCamera -EnableFilter Enabled -ErrorAction Stop)
                Write-ExportLog ("Flat Get-VmsCamera -EnableFilter Enabled returned {0}." -f $flat.Count)
            }
            catch {
                Write-ExportLog ("Get-VmsCamera -EnableFilter Enabled failed: {0}" -f $_.Exception.Message) -Level 'WARN'
            }
        }
        if ($flat.Count -eq 0) {
            try {
                $flat = @(Get-VmsCamera -ErrorAction Stop)
                Write-ExportLog ("Flat Get-VmsCamera (default) returned {0}." -f $flat.Count)
            }
            catch {
                Write-ExportLog ("Get-VmsCamera (default) failed: {0}" -f $_.Exception.Message) -Level 'WARN'
            }
        }

        foreach ($cam in $flat) {
            $hw = $null
            $recorder = $null
            $hwSettings = $null
            try { $hw = $cam | Get-VmsParentItem -ErrorAction Stop } catch { }
            if ($hw) {
                try { $recorder = $hw | Get-VmsParentItem -ErrorAction Stop } catch { }
                try { $hwSettings = $hw | Get-HardwareSetting -ErrorAction Stop } catch { }
            }
            Add-CameraInventoryRow -Row (New-CameraInventoryRow -Camera $cam -Hardware $hw -Recorder $recorder -HardwareSettings $hwSettings)
        }
    }

    $added = $script:CameraInventoryRows.Count - $before
    Write-ExportLog ("Get-VmsCamera path added {0} camera row(s) (total now {1})." -f $added, $script:CameraInventoryRows.Count)
}

function Import-CameraRowsFromReport {
    param(
        [Parameter(Mandatory)]
        [string]$EnableFilter,
        [bool]$IncludeRetentionInfo,
        [bool]$IncludeRecordingStats
    )

    Write-ExportLog "Collecting cameras (Get-VmsCameraReport, EnableFilter=$EnableFilter)..."
    $cameraParams = @{ EnableFilter = $EnableFilter }
    if ($IncludeRetentionInfo) { $cameraParams['IncludeRetentionInfo'] = $true }
    if ($IncludeRecordingStats) { $cameraParams['IncludeRecordingStats'] = $true }

    $reportRows = @(Get-VmsCameraReport @cameraParams -ErrorAction Stop)
    foreach ($row in $reportRows) {
        Add-CameraInventoryRow -Row (ConvertTo-NormalizedCameraRow -Row $row)
    }
    Write-ExportLog ("Get-VmsCameraReport returned {0} row(s)." -f $reportRows.Count)
}

function Get-CameraInventoryRows {
    param(
        [Parameter(Mandatory)]
        [string]$EnableFilter,
        [bool]$IncludeRetentionInfo,
        [bool]$IncludeRecordingStats,
        [bool]$ForceCameraCmdlet,
        [ValidateSet('Auto', 'Report', 'Camera')]
        [string]$CameraSource = 'Auto'
    )

    $script:CameraInventoryRows = New-Object System.Collections.Generic.List[object]
    $script:CameraInventorySource = 'none'
    $script:LoggedPropertySamples = New-Object System.Collections.Generic.List[string]

    $useCameraOnly = $ForceCameraCmdlet -or $CameraSource -eq 'Camera'
    $useReportOnly = (-not $ForceCameraCmdlet) -and $CameraSource -eq 'Report'
    $useAuto = (-not $ForceCameraCmdlet) -and $CameraSource -eq 'Auto'

    if ($useCameraOnly) {
        Write-ExportLog "CameraSource=Camera / -ForceCameraCmdlet: using Get-VmsCamera only (EnableFilter=$EnableFilter)..."
        Import-CameraRowsFromVmsCamera -EnableFilter $EnableFilter
        $script:CameraInventorySource = 'Get-VmsCamera'
        Write-ExportLog "Camera source: $($script:CameraInventorySource); rows=$($script:CameraInventoryRows.Count)"
        return
    }

    if ($useReportOnly -or $useAuto) {
        try {
            Import-CameraRowsFromReport -EnableFilter $EnableFilter -IncludeRetentionInfo $IncludeRetentionInfo -IncludeRecordingStats $IncludeRecordingStats
            $script:CameraInventorySource = 'Get-VmsCameraReport'
        }
        catch {
            $compatible = Test-IsCameraReportIncompatibleError -ErrorRecord $_
            Write-ExportLog ("Get-VmsCameraReport failed ({0})." -f $_.Exception.Message) -Level 'WARN'
            if ($useReportOnly -and -not $compatible) {
                throw
            }
            $script:CameraInventorySource = 'Get-VmsCamera (report error fallback)'
        }
    }

    # Auto: if report failed or returned nothing, always try Get-VmsCamera.
    if ($useAuto -and $script:CameraInventoryRows.Count -eq 0) {
        Write-ExportLog 'No camera rows from report path; running Get-VmsCamera collection...' -Level 'WARN'
        Import-CameraRowsFromVmsCamera -EnableFilter $EnableFilter
        if ($script:CameraInventorySource -eq 'Get-VmsCameraReport' -or $script:CameraInventorySource -eq 'none') {
            $script:CameraInventorySource = 'Get-VmsCamera (empty/error fallback)'
        }
    }

    # Report-only with empty result: still try camera cmdlets unless explicitly Report-only empty is ok.
    if ($useReportOnly -and $script:CameraInventoryRows.Count -eq 0) {
        Write-ExportLog 'CameraSource=Report returned 0 rows; attempting Get-VmsCamera rescue...' -Level 'WARN'
        Import-CameraRowsFromVmsCamera -EnableFilter $EnableFilter
        $script:CameraInventorySource = 'Get-VmsCamera (report-empty rescue)'
    }

    Write-ExportLog "Camera source: $($script:CameraInventorySource); rows=$($script:CameraInventoryRows.Count)"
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
$conn = $null
$exportRunId = $null
$root = Get-MilestoneRepoRoot
$resolvedSettingsPath = Get-MilestoneSettingsPath -Path $SettingsPath
$settings = Get-MilestoneSettings -Path $resolvedSettingsPath
$export = $settings.Export

$logDirSetting = Get-ExportSettingValue -Export $export -Name 'LogDirectory' -Default 'logs'
$logDirRelative = if (-not (Test-IsBlankValue $logDirSetting)) { [string]$logDirSetting } else { 'logs' }
$logDir = if ([System.IO.Path]::IsPathRooted($logDirRelative)) { $logDirRelative } else { Join-Path $root $logDirRelative }
if (-not (Test-Path -LiteralPath $logDir)) {
    New-Item -ItemType Directory -Path $logDir -Force | Out-Null
}
$script:LogFile = Join-Path $logDir ("export-{0:yyyyMMdd-HHmmss}.log" -f (Get-Date))

Write-ExportLog "Milestone inventory export starting (script $ScriptVersion)"
Write-ExportLog "Repo root: $root"
Write-ExportLog "Settings path: $resolvedSettingsPath"
Write-ExportLog ("Windows identity: {0}\{1}" -f $env:USERDOMAIN, $env:USERNAME)

Assert-MilestonePSTools

$connectionString = Get-MilestoneSqlConnectionString -Settings $settings

if ($WhatIf) {
    Write-ExportLog 'WhatIf: would run SQL preflight, create ExportRun, then export cameras/hardware.' -Level 'WHATIF'
    return
}

# 1) SQL preflight BEFORE any VMS work — proves Server/Database/auth/schema.
$conn = Test-MilestoneSqlPreflight `
    -ConnectionString $connectionString `
    -Settings $settings `
    -SettingsPath $resolvedSettingsPath `
    -Log { param($Message, $Level) Write-ExportLog -Message $Message -Level $(if ($Level) { $Level } else { 'INFO' }) }

$seenUtc = (Get-Date).ToUniversalTime()
$cameraUpserts = 0
$cameraSkipped = 0
$hardwareUpserts = 0
$hardwareSkipped = 0
$camerasAbsent = 0
$hardwareAbsent = 0
$cameras = New-Object System.Collections.Generic.List[object]
$hardwareRows = @()
$script:CameraInventorySource = 'none'

try {
    # 2) Create ExportRun immediately so failures still leave an audit row.
    $exportRunId = [long](Invoke-MilestoneSqlScalar -Connection $conn -CommandText @'
INSERT INTO dbo.ExportRun (StartedUtc, Status, HostName, ScriptVersion, Message)
OUTPUT INSERTED.ExportRunId
VALUES (@StartedUtc, @Status, @HostName, @ScriptVersion, @Message);
'@ -Parameters @{
        '@StartedUtc'    = $seenUtc
        '@Status'        = 'Running'
        '@HostName'      = $env:COMPUTERNAME
        '@ScriptVersion' = $ScriptVersion
        '@Message'       = "Preflight OK; starting VMS collect. Settings=$resolvedSettingsPath"
    })
    Write-ExportLog "ExportRunId=$exportRunId (created before VMS collect)"

    # 3) VMS connect + inventory collect
    if (-not $SkipConnect) {
        $connectScript = Join-Path $PSScriptRoot 'Connect-MilestoneVms.ps1'
        if ($ShowDialog) {
            & $connectScript -SettingsPath $resolvedSettingsPath -ShowDialog
        }
        else {
            & $connectScript -SettingsPath $resolvedSettingsPath
        }
    }

    $enableFilterSetting = Get-ExportSettingValue -Export $export -Name 'EnableFilter' -Default 'All'
    $enableFilter = if (-not (Test-IsBlankValue $enableFilterSetting)) { [string]$enableFilterSetting } else { 'All' }
    $includeRetention = [bool](Get-ExportSettingValue -Export $export -Name 'IncludeRetentionInfo' -Default $false)
    $includeRecordingStats = [bool](Get-ExportSettingValue -Export $export -Name 'IncludeRecordingStats' -Default $false)
    $markMissing = [bool](Get-ExportSettingValue -Export $export -Name 'MarkMissingAsAbsent' -Default $true)

    # Fallback-path enrichment (when Get-VmsCameraReport is unavailable).
    # Defaults ON when keys are absent from settings.json (older configs).
    # Set false explicitly to skip media begin/end or used-space lookups.
    $playbackSetting = Get-ExportSettingValue -Export $export -Name 'IncludePlaybackInfo' -Default $null
    if ($null -ne $playbackSetting) {
        $script:IncludePlaybackInfo = [bool]$playbackSetting
    }
    elseif ($includeRetention) {
        $script:IncludePlaybackInfo = $true
    }
    # else keep script default ($true)

    $usedSpaceSetting = Get-ExportSettingValue -Export $export -Name 'IncludeUsedSpace' -Default $null
    if ($null -ne $usedSpaceSetting) {
        $script:IncludeUsedSpace = [bool]$usedSpaceSetting
    }
    # else keep script default ($true)

    $deviceStatusSetting = Get-ExportSettingValue -Export $export -Name 'IncludeDeviceStatus' -Default $null
    if ($null -ne $deviceStatusSetting) {
        $script:IncludeDeviceStatus = [bool]$deviceStatusSetting
    }
    # else keep script default ($true)

    $script:CameraInventoryRows = New-Object System.Collections.Generic.List[object]
    $script:CameraInventorySource = 'none'
    Get-CameraInventoryRows `
        -EnableFilter $enableFilter `
        -IncludeRetentionInfo ([bool]$includeRetention) `
        -IncludeRecordingStats ([bool]$includeRecordingStats) `
        -ForceCameraCmdlet:$ForceCameraCmdlet `
        -CameraSource $CameraSource

    if ($script:PlaybackInfoAttempted -gt 0) {
        Write-ExportLog ("Get-PlaybackInfo: {0}/{1} succeeded." -f $script:PlaybackInfoSucceeded, $script:PlaybackInfoAttempted)
    }

    foreach ($row in @($script:CameraInventoryRows.ToArray())) {
        if ($null -eq $row) { continue }
        if (($row -is [System.Array] -or $row -is [System.Collections.IList]) -and -not ($row -is [string])) {
            Write-ExportLog 'Removing nested collection entry from camera inventory.' -Level 'WARN'
            foreach ($child in $row) {
                if ($null -eq $child) { continue }
                if (($child -is [System.Array] -or $child -is [System.Collections.IList]) -and -not ($child -is [string])) {
                    continue
                }
                [void]$cameras.Add($child)
            }
            continue
        }
        [void]$cameras.Add($row)
    }

    Write-ExportLog ("Cameras ready for MERGE: {0} (source={1})" -f $cameras.Count, $script:CameraInventorySource)
    if ($cameras.Count -gt 0) {
        $sample = $cameras[0]
        $sampleId = Get-RowObjectGuid -Object $sample -PropertyNames @('Id', 'CameraId')
        Write-ExportLog ("Camera sample: Name='{0}' Id='{1}' Type={2}" -f `
            (ConvertTo-SqlString (Get-PropertyValue $sample 'Name') 128), `
            $sampleId, `
            $sample.GetType().FullName)
        if (-not $sampleId) {
            Write-ExportLog 'WARNING: first camera row has no resolvable CameraId.' -Level 'WARN'
        }

        $mapKeys = @(
            'Channel', 'Enabled', 'HardwareName', 'HardwareId', 'Model', 'Address', 'MAC', 'Firmware',
            'Driver', 'RecorderName', 'RecorderId',
            'IsStarted', 'IsMotionDetected', 'IsRecording', 'IsInOverflow',
            'ErrorNotLicensed', 'ErrorNoConnection', 'StatusTime',
            'RecordingEnabled', 'RecordKeyframesOnly',
            'PrebufferEnabled', 'PrebufferSeconds', 'RecordingStorageName', 'RecordingPath',
            'ExpectedRetentionDays', 'MediaDatabaseBegin', 'MediaDatabaseEnd', 'UsedSpaceInGB',
            'ActualRetentionDays', 'MeetsRetentionPolicy',
            'ConfiguredLiveCodec', 'ConfiguredLiveResolution', 'ConfiguredLiveFPS'
        )
        $filled = @()
        $blank = @()
        foreach ($key in $mapKeys) {
            $val = Get-PropertyValue -Object $sample -Name $key
            if (Test-IsBlankValue $val) { $blank += $key } else { $filled += $key }
        }
        Write-ExportLog ("Camera sample mapped filled: {0}" -f ($(if ($filled) { $filled -join ', ' } else { '(none)' })))
        Write-ExportLog ("Camera sample mapped blank: {0}" -f ($(if ($blank) { $blank -join ', ' } else { '(none)' })))
    }

    if ($cameras.Count -eq 0 -and -not $AllowEmptyCameraExport) {
        throw @"
No cameras were collected from Milestone (source=$($script:CameraInventorySource), EnableFilter=$enableFilter).
ExportRunId=$exportRunId was written with Status=Failed.
Re-run with -ForceCameraCmdlet or -CameraSource Camera, or pass -AllowEmptyCameraExport if zero cameras is expected.
"@
    }

    Write-ExportLog "Collecting hardware (Get-VmsHardware, EnableFilter=$enableFilter)..."
    $hardwareItems = @(Get-VmsHardware -EnableFilter $enableFilter)
    $hardwareRows = @(foreach ($hw in $hardwareItems) {
        $mac = $null
        $firmware = $null
        try {
            $hwSettings = $hw | Get-HardwareSetting -ErrorAction Stop
            $mac = Get-FirstPropertyValue -Object $hwSettings -Names @('MacAddress', 'MACAddress', 'MAC', 'SerialNumber')
            $firmware = Get-FirstPropertyValue -Object $hwSettings -Names @('FirmwareVersion', 'Firmware', 'FirmwareName')
        }
        catch { }

        $parentName = $null
        $parentId = $null
        try {
            $parent = $hw | Get-VmsParentItem -ErrorAction Stop
            $parentName = Get-PropertyValue $parent 'Name'
            $parentId = Get-PropertyValue $parent 'Id'
        }
        catch { }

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
    })
    Write-ExportLog ("Hardware returned: {0}" -f $hardwareRows.Count)

    # 4) MERGE inventory
    $tx = $conn.BeginTransaction()
    try {
        foreach ($cam in $cameras) {
            $merged = [int](Merge-CameraRow -Connection $conn -Transaction $tx -Row $cam -ExportRunId $exportRunId -SeenUtc $seenUtc)
            if ($merged -gt 0) { $cameraUpserts += $merged } else { $cameraSkipped++ }
        }

        foreach ($hw in $hardwareRows) {
            $merged = [int](Merge-HardwareRow -Connection $conn -Transaction $tx -Row $hw -ExportRunId $exportRunId -SeenUtc $seenUtc)
            if ($merged -gt 0) { $hardwareUpserts += $merged } else { $hardwareSkipped++ }
        }

        if ($cameras.Count -gt 0 -and $cameraUpserts -eq 0) {
            throw @"
Collected $($cameras.Count) camera object(s) from $($script:CameraInventorySource) but MERGE wrote 0 dbo.Camera rows (skipped=$cameraSkipped).
Likely CameraId mapping failure. Confirm script version is $ScriptVersion.
"@
        }

        $dbCameraCountForRun = [int](Invoke-MilestoneSqlScalar -Connection $conn -Transaction $tx -CommandText @'
SELECT COUNT(*) FROM dbo.Camera WHERE LastExportRunId = @ExportRunId;
'@ -Parameters @{ '@ExportRunId' = $exportRunId })
        $dbHardwareCountForRun = [int](Invoke-MilestoneSqlScalar -Connection $conn -Transaction $tx -CommandText @'
SELECT COUNT(*) FROM dbo.Hardware WHERE LastExportRunId = @ExportRunId;
'@ -Parameters @{ '@ExportRunId' = $exportRunId })
        $dbCameraTotal = [int](Invoke-MilestoneSqlScalar -Connection $conn -Transaction $tx -CommandText 'SELECT COUNT(*) FROM dbo.Camera;')
        $dbHardwareTotal = [int](Invoke-MilestoneSqlScalar -Connection $conn -Transaction $tx -CommandText 'SELECT COUNT(*) FROM dbo.Hardware;')
        $dbNameCheck = [string](Invoke-MilestoneSqlScalar -Connection $conn -Transaction $tx -CommandText 'SELECT DB_NAME();')
        Write-ExportLog ("SQL verify: DB={0}; Camera(this run)={1}/total={2}; Hardware(this run)={3}/total={4}" -f `
            $dbNameCheck, $dbCameraCountForRun, $dbCameraTotal, $dbHardwareCountForRun, $dbHardwareTotal)

        if (-not $AllowEmptyCameraExport) {
            if ($cameraUpserts -eq 0 -or $dbCameraCountForRun -eq 0) {
                throw @"
Camera export verification failed (script $ScriptVersion).
Collected=$($cameras.Count); MERGE upserts=$cameraUpserts; skipped=$cameraSkipped;
SQL dbo.Camera rows with LastExportRunId=$exportRunId => $dbCameraCountForRun (DB=$dbNameCheck).
"@
            }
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

    $finalMessage = "Cameras=$($cameras.Count); CameraSource=$($script:CameraInventorySource); CameraSkipped=$cameraSkipped; Hardware=$($hardwareRows.Count); HardwareSkipped=$hardwareSkipped; verified in DB"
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
        '@Message'                = $finalMessage
        '@ExportRunId'            = $exportRunId
    })

    Write-ExportLog "Succeeded. Camera MERGE=$cameraUpserts (skipped=$cameraSkipped); Hardware MERGE=$hardwareUpserts (skipped=$hardwareSkipped)"
}
catch {
    Write-ExportLog ("FAILED: {0}" -f $_.Exception.Message) -Level 'ERROR'
    if ($conn -and $conn.State -eq 'Open' -and $exportRunId) {
        try {
            [void](Invoke-MilestoneSqlNonQuery -Connection $conn -CommandText @'
UPDATE dbo.ExportRun
SET CompletedUtc = @CompletedUtc,
    Status = @Status,
    CameraRowsUpserted = @CameraRowsUpserted,
    HardwareRowsUpserted = @HardwareRowsUpserted,
    Message = @Message
WHERE ExportRunId = @ExportRunId;
'@ -Parameters @{
                '@CompletedUtc'         = (Get-Date).ToUniversalTime()
                '@Status'               = 'Failed'
                '@CameraRowsUpserted'   = $cameraUpserts
                '@HardwareRowsUpserted' = $hardwareUpserts
                '@Message'              = (ConvertTo-SqlString $_.Exception.Message 2000)
                '@ExportRunId'          = $exportRunId
            })
            Write-ExportLog "ExportRunId=$exportRunId marked Failed in SQL."
        }
        catch {
            Write-ExportLog ("Could not update ExportRun failure row: {0}" -f $_.Exception.Message) -Level 'ERROR'
        }
    }
    elseif (-not $exportRunId) {
        Write-ExportLog 'No ExportRun row was created — failure happened during/before SQL preflight. Fix SQL connectivity/settings first.' -Level 'ERROR'
    }
    throw
}
finally {
    if ($conn) {
        try { $conn.Close(); $conn.Dispose() } catch { }
    }
}

Write-ExportLog "Log file: $script:LogFile"
