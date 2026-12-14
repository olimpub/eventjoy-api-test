SET ANSI_NULLS ON;
SET QUOTED_IDENTIFIER ON;
GO

IF NOT EXISTS (SELECT 1 FROM sys.schemas WHERE name = N'AP')
    EXEC(N'CREATE SCHEMA [AP]');
GO

IF OBJECT_ID(N'[AP].[WishVotes]', N'U') IS NULL
BEGIN
    CREATE TABLE [AP].[WishVotes] (
        [Id]        BIGINT IDENTITY(1,1) NOT NULL CONSTRAINT [PK_AP_WishVotes] PRIMARY KEY,
        [WishId]    BIGINT NOT NULL CONSTRAINT [FK_AP_WishVotes_Wish] REFERENCES [AP].[Wishes]([Id]) ON DELETE CASCADE,
        [UserId]    BIGINT NULL,
        [DeviceKey] NVARCHAR(128) NULL,
        [Value]     NVARCHAR(16) NOT NULL CONSTRAINT [DF_AP_WishVotes_Value] DEFAULT (N'Like'),
        [CreatedAt] DATETIMEOFFSET(0) NOT NULL CONSTRAINT [DF_AP_WishVotes_CreatedAt] DEFAULT (SYSDATETIMEOFFSET()),
        [UpdatedAt] DATETIMEOFFSET(0) NOT NULL CONSTRAINT [DF_AP_WishVotes_UpdatedAt] DEFAULT (SYSDATETIMEOFFSET()),
        CONSTRAINT [CK_AP_WishVotes_Value] CHECK ([Value] IN (N'Like', N'Dislike')),
        CONSTRAINT [CK_AP_WishVotes_Actor] CHECK ([UserId] IS NOT NULL OR NULLIF(LTRIM(RTRIM([DeviceKey])), N'') IS NOT NULL)
    );
END
GO

IF OBJECT_ID(N'[AP].[WishVotes]', N'U') IS NOT NULL
   AND COL_LENGTH(N'AP.WishVotes', N'Value') IS NULL
BEGIN
    ALTER TABLE [AP].[WishVotes]
        ADD [Value] NVARCHAR(16) NOT NULL
            CONSTRAINT [DF_AP_WishVotes_Value] DEFAULT (N'Like') WITH VALUES;
END
GO

IF OBJECT_ID(N'[AP].[WishVotes]', N'U') IS NOT NULL
   AND NOT EXISTS (
       SELECT 1 FROM sys.check_constraints
       WHERE name = N'CK_AP_WishVotes_Value'
         AND parent_object_id = OBJECT_ID(N'[AP].[WishVotes]')
   )
BEGIN
    ALTER TABLE [AP].[WishVotes]
        ADD CONSTRAINT [CK_AP_WishVotes_Value] CHECK ([Value] IN (N'Like', N'Dislike'));
END
GO

IF OBJECT_ID(N'[AP].[WishVotes]', N'U') IS NOT NULL
   AND COL_LENGTH(N'AP.WishVotes', N'UpdatedAt') IS NULL
BEGIN
    ALTER TABLE [AP].[WishVotes]
        ADD [UpdatedAt] DATETIMEOFFSET(0) NOT NULL
            CONSTRAINT [DF_AP_WishVotes_UpdatedAt] DEFAULT (SYSDATETIMEOFFSET()) WITH VALUES;
END
GO

IF NOT EXISTS (
    SELECT 1 FROM sys.indexes
    WHERE name = N'UX_AP_WishVotes_Wish_User'
      AND object_id = OBJECT_ID(N'[AP].[WishVotes]')
)
BEGIN
    CREATE UNIQUE NONCLUSTERED INDEX [UX_AP_WishVotes_Wish_User]
        ON [AP].[WishVotes] ([WishId], [UserId])
        WHERE [UserId] IS NOT NULL;
END
GO

IF NOT EXISTS (
    SELECT 1 FROM sys.indexes
    WHERE name = N'UX_AP_WishVotes_Wish_Device'
      AND object_id = OBJECT_ID(N'[AP].[WishVotes]')
)
BEGIN
    CREATE UNIQUE NONCLUSTERED INDEX [UX_AP_WishVotes_Wish_Device]
        ON [AP].[WishVotes] ([WishId], [DeviceKey])
        WHERE [DeviceKey] IS NOT NULL;
END
GO
