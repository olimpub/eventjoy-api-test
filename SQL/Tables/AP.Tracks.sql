SET ANSI_NULLS ON;
SET QUOTED_IDENTIFIER ON;
GO

IF NOT EXISTS (SELECT 1 FROM sys.schemas WHERE name = N'AP')
    EXEC(N'CREATE SCHEMA [AP]');
GO

IF OBJECT_ID(N'[AP].[Tracks]', N'U') IS NULL
BEGIN
    CREATE TABLE [AP].[Tracks] (
        [Id]              BIGINT IDENTITY(1,1) NOT NULL CONSTRAINT [PK_AP_Tracks] PRIMARY KEY,
        [EventId]         BIGINT NULL CONSTRAINT [FK_AP_Tracks_Event] REFERENCES [EJ].[tblEvent]([id]),
        [Title]           NVARCHAR(250) NOT NULL,
        [Artist]          NVARCHAR(250) NOT NULL CONSTRAINT [DF_AP_Tracks_Artist] DEFAULT (N''),
        [Bpm]             INT NULL,
        [Genre]           NVARCHAR(100) NULL,
        [Era]             NVARCHAR(50) NULL,
        [EnergyScore]     TINYINT NULL,
        [SourceType]      NVARCHAR(20) NOT NULL CONSTRAINT [DF_AP_Tracks_SourceType] DEFAULT (N'Local'),
        [LocalFilePath]   NVARCHAR(500) NULL,
        [SpotifyTrackId]   NVARCHAR(64) NULL,
        [YouTubeVideoId]   NVARCHAR(32) NULL,
        [AudioSearchQuery] NVARCHAR(300) NULL,
        [DurationSeconds]  INT NULL,
        [CatalogTrackId]  BIGINT NULL,
        [ActiveFlg]       BIT NOT NULL CONSTRAINT [DF_AP_Tracks_ActiveFlg] DEFAULT (1),
        [CreatedAt]       DATETIMEOFFSET(0) NOT NULL CONSTRAINT [DF_AP_Tracks_CreatedAt] DEFAULT (SYSDATETIMEOFFSET()),
        CONSTRAINT [CK_AP_Tracks_SourceType] CHECK ([SourceType] IN (N'Local', N'Spotify', N'YouTube', N'Text')),
        CONSTRAINT [CK_AP_Tracks_EnergyScore] CHECK ([EnergyScore] IS NULL OR ([EnergyScore] BETWEEN 1 AND 100)),
        CONSTRAINT [CK_AP_Tracks_Bpm] CHECK ([Bpm] IS NULL OR ([Bpm] BETWEEN 20 AND 300)),
        CONSTRAINT [CK_AP_Tracks_DurationSeconds] CHECK ([DurationSeconds] IS NULL OR [DurationSeconds] > 0)
    );
END
GO

IF NOT EXISTS (
    SELECT 1 FROM sys.indexes
    WHERE name = N'IX_AP_Tracks_EventId_Title_Artist'
      AND object_id = OBJECT_ID(N'[AP].[Tracks]')
)
BEGIN
    CREATE NONCLUSTERED INDEX [IX_AP_Tracks_EventId_Title_Artist]
        ON [AP].[Tracks] ([EventId], [ActiveFlg], [Title], [Artist]);
END
GO

IF NOT EXISTS (
    SELECT 1 FROM sys.indexes
    WHERE name = N'IX_AP_Tracks_SpotifyTrackId'
      AND object_id = OBJECT_ID(N'[AP].[Tracks]')
)
BEGIN
    CREATE NONCLUSTERED INDEX [IX_AP_Tracks_SpotifyTrackId]
        ON [AP].[Tracks] ([SpotifyTrackId], [EventId])
        WHERE [SpotifyTrackId] IS NOT NULL;
END
GO

