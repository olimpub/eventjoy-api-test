SET ANSI_NULLS ON;
SET QUOTED_IDENTIFIER ON;
GO

IF NOT EXISTS (SELECT 1 FROM sys.schemas WHERE name = N'AP')
    EXEC(N'CREATE SCHEMA [AP]');
GO

IF OBJECT_ID(N'[AP].[YouTubeSearchCache]', N'U') IS NULL
BEGIN
    CREATE TABLE [AP].[YouTubeSearchCache] (
        [Id]              BIGINT IDENTITY(1,1) NOT NULL CONSTRAINT [PK_AP_YouTubeSearchCache] PRIMARY KEY,
        [NormalizedQuery] NVARCHAR(200) NOT NULL,
        [MaxResults]      INT NOT NULL,
        [ItemsJson]       NVARCHAR(MAX) NOT NULL,
        [CreatedAtUtc]    DATETIMEOFFSET(0) NOT NULL CONSTRAINT [DF_AP_YouTubeSearchCache_CreatedAtUtc] DEFAULT (SYSDATETIMEOFFSET()),
        [ExpiresAtUtc]    DATETIMEOFFSET(0) NOT NULL
    );
END
GO

IF NOT EXISTS (
    SELECT 1 FROM sys.indexes
    WHERE name = N'UX_AP_YouTubeSearchCache_Query_Max'
      AND object_id = OBJECT_ID(N'[AP].[YouTubeSearchCache]')
)
BEGIN
    CREATE UNIQUE NONCLUSTERED INDEX [UX_AP_YouTubeSearchCache_Query_Max]
        ON [AP].[YouTubeSearchCache] ([NormalizedQuery], [MaxResults]);
END
GO

IF NOT EXISTS (
    SELECT 1 FROM sys.indexes
    WHERE name = N'IX_AP_YouTubeSearchCache_ExpiresAtUtc'
      AND object_id = OBJECT_ID(N'[AP].[YouTubeSearchCache]')
)
BEGIN
    CREATE NONCLUSTERED INDEX [IX_AP_YouTubeSearchCache_ExpiresAtUtc]
        ON [AP].[YouTubeSearchCache] ([ExpiresAtUtc]);
END
GO
