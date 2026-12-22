/*
  Idempotent schema for Milestone camera / hardware inventory exports.
  Target: SQL Server host FOXUSWDMSDB308.corp.fox, database MilestoneReports
  (reporting DB only — never XProtect DBs).
*/

SET NOCOUNT ON;
SET XACT_ABORT ON;

IF OBJECT_ID(N'dbo.ExportRun', N'U') IS NULL
BEGIN
    CREATE TABLE dbo.ExportRun
    (
        ExportRunId           BIGINT IDENTITY(1,1) NOT NULL CONSTRAINT PK_ExportRun PRIMARY KEY,
        StartedUtc            DATETIME2(3)         NOT NULL,
        CompletedUtc          DATETIME2(3)         NULL,
        Status                NVARCHAR(32)         NOT NULL,
        CameraRowsUpserted    INT                  NOT NULL CONSTRAINT DF_ExportRun_CameraRows DEFAULT (0),
        HardwareRowsUpserted  INT                  NOT NULL CONSTRAINT DF_ExportRun_HardwareRows DEFAULT (0),
        CamerasMarkedAbsent   INT                  NOT NULL CONSTRAINT DF_ExportRun_CamerasAbsent DEFAULT (0),
        HardwareMarkedAbsent  INT                  NOT NULL CONSTRAINT DF_ExportRun_HardwareAbsent DEFAULT (0),
        Message               NVARCHAR(2000)       NULL,
        HostName              NVARCHAR(256)        NULL,
        ScriptVersion         NVARCHAR(32)         NULL
    );
END;
GO

IF OBJECT_ID(N'dbo.Camera', N'U') IS NULL
BEGIN
    CREATE TABLE dbo.Camera
    (
        CameraId                      UNIQUEIDENTIFIER NOT NULL CONSTRAINT PK_Camera PRIMARY KEY,
        Name                          NVARCHAR(512)    NULL,
        Channel                       INT              NULL,
        Enabled                       BIT              NULL,
        State                         NVARCHAR(128)    NULL,
        LastModified                  DATETIME2(3)     NULL,
        IsStarted                     BIT              NULL,
        IsMotionDetected              BIT              NULL,
        IsRecording                   BIT              NULL,
        IsInOverflow                  BIT              NULL,
        ErrorNotLicensed              BIT              NULL,
        ErrorNoConnection             BIT              NULL,
        StatusTime                    DATETIME2(3)     NULL,
        GpsCoordinates                NVARCHAR(128)    NULL,
        HardwareName                  NVARCHAR(512)    NULL,
        HardwareId                    UNIQUEIDENTIFIER NULL,
        Model                         NVARCHAR(256)    NULL,
        Address                       NVARCHAR(1024)   NULL,
        MAC                           NVARCHAR(64)     NULL,
        Firmware                      NVARCHAR(256)    NULL,
        DriverFamily                  NVARCHAR(256)    NULL,
        Driver                        NVARCHAR(256)    NULL,
        RecorderName                  NVARCHAR(512)    NULL,
        RecorderUri                   NVARCHAR(1024)   NULL,
        RecorderId                    UNIQUEIDENTIFIER NULL,
        LiveStream                    NVARCHAR(256)    NULL,
        LiveStreamMode                NVARCHAR(64)     NULL,
        ConfiguredLiveResolution      NVARCHAR(64)     NULL,
        ConfiguredLiveCodec           NVARCHAR(64)     NULL,
        ConfiguredLiveFPS             NVARCHAR(64)     NULL,
        RecordedStream                NVARCHAR(256)    NULL,
        RecordedStreamMode            NVARCHAR(64)     NULL,
        ConfiguredRecordedResolution  NVARCHAR(64)     NULL,
        ConfiguredRecordedCodec       NVARCHAR(64)     NULL,
        ConfiguredRecordedFPS         NVARCHAR(64)     NULL,
        RecordingEnabled              BIT              NULL,
        RecordKeyframesOnly           BIT              NULL,
        PrebufferEnabled              BIT              NULL,
        PrebufferSeconds              INT              NULL,
        RecordingStorageName          NVARCHAR(512)    NULL,
        RecordingPath                 NVARCHAR(1024)   NULL,
        ExpectedRetentionDays         INT              NULL,
        PercentRecordedOneWeek        FLOAT            NULL,
        MediaDatabaseBegin            DATETIME2(3)     NULL,
        MediaDatabaseEnd              DATETIME2(3)     NULL,
        UsedSpaceInGB                 FLOAT            NULL,
        ActualRetentionDays           FLOAT            NULL,
        MeetsRetentionPolicy          BIT              NULL,
        MotionEnabled                 BIT              NULL,
        PrivacyMaskEnabled            BIT              NULL,
        IsPresentInLastExport         BIT              NOT NULL CONSTRAINT DF_Camera_IsPresent DEFAULT (1),
        FirstSeenUtc                  DATETIME2(3)     NOT NULL,
        LastSeenUtc                   DATETIME2(3)     NOT NULL,
        LastExportRunId               BIGINT           NULL
    );

    CREATE INDEX IX_Camera_HardwareId ON dbo.Camera (HardwareId);
    CREATE INDEX IX_Camera_RecorderId ON dbo.Camera (RecorderId);
    CREATE INDEX IX_Camera_IsPresent ON dbo.Camera (IsPresentInLastExport);
END;
GO

IF OBJECT_ID(N'dbo.Hardware', N'U') IS NULL
BEGIN
    CREATE TABLE dbo.Hardware
    (
        HardwareId              UNIQUEIDENTIFIER NOT NULL CONSTRAINT PK_Hardware PRIMARY KEY,
        Name                    NVARCHAR(512)    NULL,
        Description             NVARCHAR(1024)   NULL,
        Enabled                 BIT              NULL,
        Address                 NVARCHAR(1024)   NULL,
        AddressHost             NVARCHAR(256)    NULL,
        Model                   NVARCHAR(256)    NULL,
        Username                NVARCHAR(256)    NULL,
        MACAddress              NVARCHAR(64)     NULL,
        Firmware                NVARCHAR(256)    NULL,
        DriverNumber            INT              NULL,
        DriverName              NVARCHAR(256)    NULL,
        RecordingServerName     NVARCHAR(512)    NULL,
        RecordingServerId       UNIQUEIDENTIFIER NULL,
        IsPresentInLastExport   BIT              NOT NULL CONSTRAINT DF_Hardware_IsPresent DEFAULT (1),
        FirstSeenUtc            DATETIME2(3)     NOT NULL,
        LastSeenUtc             DATETIME2(3)     NOT NULL,
        LastExportRunId         BIGINT           NULL
    );

    CREATE INDEX IX_Hardware_RecordingServerId ON dbo.Hardware (RecordingServerId);
    CREATE INDEX IX_Hardware_IsPresent ON dbo.Hardware (IsPresentInLastExport);
    CREATE INDEX IX_Hardware_AddressHost ON dbo.Hardware (AddressHost);
END;
GO

PRINT 'MilestoneReports schema is ready.';
