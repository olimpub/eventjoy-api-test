SET ANSI_NULLS ON;
SET QUOTED_IDENTIFIER ON;
GO

IF NOT EXISTS (SELECT 1 FROM sys.schemas WHERE name = N'AP')
    EXEC(N'CREATE SCHEMA [AP]');
GO

IF OBJECT_ID(N'[AP].[TrackReactions]', N'U') IS NULL
BEGIN
    CREATE TABLE [AP].[TrackReactions] (
        [Id]            BIGINT IDENTITY(1,1) NOT NULL CONSTRAINT [PK_AP_TrackReactions] PRIMARY KEY,
        [SetlistItemId] BIGINT NOT NULL CONSTRAINT [FK_AP_TrackReactions_SetlistItem] REFERENCES [AP].[SetlistItems]([Id]) ON DELETE CASCADE,
        [UserId]        BIGINT NULL,
        [DeviceKey]     NVARCHAR(128) NULL,
        [Value]         NVARCHAR(16) NOT NULL,
        [CreatedAt]     DATETIMEOFFSET(0) NOT NULL CONSTRAINT [DF_AP_TrackReactions_CreatedAt] DEFAULT (SYSDATETIMEOFFSET()),
        [UpdatedAt]     DATETIMEOFFSET(0) NOT NULL CONSTRAINT [DF_AP_TrackReactions_UpdatedAt] DEFAULT (SYSDATETIMEOFFSET()),
        CONSTRAINT [CK_AP_TrackReactions_Value] CHECK ([Value] IN (N'Like', N'Dislike')),
        CONSTRAINT [CK_AP_TrackReactions_Actor] CHECK ([UserId] IS NOT NULL OR NULLIF(LTRIM(RTRIM([DeviceKey])), N'') IS NOT NULL)
    );
END
GO

IF NOT EXISTS (
    SELECT 1 FROM sys.indexes
    WHERE name = N'UX_AP_TrackReactions_Item_User'
      AND object_id = OBJECT_ID(N'[AP].[TrackReactions]')
)
BEGIN
    CREATE UNIQUE NONCLUSTERED INDEX [UX_AP_TrackReactions_Item_User]
        ON [AP].[TrackReactions] ([SetlistItemId], [UserId])
        WHERE [UserId] IS NOT NULL;
END
GO

IF NOT EXISTS (
    SELECT 1 FROM sys.indexes
    WHERE name = N'UX_AP_TrackReactions_Item_Device'
      AND object_id = OBJECT_ID(N'[AP].[TrackReactions]')
)
BEGIN
    CREATE UNIQUE NONCLUSTERED INDEX [UX_AP_TrackReactions_Item_Device]
        ON [AP].[TrackReactions] ([SetlistItemId], [DeviceKey])
        WHERE [DeviceKey] IS NOT NULL;
END
GO
