SET ANSI_NULLS ON;
SET QUOTED_IDENTIFIER ON;
GO

IF NOT EXISTS (SELECT 1 FROM sys.schemas WHERE name = N'AP')
    EXEC(N'CREATE SCHEMA [AP]');
GO

IF OBJECT_ID(N'[AP].[SetlistItems]', N'U') IS NULL
BEGIN
    CREATE TABLE [AP].[SetlistItems] (
        [Id]                 BIGINT IDENTITY(1,1) NOT NULL CONSTRAINT [PK_AP_SetlistItems] PRIMARY KEY,
        [SessionId]          BIGINT NOT NULL CONSTRAINT [FK_AP_SetlistItems_Session] REFERENCES [AP].[AfterpartySessions]([Id]),
        [TrackId]            BIGINT NOT NULL CONSTRAINT [FK_AP_SetlistItems_Track] REFERENCES [AP].[Tracks]([Id]),
        [SortOrder]          INT NOT NULL,
        [Status]             NVARCHAR(20) NOT NULL CONSTRAINT [DF_AP_SetlistItems_Status] DEFAULT (N'Queued'),
        [LikeCount]          INT NOT NULL CONSTRAINT [DF_AP_SetlistItems_LikeCount] DEFAULT (0),
        [DislikeCount]       INT NOT NULL CONSTRAINT [DF_AP_SetlistItems_DislikeCount] DEFAULT (0),
        [Locked]             BIT NOT NULL CONSTRAINT [DF_AP_SetlistItems_Locked] DEFAULT (0),
        [AcceptedFromWishId] BIGINT NULL,
        [StartedAt]          DATETIMEOFFSET(0) NULL,
        [PlayedAt]           DATETIMEOFFSET(0) NULL,
        [CreatedAt]          DATETIMEOFFSET(0) NOT NULL CONSTRAINT [DF_AP_SetlistItems_CreatedAt] DEFAULT (SYSDATETIMEOFFSET()),
        [UpdatedAt]          DATETIMEOFFSET(0) NOT NULL CONSTRAINT [DF_AP_SetlistItems_UpdatedAt] DEFAULT (SYSDATETIMEOFFSET()),
        CONSTRAINT [CK_AP_SetlistItems_Status] CHECK ([Status] IN (N'Queued', N'Playing', N'Played', N'Skipped', N'Held')),
        CONSTRAINT [CK_AP_SetlistItems_LikeCount] CHECK ([LikeCount] >= 0),
        CONSTRAINT [CK_AP_SetlistItems_DislikeCount] CHECK ([DislikeCount] >= 0)
    );
END
GO

IF NOT EXISTS (
    SELECT 1 FROM sys.indexes
    WHERE name = N'IX_AP_SetlistItems_SessionId_SortOrder'
      AND object_id = OBJECT_ID(N'[AP].[SetlistItems]')
)
BEGIN
    CREATE NONCLUSTERED INDEX [IX_AP_SetlistItems_SessionId_SortOrder]
        ON [AP].[SetlistItems] ([SessionId], [SortOrder], [Id]);
END
GO

IF NOT EXISTS (
    SELECT 1 FROM sys.indexes
    WHERE name = N'UX_AP_SetlistItems_SessionId_Playing'
      AND object_id = OBJECT_ID(N'[AP].[SetlistItems]')
)
BEGIN
    CREATE UNIQUE NONCLUSTERED INDEX [UX_AP_SetlistItems_SessionId_Playing]
        ON [AP].[SetlistItems] ([SessionId])
        WHERE [Status] = N'Playing';
END
GO
