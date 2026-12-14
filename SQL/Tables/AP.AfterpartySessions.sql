SET ANSI_NULLS ON;
SET QUOTED_IDENTIFIER ON;
GO

IF NOT EXISTS (SELECT 1 FROM sys.schemas WHERE name = N'AP')
    EXEC(N'CREATE SCHEMA [AP]');
GO

IF OBJECT_ID(N'[AP].[AfterpartySessions]', N'U') IS NULL
BEGIN
    CREATE TABLE [AP].[AfterpartySessions] (
        [Id]               BIGINT IDENTITY(1,1) NOT NULL CONSTRAINT [PK_AP_AfterpartySessions] PRIMARY KEY,
        [EventId]          BIGINT NOT NULL CONSTRAINT [FK_AP_AfterpartySessions_Event] REFERENCES [EJ].[tblEvent]([id]),
        [Status]           NVARCHAR(20) NOT NULL CONSTRAINT [DF_AP_AfterpartySessions_Status] DEFAULT (N'Draft'),
        [AllowReactions]   BIT NOT NULL CONSTRAINT [DF_AP_AfterpartySessions_AllowReactions] DEFAULT (1),
        [AllowWishes]      BIT NOT NULL CONSTRAINT [DF_AP_AfterpartySessions_AllowWishes] DEFAULT (1),
        [AllowWishVotes]   BIT NOT NULL CONSTRAINT [DF_AP_AfterpartySessions_AllowWishVotes] DEFAULT (1),
        [MaxWishesPerUser] INT NOT NULL CONSTRAINT [DF_AP_AfterpartySessions_MaxWishesPerUser] DEFAULT (3),
        [CrossfadeSeconds] INT NULL,
        [StateVersion]     BIGINT NOT NULL CONSTRAINT [DF_AP_AfterpartySessions_StateVersion] DEFAULT (1),
        [CreatedAt]        DATETIMEOFFSET(0) NOT NULL CONSTRAINT [DF_AP_AfterpartySessions_CreatedAt] DEFAULT (SYSDATETIMEOFFSET()),
        [StartedAt]        DATETIMEOFFSET(0) NULL,
        [EndedAt]          DATETIMEOFFSET(0) NULL,
        [UpdatedAt]        DATETIMEOFFSET(0) NOT NULL CONSTRAINT [DF_AP_AfterpartySessions_UpdatedAt] DEFAULT (SYSDATETIMEOFFSET()),
        CONSTRAINT [CK_AP_AfterpartySessions_Status] CHECK ([Status] IN (N'Draft', N'Active', N'Paused', N'Ended')),
        CONSTRAINT [CK_AP_AfterpartySessions_MaxWishesPerUser] CHECK ([MaxWishesPerUser] >= 0),
        CONSTRAINT [CK_AP_AfterpartySessions_CrossfadeSeconds] CHECK ([CrossfadeSeconds] IS NULL OR [CrossfadeSeconds] >= 0)
    );
END
GO

IF NOT EXISTS (
    SELECT 1 FROM sys.indexes
    WHERE name = N'UX_AP_AfterpartySessions_EventId_Open'
      AND object_id = OBJECT_ID(N'[AP].[AfterpartySessions]')
)
BEGIN
    CREATE UNIQUE NONCLUSTERED INDEX [UX_AP_AfterpartySessions_EventId_Open]
        ON [AP].[AfterpartySessions] ([EventId])
        WHERE [Status] IN (N'Draft', N'Active', N'Paused');
END
GO

IF NOT EXISTS (
    SELECT 1 FROM sys.indexes
    WHERE name = N'IX_AP_AfterpartySessions_EventId_Id'
      AND object_id = OBJECT_ID(N'[AP].[AfterpartySessions]')
)
BEGIN
    CREATE NONCLUSTERED INDEX [IX_AP_AfterpartySessions_EventId_Id]
        ON [AP].[AfterpartySessions] ([EventId], [Id] DESC);
END
GO
