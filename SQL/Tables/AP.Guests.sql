SET ANSI_NULLS ON;
SET QUOTED_IDENTIFIER ON;
GO

IF NOT EXISTS (SELECT 1 FROM sys.schemas WHERE name = N'AP')
    EXEC(N'CREATE SCHEMA [AP]');
GO

IF OBJECT_ID(N'[AP].[Guests]', N'U') IS NULL
BEGIN
    CREATE TABLE [AP].[Guests] (
        [Id]                 BIGINT IDENTITY(1,1) NOT NULL CONSTRAINT [PK_AP_Guests] PRIMARY KEY,
        [EventId]            BIGINT NOT NULL CONSTRAINT [FK_AP_Guests_Event] REFERENCES [EJ].[tblEvent]([id]),
        [DeviceKey]          NVARCHAR(128) NOT NULL,
        [Nickname]           NVARCHAR(20) NOT NULL,
        [NormalizedNickname] NVARCHAR(20) NOT NULL,
        [GuestToken]         NVARCHAR(128) NOT NULL,
        [ExpiresAtUtc]       DATETIMEOFFSET(0) NOT NULL,
        [ActiveFlg]          BIT NOT NULL CONSTRAINT [DF_AP_Guests_ActiveFlg] DEFAULT (1),
        [CreatedAt]          DATETIMEOFFSET(0) NOT NULL CONSTRAINT [DF_AP_Guests_CreatedAt] DEFAULT (SYSDATETIMEOFFSET()),
        [LastSeenAt]         DATETIMEOFFSET(0) NOT NULL CONSTRAINT [DF_AP_Guests_LastSeenAt] DEFAULT (SYSDATETIMEOFFSET()),
        CONSTRAINT [CK_AP_Guests_Nickname_Len] CHECK (LEN(LTRIM(RTRIM([Nickname]))) BETWEEN 2 AND 20)
    );
END
GO

IF NOT EXISTS (
    SELECT 1 FROM sys.indexes
    WHERE name = N'UX_AP_Guests_GuestToken'
      AND object_id = OBJECT_ID(N'[AP].[Guests]')
)
BEGIN
    CREATE UNIQUE NONCLUSTERED INDEX [UX_AP_Guests_GuestToken]
        ON [AP].[Guests] ([GuestToken]);
END
GO

IF NOT EXISTS (
    SELECT 1 FROM sys.indexes
    WHERE name = N'UX_AP_Guests_EventId_DeviceKey'
      AND object_id = OBJECT_ID(N'[AP].[Guests]')
)
BEGIN
    CREATE UNIQUE NONCLUSTERED INDEX [UX_AP_Guests_EventId_DeviceKey]
        ON [AP].[Guests] ([EventId], [DeviceKey])
        WHERE [ActiveFlg] = 1;
END
GO

IF NOT EXISTS (
    SELECT 1 FROM sys.indexes
    WHERE name = N'UX_AP_Guests_EventId_NormalizedNickname'
      AND object_id = OBJECT_ID(N'[AP].[Guests]')
)
BEGIN
    CREATE UNIQUE NONCLUSTERED INDEX [UX_AP_Guests_EventId_NormalizedNickname]
        ON [AP].[Guests] ([EventId], [NormalizedNickname])
        WHERE [ActiveFlg] = 1;
END
GO
