SET ANSI_NULLS ON;
SET QUOTED_IDENTIFIER ON;
GO

IF NOT EXISTS (SELECT 1 FROM sys.schemas WHERE name = N'AP')
    EXEC(N'CREATE SCHEMA [AP]');
GO

IF OBJECT_ID(N'[AP].[Wishes]', N'U') IS NULL
BEGIN
    CREATE TABLE [AP].[Wishes] (
        [Id]                    BIGINT IDENTITY(1,1) NOT NULL CONSTRAINT [PK_AP_Wishes] PRIMARY KEY,
        [SessionId]             BIGINT NOT NULL CONSTRAINT [FK_AP_Wishes_Session] REFERENCES [AP].[AfterpartySessions]([Id]),
        [TrackId]               BIGINT NULL CONSTRAINT [FK_AP_Wishes_Track] REFERENCES [AP].[Tracks]([Id]),
        [CatalogTrackId]        BIGINT NULL,
        [RawQuery]              NVARCHAR(500) NOT NULL,
        [Artist]                NVARCHAR(250) NULL,
        [Title]                 NVARCHAR(250) NULL,
        [NormalizedKey]         NVARCHAR(520) NULL,
        [SourceType]            NVARCHAR(20) NOT NULL CONSTRAINT [DF_AP_Wishes_SourceType] DEFAULT (N'Text'),
        [ExternalId]            NVARCHAR(100) NULL,
        [SpotifyTrackId]        NVARCHAR(64) NULL,
        [YouTubeVideoId]        NVARCHAR(32) NULL,
        [RequestedByUserId]     BIGINT NULL,
        [RequestedByDeviceKey]  NVARCHAR(128) NULL,
        [RequestedByName]       NVARCHAR(150) NULL,
        [Status]                NVARCHAR(20) NOT NULL CONSTRAINT [DF_AP_Wishes_Status] DEFAULT (N'Pending'),
        [LikeCount]             INT NOT NULL CONSTRAINT [DF_AP_Wishes_LikeCount] DEFAULT (0),
        [DislikeCount]          INT NOT NULL CONSTRAINT [DF_AP_Wishes_DislikeCount] DEFAULT (0),
        [VoteCount]             INT NOT NULL CONSTRAINT [DF_AP_Wishes_VoteCount] DEFAULT (0),
        [ResolvedSetlistItemId] BIGINT NULL CONSTRAINT [FK_AP_Wishes_ResolvedSetlistItem] REFERENCES [AP].[SetlistItems]([Id]),
        [CreatedAt]             DATETIMEOFFSET(0) NOT NULL CONSTRAINT [DF_AP_Wishes_CreatedAt] DEFAULT (SYSDATETIMEOFFSET()),
        [UpdatedAt]             DATETIMEOFFSET(0) NOT NULL CONSTRAINT [DF_AP_Wishes_UpdatedAt] DEFAULT (SYSDATETIMEOFFSET()),
        CONSTRAINT [CK_AP_Wishes_SourceType] CHECK ([SourceType] IN (N'Local', N'Spotify', N'YouTube', N'Text', N'Catalog', N'Deezer', N'Manual')),
        CONSTRAINT [CK_AP_Wishes_Status] CHECK ([Status] IN (N'Pending', N'Accepted', N'Rejected')),
        CONSTRAINT [CK_AP_Wishes_LikeCount] CHECK ([LikeCount] >= 0),
        CONSTRAINT [CK_AP_Wishes_DislikeCount] CHECK ([DislikeCount] >= 0)
    );
END
GO

-- Allow negative VoteCount (= Score = LikeCount - DislikeCount)
IF OBJECT_ID(N'[AP].[Wishes]', N'U') IS NOT NULL
   AND EXISTS (
       SELECT 1 FROM sys.check_constraints
       WHERE name = N'CK_AP_Wishes_VoteCount'
         AND parent_object_id = OBJECT_ID(N'[AP].[Wishes]')
   )
BEGIN
    ALTER TABLE [AP].[Wishes] DROP CONSTRAINT [CK_AP_Wishes_VoteCount];
END
GO

IF OBJECT_ID(N'[AP].[Wishes]', N'U') IS NOT NULL
   AND COL_LENGTH(N'AP.Wishes', N'LikeCount') IS NULL
BEGIN
    ALTER TABLE [AP].[Wishes]
        ADD [LikeCount] INT NOT NULL CONSTRAINT [DF_AP_Wishes_LikeCount] DEFAULT (0) WITH VALUES;
END
GO

IF OBJECT_ID(N'[AP].[Wishes]', N'U') IS NOT NULL
   AND NOT EXISTS (
       SELECT 1 FROM sys.check_constraints
       WHERE name = N'CK_AP_Wishes_LikeCount'
         AND parent_object_id = OBJECT_ID(N'[AP].[Wishes]')
   )
BEGIN
    ALTER TABLE [AP].[Wishes]
        ADD CONSTRAINT [CK_AP_Wishes_LikeCount] CHECK ([LikeCount] >= 0);
END
GO

IF OBJECT_ID(N'[AP].[Wishes]', N'U') IS NOT NULL
   AND COL_LENGTH(N'AP.Wishes', N'DislikeCount') IS NULL
BEGIN
    ALTER TABLE [AP].[Wishes]
        ADD [DislikeCount] INT NOT NULL CONSTRAINT [DF_AP_Wishes_DislikeCount] DEFAULT (0) WITH VALUES;
END
GO

IF OBJECT_ID(N'[AP].[Wishes]', N'U') IS NOT NULL
   AND NOT EXISTS (
       SELECT 1 FROM sys.check_constraints
       WHERE name = N'CK_AP_Wishes_DislikeCount'
         AND parent_object_id = OBJECT_ID(N'[AP].[Wishes]')
   )
