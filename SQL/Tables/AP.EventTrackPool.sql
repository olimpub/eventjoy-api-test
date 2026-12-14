SET ANSI_NULLS ON;
SET QUOTED_IDENTIFIER ON;
GO

IF NOT EXISTS (SELECT 1 FROM sys.schemas WHERE name = N'AP')
    EXEC(N'CREATE SCHEMA [AP]');
GO

IF OBJECT_ID(N'[AP].[EventTrackPool]', N'U') IS NULL
BEGIN
    CREATE TABLE [AP].[EventTrackPool] (
        [Id]             BIGINT IDENTITY(1,1) NOT NULL CONSTRAINT [PK_AP_EventTrackPool] PRIMARY KEY,
        [EventId]        BIGINT NOT NULL CONSTRAINT [FK_AP_EventTrackPool_Event] REFERENCES [EJ].[tblEvent]([id]),
        [CatalogTrackId] BIGINT NOT NULL CONSTRAINT [FK_AP_EventTrackPool_CatalogTrack] REFERENCES [AP].[CatalogTracks]([Id]),
        [SortOrder]      INT NOT NULL CONSTRAINT [DF_AP_EventTrackPool_SortOrder] DEFAULT (0),
        [Notes]          NVARCHAR(500) NULL,
        [CreatedAt]      DATETIMEOFFSET(0) NOT NULL CONSTRAINT [DF_AP_EventTrackPool_CreatedAt] DEFAULT (SYSDATETIMEOFFSET()),
        CONSTRAINT [UQ_AP_EventTrackPool_Event_CatalogTrack] UNIQUE ([EventId], [CatalogTrackId])
    );
END
GO

IF NOT EXISTS (
    SELECT 1 FROM sys.indexes
    WHERE name = N'IX_AP_EventTrackPool_EventId_SortOrder'
      AND object_id = OBJECT_ID(N'[AP].[EventTrackPool]')
)
BEGIN
    CREATE NONCLUSTERED INDEX [IX_AP_EventTrackPool_EventId_SortOrder]
        ON [AP].[EventTrackPool] ([EventId], [SortOrder], [Id]);
END
GO
