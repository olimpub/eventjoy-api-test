SET ANSI_NULLS ON;
SET QUOTED_IDENTIFIER ON;
GO

IF NOT EXISTS (SELECT 1 FROM sys.schemas WHERE name = N'AP')
    EXEC(N'CREATE SCHEMA [AP]');
GO

IF OBJECT_ID(N'[AP].[CatalogTracks]', N'U') IS NULL
BEGIN
    CREATE TABLE [AP].[CatalogTracks] (
        [Id]              BIGINT IDENTITY(1,1) NOT NULL CONSTRAINT [PK_AP_CatalogTracks] PRIMARY KEY,
        [Artist]          NVARCHAR(250) NOT NULL,
        [Title]           NVARCHAR(250) NOT NULL,
        [IsHungarian]     BIT NOT NULL CONSTRAINT [DF_AP_CatalogTracks_IsHungarian] DEFAULT (0),
        [EraCode]         NVARCHAR(50) NULL CONSTRAINT [FK_AP_CatalogTracks_Era] REFERENCES [AP].[CatalogEras]([Code]),
        [GenreCode]       NVARCHAR(50) NULL CONSTRAINT [FK_AP_CatalogTracks_Genre] REFERENCES [AP].[CatalogGenres]([Code]),
        [PopularityScore] TINYINT NULL CONSTRAINT [CK_AP_CatalogTracks_PopularityScore] CHECK ([PopularityScore] IS NULL OR ([PopularityScore] BETWEEN 0 AND 100)),
        [SourceFileName]  NVARCHAR(260) NULL,
        [YouTubeVideoId]  NVARCHAR(32) NULL,
        [MediaBlobUrl]    NVARCHAR(512) NULL,
        [ActiveFlg]       BIT NOT NULL CONSTRAINT [DF_AP_CatalogTracks_ActiveFlg] DEFAULT (1),
        [CreatedAt]       DATETIMEOFFSET(0) NOT NULL CONSTRAINT [DF_AP_CatalogTracks_CreatedAt] DEFAULT (SYSDATETIMEOFFSET()),
        [UpdatedAt]       DATETIMEOFFSET(0) NOT NULL CONSTRAINT [DF_AP_CatalogTracks_UpdatedAt] DEFAULT (SYSDATETIMEOFFSET())
    );
END
GO

IF OBJECT_ID(N'[AP].[CatalogTracks]', N'U') IS NOT NULL
   AND COL_LENGTH(N'AP.CatalogTracks', N'PopularityScore') IS NULL
BEGIN
    ALTER TABLE [AP].[CatalogTracks]
        ADD [PopularityScore] TINYINT NULL;
END
GO

IF OBJECT_ID(N'[AP].[CatalogTracks]', N'U') IS NOT NULL
   AND NOT EXISTS (
       SELECT 1 FROM sys.check_constraints
       WHERE name = N'CK_AP_CatalogTracks_PopularityScore'
         AND parent_object_id = OBJECT_ID(N'[AP].[CatalogTracks]')
   )
BEGIN
    ALTER TABLE [AP].[CatalogTracks]
        ADD CONSTRAINT [CK_AP_CatalogTracks_PopularityScore]
        CHECK ([PopularityScore] IS NULL OR ([PopularityScore] BETWEEN 0 AND 100));
END
GO

IF OBJECT_ID(N'[AP].[CatalogTracks]', N'U') IS NOT NULL
   AND COL_LENGTH(N'AP.CatalogTracks', N'SourceFileName') IS NULL
BEGIN
    ALTER TABLE [AP].[CatalogTracks]
        ADD [SourceFileName] NVARCHAR(260) NULL;
END
GO

IF OBJECT_ID(N'[AP].[CatalogTracks]', N'U') IS NOT NULL
   AND COL_LENGTH(N'AP.CatalogTracks', N'SourceFileName') IS NOT NULL
   AND COL_LENGTH(N'AP.CatalogTracks', N'SourceFileName') <> 520
BEGIN
    IF NOT EXISTS (SELECT 1 FROM [AP].[CatalogTracks] WHERE LEN([SourceFileName]) > 260)
    BEGIN
        ALTER TABLE [AP].[CatalogTracks]
            ALTER COLUMN [SourceFileName] NVARCHAR(260) NULL;
    END
END
GO

IF OBJECT_ID(N'[AP].[CatalogTracks]', N'U') IS NOT NULL
   AND COL_LENGTH(N'AP.CatalogTracks', N'YouTubeVideoId') IS NULL
BEGIN
    ALTER TABLE [AP].[CatalogTracks]
        ADD [YouTubeVideoId] NVARCHAR(32) NULL;
END
GO

IF OBJECT_ID(N'[AP].[CatalogTracks]', N'U') IS NOT NULL
   AND COL_LENGTH(N'AP.CatalogTracks', N'MediaBlobUrl') IS NULL
BEGIN
    ALTER TABLE [AP].[CatalogTracks]
        ADD [MediaBlobUrl] NVARCHAR(512) NULL;
END
GO

IF NOT EXISTS (
    SELECT 1 FROM sys.indexes
    WHERE name = N'UX_AP_CatalogTracks_Artist_Title_Active'
      AND object_id = OBJECT_ID(N'[AP].[CatalogTracks]')
)
BEGIN
    CREATE UNIQUE NONCLUSTERED INDEX [UX_AP_CatalogTracks_Artist_Title_Active]
        ON [AP].[CatalogTracks] ([Artist], [Title])
        WHERE [ActiveFlg] = 1;
END
GO

IF NOT EXISTS (
    SELECT 1 FROM sys.indexes
    WHERE name = N'IX_AP_CatalogTracks_Era_Genre_Hungarian'
      AND object_id = OBJECT_ID(N'[AP].[CatalogTracks]')
)
BEGIN
    CREATE NONCLUSTERED INDEX [IX_AP_CatalogTracks_Era_Genre_Hungarian]
        ON [AP].[CatalogTracks] ([EraCode], [GenreCode], [IsHungarian]);
END
GO

IF NOT EXISTS (
    SELECT 1 FROM sys.indexes
    WHERE name = N'IX_AP_CatalogTracks_Artist_Title'
      AND object_id = OBJECT_ID(N'[AP].[CatalogTracks]')
)
BEGIN
    CREATE NONCLUSTERED INDEX [IX_AP_CatalogTracks_Artist_Title]
        ON [AP].[CatalogTracks] ([Artist], [Title]);
END
GO

IF NOT EXISTS (
    SELECT 1 FROM sys.indexes
    WHERE name = N'IX_AP_CatalogTracks_PopularityScore'
      AND object_id = OBJECT_ID(N'[AP].[CatalogTracks]')
)
BEGIN
    CREATE NONCLUSTERED INDEX [IX_AP_CatalogTracks_PopularityScore]
        ON [AP].[CatalogTracks] ([PopularityScore] DESC, [Artist] ASC, [Title] ASC)
        WHERE [ActiveFlg] = 1;
END
GO