BEGIN
    ALTER TABLE [AP].[Wishes]
        ADD CONSTRAINT [CK_AP_Wishes_DislikeCount] CHECK ([DislikeCount] >= 0);
END
GO

IF OBJECT_ID(N'[AP].[Wishes]', N'U') IS NOT NULL
   AND COL_LENGTH(N'AP.Wishes', N'CatalogTrackId') IS NULL
BEGIN
    ALTER TABLE [AP].[Wishes]
        ADD [CatalogTrackId] BIGINT NULL;
END
GO

IF OBJECT_ID(N'[AP].[Wishes]', N'U') IS NOT NULL
   AND OBJECT_ID(N'[AP].[CatalogTracks]', N'U') IS NOT NULL
   AND NOT EXISTS (
       SELECT 1 FROM sys.foreign_keys
       WHERE name = N'FK_AP_Wishes_CatalogTrack'
         AND parent_object_id = OBJECT_ID(N'[AP].[Wishes]')
   )
BEGIN
    ALTER TABLE [AP].[Wishes]
        ADD CONSTRAINT [FK_AP_Wishes_CatalogTrack]
        FOREIGN KEY ([CatalogTrackId]) REFERENCES [AP].[CatalogTracks]([Id]);
END
GO

IF OBJECT_ID(N'[AP].[Wishes]', N'U') IS NOT NULL
   AND COL_LENGTH(N'AP.Wishes', N'Artist') IS NULL
BEGIN
    ALTER TABLE [AP].[Wishes]
        ADD [Artist] NVARCHAR(250) NULL;
END
GO

IF OBJECT_ID(N'[AP].[Wishes]', N'U') IS NOT NULL
   AND COL_LENGTH(N'AP.Wishes', N'Title') IS NULL
BEGIN
    ALTER TABLE [AP].[Wishes]
        ADD [Title] NVARCHAR(250) NULL;
END
GO

IF OBJECT_ID(N'[AP].[Wishes]', N'U') IS NOT NULL
   AND COL_LENGTH(N'AP.Wishes', N'NormalizedKey') IS NULL
BEGIN
    ALTER TABLE [AP].[Wishes]
        ADD [NormalizedKey] NVARCHAR(520) NULL;
END
GO

IF NOT EXISTS (
    SELECT 1 FROM sys.indexes
    WHERE name = N'IX_AP_Wishes_SessionId_Status_Votes'
      AND object_id = OBJECT_ID(N'[AP].[Wishes]')
)
BEGIN
    CREATE NONCLUSTERED INDEX [IX_AP_Wishes_SessionId_Status_Votes]
        ON [AP].[Wishes] ([SessionId], [Status], [VoteCount] DESC, [CreatedAt] ASC, [Id] ASC);
END
GO

IF NOT EXISTS (
    SELECT 1 FROM sys.indexes
    WHERE name = N'UX_AP_Wishes_SessionId_Pending_Spotify'
      AND object_id = OBJECT_ID(N'[AP].[Wishes]')
)
BEGIN
    CREATE UNIQUE NONCLUSTERED INDEX [UX_AP_Wishes_SessionId_Pending_Spotify]
        ON [AP].[Wishes] ([SessionId], [SpotifyTrackId])
        WHERE [SpotifyTrackId] IS NOT NULL AND [Status] = N'Pending';
END
GO

IF NOT EXISTS (
    SELECT 1 FROM sys.indexes
    WHERE name = N'UX_AP_Wishes_SessionId_Pending_YouTube'
      AND object_id = OBJECT_ID(N'[AP].[Wishes]')
)
BEGIN
    CREATE UNIQUE NONCLUSTERED INDEX [UX_AP_Wishes_SessionId_Pending_YouTube]
        ON [AP].[Wishes] ([SessionId], [YouTubeVideoId])
        WHERE [YouTubeVideoId] IS NOT NULL AND [Status] = N'Pending';
END
GO

IF OBJECT_ID(N'[AP].[Wishes]', N'U') IS NOT NULL
   AND COL_LENGTH(N'AP.Wishes', N'ExternalId') IS NULL
BEGIN
    ALTER TABLE [AP].[Wishes]
        ADD [ExternalId] NVARCHAR(100) NULL;
END
GO

IF OBJECT_ID(N'[AP].[Wishes]', N'U') IS NOT NULL
BEGIN
    IF EXISTS (
        SELECT 1 FROM sys.check_constraints
        WHERE name = N'CK_AP_Wishes_SourceType'
          AND parent_object_id = OBJECT_ID(N'[AP].[Wishes]')
    )
    BEGIN
        ALTER TABLE [AP].[Wishes] DROP CONSTRAINT [CK_AP_Wishes_SourceType];
    END

    ALTER TABLE [AP].[Wishes]
        ADD CONSTRAINT [CK_AP_Wishes_SourceType] CHECK (
            [SourceType] IN (N'Local', N'Spotify', N'YouTube', N'Text', N'Catalog', N'Deezer', N'Manual')
        );
END
GO

IF OBJECT_ID(N'[AP].[Wishes]', N'U') IS NOT NULL
   AND NOT EXISTS (
       SELECT 1 FROM sys.indexes
       WHERE name = N'UX_AP_Wishes_SessionId_Pending_ExternalId'
         AND object_id = OBJECT_ID(N'[AP].[Wishes]')
   )
BEGIN
    CREATE UNIQUE NONCLUSTERED INDEX [UX_AP_Wishes_SessionId_Pending_ExternalId]
        ON [AP].[Wishes] ([SessionId], [ExternalId])
        WHERE [ExternalId] IS NOT NULL AND [Status] = N'Pending';
END
GO