IF NOT EXISTS (
    SELECT 1 FROM sys.indexes
    WHERE name = N'IX_AP_Tracks_YouTubeVideoId'
      AND object_id = OBJECT_ID(N'[AP].[Tracks]')
)
BEGIN
    CREATE NONCLUSTERED INDEX [IX_AP_Tracks_YouTubeVideoId]
        ON [AP].[Tracks] ([YouTubeVideoId], [EventId])
        WHERE [YouTubeVideoId] IS NOT NULL;
END
GO

IF OBJECT_ID(N'[AP].[Tracks]', N'U') IS NOT NULL
   AND COL_LENGTH(N'AP.Tracks', N'CatalogTrackId') IS NULL
BEGIN
    ALTER TABLE [AP].[Tracks]
        ADD [CatalogTrackId] BIGINT NULL;
END
GO

IF OBJECT_ID(N'[AP].[Tracks]', N'U') IS NOT NULL
   AND OBJECT_ID(N'[AP].[CatalogTracks]', N'U') IS NOT NULL
   AND NOT EXISTS (
       SELECT 1 FROM sys.foreign_keys
       WHERE name = N'FK_AP_Tracks_CatalogTrack'
         AND parent_object_id = OBJECT_ID(N'[AP].[Tracks]')
   )
BEGIN
    ALTER TABLE [AP].[Tracks]
        ADD CONSTRAINT [FK_AP_Tracks_CatalogTrack]
        FOREIGN KEY ([CatalogTrackId]) REFERENCES [AP].[CatalogTracks]([Id]);
END
GO

IF OBJECT_ID(N'[AP].[Tracks]', N'U') IS NOT NULL
   AND NOT EXISTS (
       SELECT 1 FROM sys.indexes
       WHERE name = N'IX_AP_Tracks_CatalogTrackId'
         AND object_id = OBJECT_ID(N'[AP].[Tracks]')
   )
BEGIN
    CREATE NONCLUSTERED INDEX [IX_AP_Tracks_CatalogTrackId]
        ON [AP].[Tracks] ([CatalogTrackId], [EventId])
        WHERE [CatalogTrackId] IS NOT NULL;
END
GO

IF OBJECT_ID(N'[AP].[Tracks]', N'U') IS NOT NULL
   AND COL_LENGTH(N'AP.Tracks', N'AudioSearchQuery') IS NULL
BEGIN
    ALTER TABLE [AP].[Tracks]
        ADD [AudioSearchQuery] NVARCHAR(300) NULL;
END
GO

-- Ensure CK_AP_Tracks_SourceType does NOT require YouTubeVideoId IS NOT NULL
IF OBJECT_ID(N'[AP].[Tracks]', N'U') IS NOT NULL
BEGIN
    IF EXISTS (
        SELECT 1 FROM sys.check_constraints
        WHERE name = N'CK_AP_Tracks_SourceType'
          AND parent_object_id = OBJECT_ID(N'[AP].[Tracks]')
    )
    BEGIN
        ALTER TABLE [AP].[Tracks] DROP CONSTRAINT [CK_AP_Tracks_SourceType];
    END

    ALTER TABLE [AP].[Tracks]
        ADD CONSTRAINT [CK_AP_Tracks_SourceType] CHECK ([SourceType] IN (N'Local', N'Spotify', N'YouTube', N'Text'));
END
GO

IF OBJECT_ID(N'[AP].[Tracks]', N'U') IS NOT NULL
   AND NOT EXISTS (
       SELECT 1 FROM sys.indexes
       WHERE name = N'IX_AP_Tracks_WorkerAudioQueue'
         AND object_id = OBJECT_ID(N'[AP].[Tracks]')
   )
BEGIN
    CREATE NONCLUSTERED INDEX [IX_AP_Tracks_WorkerAudioQueue]
        ON [AP].[Tracks] ([SourceType], [ActiveFlg], [Id])
        INCLUDE ([LocalFilePath], [YouTubeVideoId], [AudioSearchQuery])
        WHERE [SourceType] = N'YouTube' AND [ActiveFlg] = 1;
END
GO
