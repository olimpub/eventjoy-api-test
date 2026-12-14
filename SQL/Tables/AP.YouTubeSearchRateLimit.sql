SET ANSI_NULLS ON;
SET QUOTED_IDENTIFIER ON;
GO

IF NOT EXISTS (SELECT 1 FROM sys.schemas WHERE name = N'AP')
    EXEC(N'CREATE SCHEMA [AP]');
GO

IF OBJECT_ID(N'[AP].[YouTubeSearchRateLimit]', N'U') IS NULL
BEGIN
    CREATE TABLE [AP].[YouTubeSearchRateLimit] (
        [Id]          BIGINT IDENTITY(1,1) NOT NULL CONSTRAINT [PK_AP_YouTubeSearchRateLimit] PRIMARY KEY,
        [EventId]     BIGINT NOT NULL,
        [ActorKey]    NVARCHAR(160) NOT NULL,
        [RequestedAt] DATETIMEOFFSET(0) NOT NULL CONSTRAINT [DF_AP_YouTubeSearchRateLimit_RequestedAt] DEFAULT (SYSDATETIMEOFFSET())
    );
END
GO

IF NOT EXISTS (
    SELECT 1 FROM sys.indexes
    WHERE name = N'IX_AP_YouTubeSearchRateLimit_Lookup'
      AND object_id = OBJECT_ID(N'[AP].[YouTubeSearchRateLimit]')
)
BEGIN
    CREATE NONCLUSTERED INDEX [IX_AP_YouTubeSearchRateLimit_Lookup]
        ON [AP].[YouTubeSearchRateLimit] ([EventId], [ActorKey], [RequestedAt] DESC);
END
GO
