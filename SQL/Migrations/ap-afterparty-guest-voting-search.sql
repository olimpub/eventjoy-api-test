/*
  EventJoy — Afterparty Guest Auth, Wish Like/Dislike Voting, WishLimit, Duplicate Check & Guest Search
  Cél adatbázisok: eventjoy-apptest és eventjoy-test (mindig párosan).
  Idempotens migrációs szkript: többször is biztonságosan futtatható.

  Tartalom:
    - Új táblák: AP.Guests, AP.YouTubeSearchCache, AP.YouTubeSearchRateLimit
    - Módosítás: AP.WishVotes (+ Value Like/Dislike, meglévő -> Like; + UpdatedAt)
    - Módosítás: AP.Wishes (- CK_AP_Wishes_VoteCount; + LikeCount, DislikeCount, CatalogTrackId, Artist, Title, NormalizedKey + backfill)
    - Függvények: AP.fnNormalizeText, AP.fnNormalizeTrackKey
    - Eljárások: AP.spJoinGuest, AP.spGetAfterpartyState, AP.spSearchCatalog, AP.spChangeAfterparty
*/
SET ANSI_NULLS ON;
SET QUOTED_IDENTIFIER ON;
GO

IF NOT EXISTS (SELECT 1 FROM sys.schemas WHERE name = N'AP')
    EXEC(N'CREATE SCHEMA [AP]');
GO

-- AP.Guests.sql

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


-- AP.YouTubeSearchCache.sql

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


-- AP.YouTubeSearchRateLimit.sql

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


-- AP.Wishes.sql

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
        CONSTRAINT [CK_AP_Wishes_SourceType] CHECK ([SourceType] IN (N'Local', N'Spotify', N'YouTube', N'Text')),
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


-- AP.WishVotes.sql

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


-- AP.fnNormalizeTrackKey.sql

SET ANSI_NULLS ON;
SET QUOTED_IDENTIFIER ON;
GO

IF NOT EXISTS (SELECT 1 FROM sys.schemas WHERE name = N'AP')
    EXEC(N'CREATE SCHEMA [AP]');
GO

CREATE OR ALTER FUNCTION [AP].[fnNormalizeText]
(
    @Input NVARCHAR(500)
)
RETURNS NVARCHAR(500)
AS
BEGIN
    IF @Input IS NULL RETURN N'';

    DECLARE @s NVARCHAR(500) = LOWER(LTRIM(RTRIM(@Input)));
    IF @s = N'' RETURN N'';

    -- Remove apostrophes so "Don't" and "Dont" fold identically
    SET @s = REPLACE(@s, N'''', N'');
    SET @s = REPLACE(@s, N'’', N'');
    SET @s = REPLACE(@s, N'`', N'');

    -- Fold Hungarian & common Latin diacritics to ASCII
    SET @s = TRANSLATE(
        @s,
        N'áéíóöőúüűàâäãåèêëìîïòôõùûñçýÿžšđčćłńśźż',
        N'aeiooouuuaaaaaeeeiiiooouuncyyzsdcclnszz'
    );

    -- Replace any non [a-z0-9 ] character with space (binary collation for strict ASCII range)
    DECLARE @pos INT = PATINDEX(N'%[^a-z0-9 ]%', @s COLLATE Latin1_General_BIN2);
    WHILE @pos > 0
    BEGIN
        SET @s = STUFF(@s, @pos, 1, N' ');
        SET @pos = PATINDEX(N'%[^a-z0-9 ]%', @s COLLATE Latin1_General_BIN2);
    END

    -- Collapse repeated spaces
    WHILE CHARINDEX(N'  ', @s) > 0
        SET @s = REPLACE(@s, N'  ', N' ');

    RETURN LTRIM(RTRIM(@s));
END
GO

CREATE OR ALTER FUNCTION [AP].[fnNormalizeTrackKey]
(
    @Artist NVARCHAR(250),
    @Title  NVARCHAR(250)
)
RETURNS NVARCHAR(520)
AS
BEGIN
    DECLARE @na NVARCHAR(250) = [AP].[fnNormalizeText](@Artist);
    DECLARE @nt NVARCHAR(250) = [AP].[fnNormalizeText](@Title);

    IF @na <> N'' AND @nt <> N''
        RETURN @na + N'|' + @nt;

    IF @nt <> N''
        RETURN @nt;

    RETURN @na;
END
GO


-- =============================================================================
-- Backfill: AP.WishVotes (existing -> Like) & AP.Wishes (LikeCount, DislikeCount, VoteCount=Score, NormalizedKey)
-- =============================================================================
IF OBJECT_ID(N'[AP].[Wishes]', N'U') IS NOT NULL
   AND OBJECT_ID(N'[AP].[WishVotes]', N'U') IS NOT NULL
   AND COL_LENGTH(N'AP.Wishes', N'LikeCount') IS NOT NULL
   AND COL_LENGTH(N'AP.Wishes', N'DislikeCount') IS NOT NULL
   AND COL_LENGTH(N'AP.WishVotes', N'Value') IS NOT NULL
BEGIN
    UPDATE w
    SET LikeCount    = ISNULL(v.LikeCnt, 0),
        DislikeCount = ISNULL(v.DislikeCnt, 0),
        VoteCount    = ISNULL(v.LikeCnt, 0) - ISNULL(v.DislikeCnt, 0)
    FROM [AP].[Wishes] w
    OUTER APPLY (
        SELECT
            SUM(CASE WHEN wv.Value = N'Like' THEN 1 ELSE 0 END) AS LikeCnt,
            SUM(CASE WHEN wv.Value = N'Dislike' THEN 1 ELSE 0 END) AS DislikeCnt
        FROM [AP].[WishVotes] wv
        WHERE wv.WishId = w.Id
    ) v
    WHERE w.LikeCount <> ISNULL(v.LikeCnt, 0)
       OR w.DislikeCount <> ISNULL(v.DislikeCnt, 0)
       OR w.VoteCount <> (ISNULL(v.LikeCnt, 0) - ISNULL(v.DislikeCnt, 0));
END
GO

IF OBJECT_ID(N'[AP].[Wishes]', N'U') IS NOT NULL
   AND COL_LENGTH(N'AP.Wishes', N'NormalizedKey') IS NOT NULL
   AND OBJECT_ID(N'[AP].[fnNormalizeTrackKey]', N'FN') IS NOT NULL
BEGIN
    UPDATE w
    SET NormalizedKey = COALESCE(
        NULLIF([AP].[fnNormalizeTrackKey](COALESCE(t.Artist, w.Artist), COALESCE(t.Title, w.Title)), N''),
        NULLIF([AP].[fnNormalizeText](CASE WHEN LEFT(LOWER(w.RawQuery), 4) <> N'http' AND LEFT(LOWER(w.RawQuery), 8) <> N'spotify:' THEN w.RawQuery ELSE N'' END), N'')
    )
    FROM [AP].[Wishes] w
    LEFT JOIN [AP].[Tracks] t ON t.Id = w.TrackId
    WHERE w.NormalizedKey IS NULL;
END
GO

-- AP.spJoinGuest.sql

SET ANSI_NULLS ON;
SET QUOTED_IDENTIFIER ON;
GO

CREATE OR ALTER PROCEDURE [AP].[spJoinGuest]
    @EventID       BIGINT,
    @DeviceKey     NVARCHAR(128),
    @Nickname      NVARCHAR(100) = NULL,
    @NewGuestToken NVARCHAR(128),
    @ExpiresAtUtc  DATETIMEOFFSET(0)
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;

    DECLARE @Now DATETIMEOFFSET(0) = SYSDATETIMEOFFSET();
    SET @DeviceKey = NULLIF(LOWER(LTRIM(RTRIM(@DeviceKey))), N'');
    SET @NewGuestToken = NULLIF(LTRIM(RTRIM(@NewGuestToken)), N'');

    IF @EventID IS NULL OR @EventID <= 0
    BEGIN
        SELECT CAST(-1 AS INT) AS ReturnValue,
               N'Érvénytelen EventId.' AS ReturnDescription,
               N'InvalidEventId' AS ErrorCode,
               CAST(NULL AS BIGINT) AS GuestId,
               CAST(NULL AS BIGINT) AS EventId,
               CAST(NULL AS NVARCHAR(128)) AS DeviceKey,
               CAST(NULL AS NVARCHAR(20)) AS Nickname,
               CAST(NULL AS NVARCHAR(128)) AS GuestToken,
               CAST(NULL AS DATETIMEOFFSET(0)) AS ExpiresAtUtc,
               CAST(0 AS BIT) AS Rejoined;
        RETURN;
    END

    IF @DeviceKey IS NULL OR LEN(@DeviceKey) > 128
    BEGIN
        SELECT CAST(-1 AS INT) AS ReturnValue,
               N'Hiányzó vagy érvénytelen DeviceId.' AS ReturnDescription,
               N'InvalidDeviceId' AS ErrorCode,
               CAST(NULL AS BIGINT) AS GuestId,
               CAST(NULL AS BIGINT) AS EventId,
               CAST(NULL AS NVARCHAR(128)) AS DeviceKey,
               CAST(NULL AS NVARCHAR(20)) AS Nickname,
               CAST(NULL AS NVARCHAR(128)) AS GuestToken,
               CAST(NULL AS DATETIMEOFFSET(0)) AS ExpiresAtUtc,
               CAST(0 AS BIT) AS Rejoined;
        RETURN;
    END

    IF NOT EXISTS (SELECT 1 FROM [EJ].[tblEvent] WHERE id = @EventID AND ActiveFlg = 1)
    BEGIN
        SELECT CAST(-404 AS INT) AS ReturnValue,
               N'Az esemény nem található.' AS ReturnDescription,
               N'EventNotFound' AS ErrorCode,
               CAST(NULL AS BIGINT) AS GuestId,
               CAST(NULL AS BIGINT) AS EventId,
               CAST(NULL AS NVARCHAR(128)) AS DeviceKey,
               CAST(NULL AS NVARCHAR(20)) AS Nickname,
               CAST(NULL AS NVARCHAR(128)) AS GuestToken,
               CAST(NULL AS DATETIMEOFFSET(0)) AS ExpiresAtUtc,
               CAST(0 AS BIT) AS Rejoined;
        RETURN;
    END

    DECLARE @GuestId BIGINT = NULL;
    DECLARE @ExistingNickname NVARCHAR(20) = NULL;
    DECLARE @ExistingToken NVARCHAR(128) = NULL;
    DECLARE @ExistingExpires DATETIMEOFFSET(0) = NULL;

    BEGIN TRY
        BEGIN TRANSACTION;

        -- 1. Existing device on this event -> return existing nickname & token (sliding expiry)
        SELECT TOP 1
            @GuestId          = g.Id,
            @ExistingNickname = g.Nickname,
            @ExistingToken    = g.GuestToken,
            @ExistingExpires  = g.ExpiresAtUtc
        FROM [AP].[Guests] g WITH (UPDLOCK, HOLDLOCK)
        WHERE g.EventId = @EventID
          AND g.DeviceKey = @DeviceKey
          AND g.ActiveFlg = 1;

        IF @GuestId IS NOT NULL
        BEGIN
            DECLARE @EffectiveExpires DATETIMEOFFSET(0) = CASE
                WHEN @ExistingExpires < @ExpiresAtUtc THEN @ExpiresAtUtc
                ELSE @ExistingExpires
            END;
            DECLARE @EffectiveToken NVARCHAR(128) = COALESCE(NULLIF(@ExistingToken, N''), @NewGuestToken);

            UPDATE [AP].[Guests]
            SET GuestToken   = @EffectiveToken,
                ExpiresAtUtc = @EffectiveExpires,
                LastSeenAt   = @Now
            WHERE Id = @GuestId;

            COMMIT TRANSACTION;

            SELECT CAST(1 AS INT) AS ReturnValue,
                   N'Sikeres visszacsatlakozás.' AS ReturnDescription,
                   CAST(NULL AS NVARCHAR(50)) AS ErrorCode,
                   @GuestId AS GuestId,
                   @EventID AS EventId,
                   @DeviceKey AS DeviceKey,
                   @ExistingNickname AS Nickname,
                   @EffectiveToken AS GuestToken,
                   @EffectiveExpires AS ExpiresAtUtc,
                   CAST(1 AS BIT) AS Rejoined;
            RETURN;
        END

        -- 2. New guest: validate Nickname (2..20 trimmed)
        DECLARE @TrimmedNick NVARCHAR(100) = LTRIM(RTRIM(ISNULL(@Nickname, N'')));
        DECLARE @NickLen INT = DATALENGTH(@TrimmedNick) / 2;

        IF @NickLen < 2 OR @NickLen > 20
        BEGIN
            ROLLBACK TRANSACTION;
            SELECT CAST(-1 AS INT) AS ReturnValue,
                   N'A becenév 2 és 20 karakter között lehet.' AS ReturnDescription,
                   N'InvalidNickname' AS ErrorCode,
                   CAST(NULL AS BIGINT) AS GuestId,
                   CAST(NULL AS BIGINT) AS EventId,
                   CAST(NULL AS NVARCHAR(128)) AS DeviceKey,
                   CAST(NULL AS NVARCHAR(20)) AS Nickname,
                   CAST(NULL AS NVARCHAR(128)) AS GuestToken,
                   CAST(NULL AS DATETIMEOFFSET(0)) AS ExpiresAtUtc,
                   CAST(0 AS BIT) AS Rejoined;
            RETURN;
        END

        DECLARE @Nick20 NVARCHAR(20) = CAST(@TrimmedNick AS NVARCHAR(20));
        DECLARE @NormNick NVARCHAR(20) = LOWER(@Nick20);

        -- 3. Uniqueness per event -> 409 Conflict
        IF EXISTS (
            SELECT 1
            FROM [AP].[Guests] g WITH (UPDLOCK, HOLDLOCK)
            WHERE g.EventId = @EventID
              AND g.NormalizedNickname = @NormNick
              AND g.ActiveFlg = 1
        )
        BEGIN
            ROLLBACK TRANSACTION;
            SELECT CAST(-409 AS INT) AS ReturnValue,
                   N'Ez a becenév már foglalt ezen az eseményen. Válassz másikat!' AS ReturnDescription,
                   N'NicknameTaken' AS ErrorCode,
                   CAST(NULL AS BIGINT) AS GuestId,
                   CAST(NULL AS BIGINT) AS EventId,
                   CAST(NULL AS NVARCHAR(128)) AS DeviceKey,
                   CAST(NULL AS NVARCHAR(20)) AS Nickname,
                   CAST(NULL AS NVARCHAR(128)) AS GuestToken,
                   CAST(NULL AS DATETIMEOFFSET(0)) AS ExpiresAtUtc,
                   CAST(0 AS BIT) AS Rejoined;
            RETURN;
        END

        INSERT INTO [AP].[Guests] (
            EventId, DeviceKey, Nickname, NormalizedNickname, GuestToken, ExpiresAtUtc, ActiveFlg, CreatedAt, LastSeenAt
        )
        VALUES (
            @EventID, @DeviceKey, @Nick20, @NormNick, @NewGuestToken, @ExpiresAtUtc, 1, @Now, @Now
        );
        SET @GuestId = SCOPE_IDENTITY();

        COMMIT TRANSACTION;

        SELECT CAST(1 AS INT) AS ReturnValue,
               N'Sikeres csatlakozás.' AS ReturnDescription,
               CAST(NULL AS NVARCHAR(50)) AS ErrorCode,
               @GuestId AS GuestId,
               @EventID AS EventId,
               @DeviceKey AS DeviceKey,
               @Nick20 AS Nickname,
               @NewGuestToken AS GuestToken,
               @ExpiresAtUtc AS ExpiresAtUtc,
               CAST(0 AS BIT) AS Rejoined;
    END TRY
    BEGIN CATCH
        IF @@TRANCOUNT > 0 ROLLBACK TRANSACTION;

        IF ERROR_NUMBER() IN (2601, 2627)
        BEGIN
            -- Re-check if same DeviceKey won race; otherwise nickname collision
            SELECT TOP 1
                @GuestId          = g.Id,
                @ExistingNickname = g.Nickname,
                @ExistingToken    = g.GuestToken,
                @ExistingExpires  = g.ExpiresAtUtc
            FROM [AP].[Guests] g
            WHERE g.EventId = @EventID
              AND g.DeviceKey = @DeviceKey
              AND g.ActiveFlg = 1;

            IF @GuestId IS NOT NULL
            BEGIN
                SELECT CAST(1 AS INT) AS ReturnValue,
                       N'Sikeres visszacsatlakozás.' AS ReturnDescription,
                       CAST(NULL AS NVARCHAR(50)) AS ErrorCode,
                       @GuestId AS GuestId,
                       @EventID AS EventId,
                       @DeviceKey AS DeviceKey,
                       @ExistingNickname AS Nickname,
                       @ExistingToken AS GuestToken,
                       @ExistingExpires AS ExpiresAtUtc,
                       CAST(1 AS BIT) AS Rejoined;
                RETURN;
            END

            SELECT CAST(-409 AS INT) AS ReturnValue,
                   N'Ez a becenév már foglalt ezen az eseményen. Válassz másikat!' AS ReturnDescription,
                   N'NicknameTaken' AS ErrorCode,
                   CAST(NULL AS BIGINT) AS GuestId,
                   CAST(NULL AS BIGINT) AS EventId,
                   CAST(NULL AS NVARCHAR(128)) AS DeviceKey,
                   CAST(NULL AS NVARCHAR(20)) AS Nickname,
                   CAST(NULL AS NVARCHAR(128)) AS GuestToken,
                   CAST(NULL AS DATETIMEOFFSET(0)) AS ExpiresAtUtc,
                   CAST(0 AS BIT) AS Rejoined;
            RETURN;
        END

        SELECT CAST(-1 AS INT) AS ReturnValue,
               ERROR_MESSAGE() AS ReturnDescription,
               N'ServerError' AS ErrorCode,
               CAST(NULL AS BIGINT) AS GuestId,
               CAST(NULL AS BIGINT) AS EventId,
               CAST(NULL AS NVARCHAR(128)) AS DeviceKey,
               CAST(NULL AS NVARCHAR(20)) AS Nickname,
               CAST(NULL AS NVARCHAR(128)) AS GuestToken,
               CAST(NULL AS DATETIMEOFFSET(0)) AS ExpiresAtUtc,
               CAST(0 AS BIT) AS Rejoined;
    END CATCH
END
GO


-- AP.spGetAfterpartyState.sql

SET ANSI_NULLS ON;
SET QUOTED_IDENTIFIER ON;
GO

CREATE OR ALTER PROCEDURE [AP].[spGetAfterpartyState]
    @EventID       BIGINT,
    @UserID        BIGINT = NULL,
    @DeviceKey     NVARCHAR(128) = NULL,
    @IsDisplay     BIT = 0,
    @IsGuest       BIT = 0,
    @GuestNickname NVARCHAR(150) = NULL
AS
BEGIN
    SET NOCOUNT ON;

    SET @DeviceKey = NULLIF(LOWER(LTRIM(RTRIM(@DeviceKey))), N'');
    SET @GuestNickname = NULLIF(LTRIM(RTRIM(@GuestNickname)), N'');

    IF NOT EXISTS (SELECT 1 FROM [EJ].[tblEvent] WHERE id = @EventID AND ActiveFlg = 1)
    BEGIN
        SELECT CAST(-404 AS INT) AS ReturnValue,
               N'Az esemény nem található.' AS ReturnDescription,
               CAST(NULL AS NVARCHAR(20)) AS CallerRole,
               CAST(NULL AS BIGINT) AS SessionId,
               CAST(0 AS INT) AS MyWishCount,
               CAST(0 AS BIT) AS IsGuest,
               CAST(NULL AS NVARCHAR(150)) AS GuestNickname;
        RETURN;
    END

    DECLARE @IsDJ BIT = 0;
    DECLARE @CallerEventUserID BIGINT = NULL;
    DECLARE @CallerRole NVARCHAR(20) = N'display';

    IF @IsDisplay = 1
    BEGIN
        SET @CallerRole = N'display';
        SET @IsGuest = 0;
    END
    ELSE IF @IsGuest = 1
    BEGIN
        IF @DeviceKey IS NULL
        BEGIN
            SELECT CAST(-401 AS INT) AS ReturnValue,
                   N'Érvénytelen vendég azonosító.' AS ReturnDescription,
                   CAST(NULL AS NVARCHAR(20)) AS CallerRole,
                   CAST(NULL AS BIGINT) AS SessionId,
                   CAST(0 AS INT) AS MyWishCount,
                   CAST(1 AS BIT) AS IsGuest,
                   CAST(NULL AS NVARCHAR(150)) AS GuestNickname;
            RETURN;
        END

        SET @IsDJ = 0;
        SET @CallerRole = N'audience';
    END
    ELSE IF @UserID IS NULL
    BEGIN
        SET @IsDisplay = 1;
        SET @CallerRole = N'display';
    END
    ELSE
    BEGIN
        SELECT
            @IsDJ = CAST(ISNULL(MAX(CASE
                WHEN r.RoleTypeID IN (1, 2)
                  OR r.id = 7
                  OR LOWER(LTRIM(RTRIM(ISNULL(r.Code, N'')))) IN (
                      N'organizer', N'host', N'owner',
                      N'game_master', N'gamemaster', N'quizmaster', N'qm',
                      N'staff', N'contributor', N'dj'
                  )
                THEN 1 ELSE 0 END), 0) AS BIT),
            @CallerEventUserID = MAX(eu.id)
        FROM [EJ].[tblEventUser] eu
        LEFT JOIN [EJ].[tblEventRole] er ON eu.EventRoleID = er.id
        LEFT JOIN [EJ].[tblRole] r ON er.RoleID = r.id
        WHERE eu.EventID = @EventID
          AND eu.UserID = @UserID
          AND eu.ActiveFlg = 1;

        IF @CallerEventUserID IS NULL
        BEGIN
            SELECT CAST(-403 AS INT) AS ReturnValue,
                   N'Nem vagy résztvevője ennek az eseménynek.' AS ReturnDescription,
                   CAST(NULL AS NVARCHAR(20)) AS CallerRole,
                   CAST(NULL AS BIGINT) AS SessionId,
                   CAST(0 AS INT) AS MyWishCount,
                   CAST(0 AS BIT) AS IsGuest,
                   CAST(NULL AS NVARCHAR(150)) AS GuestNickname;
            RETURN;
        END

        SET @CallerRole = CASE WHEN @IsDJ = 1 THEN N'dj' ELSE N'audience' END;
    END

    -- Prefer open session (Draft/Active/Paused); otherwise latest Ended session
    DECLARE @SessionId BIGINT = NULL;
    SELECT TOP 1 @SessionId = s.Id
    FROM [AP].[AfterpartySessions] s
    WHERE s.EventId = @EventID
    ORDER BY
        CASE WHEN s.Status IN (N'Draft', N'Active', N'Paused') THEN 0 ELSE 1 END,
        s.Id DESC;

    DECLARE @MyWishCount INT = 0;
    IF @SessionId IS NOT NULL AND @IsDisplay = 0 AND (@UserID IS NOT NULL OR @DeviceKey IS NOT NULL)
    BEGIN
        SELECT @MyWishCount = COUNT(*)
        FROM [AP].[Wishes] w
        WHERE w.SessionId = @SessionId
          AND w.Status IN (N'Pending', N'Accepted')
          AND (
              (@UserID IS NOT NULL AND w.RequestedByUserId = @UserID)
              OR (@DeviceKey IS NOT NULL AND w.RequestedByDeviceKey = @DeviceKey)
          );
    END

    -- RS1: Status + caller metadata
    SELECT
        CAST(1 AS INT) AS ReturnValue,
        N'OK' AS ReturnDescription,
        @CallerRole AS CallerRole,
        @SessionId AS SessionId,
        @MyWishCount AS MyWishCount,
        @IsGuest AS IsGuest,
        @GuestNickname AS GuestNickname;

    -- RS2: Session
    SELECT
        s.Id,
        s.EventId,
        s.Status,
        s.AllowReactions,
        s.AllowWishes,
        s.AllowWishVotes,
        s.MaxWishesPerUser,
        s.CrossfadeSeconds,
        s.StateVersion,
        s.CreatedAt,
        s.StartedAt,
        s.EndedAt,
        s.UpdatedAt
    FROM [AP].[AfterpartySessions] s
    WHERE s.Id = @SessionId;

    -- RS3: Active / Upcoming Setlist (Playing, Queued, Held)
    -- LocalFilePath is strictly DJ-only (NULL for audience & display).
    SELECT
        si.Id,
        si.SessionId,
        si.TrackId,
        si.SortOrder,
        si.Status,
        si.LikeCount,
        si.DislikeCount,
        si.Locked,
        si.AcceptedFromWishId,
        si.StartedAt,
        si.PlayedAt,
        si.CreatedAt,
        t.Title,
        t.Artist,
        t.Bpm,
        t.Genre,
        t.Era,
        t.EnergyScore,
        t.SourceType,
        CASE WHEN @IsDJ = 1 THEN t.LocalFilePath ELSE NULL END AS LocalFilePath,
        t.SpotifyTrackId,
        t.YouTubeVideoId,
        t.DurationSeconds,
        w.LikeCount AS WishLikeCount,
        w.DislikeCount AS WishDislikeCount,
        CASE WHEN w.Id IS NOT NULL THEN (w.LikeCount - w.DislikeCount) ELSE NULL END AS WishScore,
        CASE WHEN w.Id IS NOT NULL THEN (w.LikeCount - w.DislikeCount) ELSE NULL END AS WishVoteCount,
        CASE
            WHEN @IsDisplay = 1 THEN CAST(NULL AS NVARCHAR(16))
            ELSE (
                SELECT TOP 1 r.Value
                FROM [AP].[TrackReactions] r
                WHERE r.SetlistItemId = si.Id
                  AND (
                      (@UserID IS NOT NULL AND r.UserId = @UserID)
                      OR (@DeviceKey IS NOT NULL AND r.DeviceKey = @DeviceKey)
                  )
            )
        END AS MyReaction,
        CASE
            WHEN @IsDisplay = 1 OR si.AcceptedFromWishId IS NULL THEN CAST(NULL AS NVARCHAR(16))
            ELSE (
                SELECT TOP 1 wv.Value
                FROM [AP].[WishVotes] wv
                WHERE wv.WishId = si.AcceptedFromWishId
                  AND (
                      (@UserID IS NOT NULL AND wv.UserId = @UserID)
                      OR (@DeviceKey IS NOT NULL AND wv.DeviceKey = @DeviceKey)
                  )
            )
        END AS MyWishVote
    FROM [AP].[SetlistItems] si
    INNER JOIN [AP].[Tracks] t ON t.Id = si.TrackId
    LEFT JOIN [AP].[Wishes] w ON w.Id = si.AcceptedFromWishId
    WHERE si.SessionId = @SessionId
      AND si.Status IN (N'Playing', N'Queued', N'Held')
    ORDER BY
        CASE WHEN si.Status = N'Playing' THEN 0 ELSE 1 END,
        si.SortOrder ASC,
        si.Id ASC;

    -- RS4: Recently Played (Played, Skipped)
    SELECT
        si.Id,
        si.SessionId,
        si.TrackId,
        si.SortOrder,
        si.Status,
        si.LikeCount,
        si.DislikeCount,
        si.Locked,
        si.AcceptedFromWishId,
        si.StartedAt,
        si.PlayedAt,
        si.CreatedAt,
        t.Title,
        t.Artist,
        t.Bpm,
        t.Genre,
        t.Era,
        t.EnergyScore,
        t.SourceType,
        CASE WHEN @IsDJ = 1 THEN t.LocalFilePath ELSE NULL END AS LocalFilePath,
        t.SpotifyTrackId,
        t.YouTubeVideoId,
        t.DurationSeconds,
        CASE
            WHEN @IsDisplay = 1 THEN CAST(NULL AS NVARCHAR(16))
            ELSE (
                SELECT TOP 1 r.Value
                FROM [AP].[TrackReactions] r
                WHERE r.SetlistItemId = si.Id
                  AND (
                      (@UserID IS NOT NULL AND r.UserId = @UserID)
                      OR (@DeviceKey IS NOT NULL AND r.DeviceKey = @DeviceKey)
                  )
            )
        END AS MyReaction
    FROM [AP].[SetlistItems] si
    INNER JOIN [AP].[Tracks] t ON t.Id = si.TrackId
    WHERE si.SessionId = @SessionId
      AND si.Status IN (N'Played', N'Skipped')
    ORDER BY
        COALESCE(si.PlayedAt, si.UpdatedAt) DESC,
        si.SortOrder DESC,
        si.Id DESC;

    -- RS5: Wishes (Pending + Accepted-not-yet-played, votable)
    -- Ordered by Score (LikeCount - DislikeCount) DESC, CreatedAt ASC, Id ASC.
    SELECT
        w.Id,
        w.SessionId,
        w.TrackId,
        COALESCE(w.CatalogTrackId, t.CatalogTrackId) AS CatalogTrackId,
        w.RawQuery,
        w.SourceType,
        w.SpotifyTrackId,
        w.YouTubeVideoId,
        w.RequestedByUserId,
        w.RequestedByName,
        w.Status,
        w.LikeCount,
        w.DislikeCount,
        (w.LikeCount - w.DislikeCount) AS Score,
        (w.LikeCount - w.DislikeCount) AS VoteCount,
        w.ResolvedSetlistItemId,
        si.Status AS ResolvedSetlistStatus,
        w.CreatedAt,
        COALESCE(t.Title, w.Title) AS TrackTitle,
        COALESCE(t.Artist, w.Artist) AS TrackArtist,
        t.Bpm AS TrackBpm,
        t.Genre AS TrackGenre,
        t.Era AS TrackEra,
        t.EnergyScore AS TrackEnergyScore,
        CASE
            WHEN @IsDisplay = 1 THEN CAST(NULL AS NVARCHAR(16))
            ELSE (
                SELECT TOP 1 wv.Value
                FROM [AP].[WishVotes] wv
                WHERE wv.WishId = w.Id
                  AND (
                      (@UserID IS NOT NULL AND wv.UserId = @UserID)
                      OR (@DeviceKey IS NOT NULL AND wv.DeviceKey = @DeviceKey)
                  )
            )
        END AS MyVote,
        CAST(CASE
            WHEN w.Status = N'Pending' THEN 1
            WHEN w.Status = N'Accepted' AND (si.Id IS NULL OR si.Status IN (N'Queued', N'Held')) THEN 1
            ELSE 0
        END AS BIT) AS CanVote
    FROM [AP].[Wishes] w
    LEFT JOIN [AP].[Tracks] t ON t.Id = w.TrackId
    LEFT JOIN [AP].[SetlistItems] si ON si.Id = w.ResolvedSetlistItemId
    WHERE w.SessionId = @SessionId
      AND (
          w.Status = N'Pending'
          OR (w.Status = N'Accepted' AND (si.Id IS NULL OR si.Status IN (N'Queued', N'Held')))
      )
    ORDER BY
        CASE WHEN w.Status = N'Pending' THEN 0 ELSE 1 END,
        (w.LikeCount - w.DislikeCount) DESC,
        w.CreatedAt ASC,
        w.Id ASC;
END
GO


-- AP.spSearchCatalog.sql

SET ANSI_NULLS ON;
SET QUOTED_IDENTIFIER ON;
GO

CREATE OR ALTER PROCEDURE [AP].[spSearchCatalog]
    @UserID      BIGINT = NULL,
    @IsSysadmin  BIT = 0,
    @EventID     BIGINT = NULL,
    @Query       NVARCHAR(200) = NULL,
    @EraCode     NVARCHAR(50) = NULL,
    @GenreCode   NVARCHAR(50) = NULL,
    @IsHungarian BIT = NULL,
    @Skip        INT = 0,
    @Take        INT = 50,
    @Sort        NVARCHAR(32) = NULL,
    @IsGuest     BIT = 0
AS
BEGIN
    SET NOCOUNT ON;

    SET @Query = NULLIF(LTRIM(RTRIM(@Query)), N'');
    SET @EraCode = NULLIF(LTRIM(RTRIM(@EraCode)), N'');
    SET @GenreCode = NULLIF(LTRIM(RTRIM(@GenreCode)), N'');
    SET @Sort = LOWER(NULLIF(LTRIM(RTRIM(@Sort)), N''));

    IF @Skip IS NULL OR @Skip < 0 SET @Skip = 0;
    IF @Take IS NULL OR @Take <= 0 SET @Take = 50;
    IF @Take > 200 SET @Take = 200;

    IF @EventID IS NOT NULL AND @EventID > 0
    BEGIN
        IF NOT EXISTS (SELECT 1 FROM [EJ].[tblEvent] WHERE id = @EventID AND ActiveFlg = 1)
        BEGIN
            SELECT CAST(-404 AS INT) AS ReturnValue,
                   N'Az esemény nem található.' AS ReturnDescription,
                   CAST(0 AS INT) AS Total,
                   CAST(0 AS BIT) AS CallerIsDJ;
            RETURN;
        END
    END
    ELSE
    BEGIN
        SET @EventID = NULL;
    END

    -- Role check:
    -- 1. Sysadmin or DJ (on @EventID or any active event when @EventID is NULL) -> full DJ response (incl. MediaBlobUrl)
    -- 2. AP Guest (@IsGuest = 1, @EventID required) or logged-in event member on @EventID -> audience response (NO MediaBlobUrl / LocalFilePath)
    DECLARE @IsDJ BIT = CASE WHEN @IsSysadmin = 1 AND @IsGuest = 0 THEN 1 ELSE 0 END;
    DECLARE @IsAudience BIT = 0;

    IF @IsGuest = 1
    BEGIN
        IF @EventID IS NULL
        BEGIN
            SELECT CAST(-403 AS INT) AS ReturnValue,
                   N'Vendég-tokennel az eventId megadása kötelező.' AS ReturnDescription,
                   CAST(0 AS INT) AS Total,
                   CAST(0 AS BIT) AS CallerIsDJ;
            RETURN;
        END
        SET @IsAudience = 1;
    END
    ELSE IF @IsDJ = 0 AND @UserID IS NOT NULL
    BEGIN
        IF @EventID IS NOT NULL
        BEGIN
            DECLARE @EventUserId BIGINT = NULL;
            SELECT
                @IsDJ = CAST(ISNULL(MAX(CASE
                    WHEN r.RoleTypeID IN (1, 2)
                      OR r.id = 7
                      OR LOWER(LTRIM(RTRIM(ISNULL(r.Code, N'')))) IN (
                          N'organizer', N'host', N'owner',
                          N'game_master', N'gamemaster', N'quizmaster', N'qm',
                          N'staff', N'contributor', N'dj'
                      )
                    THEN 1 ELSE 0 END), 0) AS BIT),
                @EventUserId = MAX(eu.id)
            FROM [EJ].[tblEventUser] eu
            LEFT JOIN [EJ].[tblEventRole] er ON eu.EventRoleID = er.id
            LEFT JOIN [EJ].[tblRole] r ON er.RoleID = r.id
            WHERE eu.EventID = @EventID
              AND eu.UserID = @UserID
              AND eu.ActiveFlg = 1;

            IF @IsDJ = 0 AND @EventUserId IS NOT NULL
                SET @IsAudience = 1;
        END
        ELSE
        BEGIN
            SELECT
                @IsDJ = CAST(ISNULL(MAX(CASE
                    WHEN r.RoleTypeID IN (1, 2)
                      OR r.id = 7
                      OR LOWER(LTRIM(RTRIM(ISNULL(r.Code, N'')))) IN (
                          N'organizer', N'host', N'owner',
                          N'game_master', N'gamemaster', N'quizmaster', N'qm',
                          N'staff', N'contributor', N'dj'
                      )
                    THEN 1 ELSE 0 END), 0) AS BIT)
            FROM [EJ].[tblEventUser] eu
            INNER JOIN [EJ].[tblEvent] e ON e.id = eu.EventID AND e.ActiveFlg = 1
            LEFT JOIN [EJ].[tblEventRole] er ON eu.EventRoleID = er.id
            LEFT JOIN [EJ].[tblRole] r ON er.RoleID = r.id
            WHERE eu.UserID = @UserID
              AND eu.ActiveFlg = 1;
        END
    END

    IF @IsDJ = 0 AND @IsAudience = 0
    BEGIN
        SELECT CAST(-403 AS INT) AS ReturnValue,
               N'Nincs jogosultságod a zenei katalógus megtekintéséhez.' AS ReturnDescription,
               CAST(0 AS INT) AS Total,
               CAST(0 AS BIT) AS CallerIsDJ;
        RETURN;
    END

    DECLARE @Total INT = 0;

    SELECT @Total = COUNT(*)
    FROM [AP].[CatalogTracks] ct
    LEFT JOIN [AP].[CatalogEras] e ON e.Code = ct.EraCode
    LEFT JOIN [AP].[CatalogGenres] g ON g.Code = ct.GenreCode
    WHERE ct.ActiveFlg = 1
      AND (@EraCode IS NULL OR ct.EraCode = @EraCode)
      AND (@GenreCode IS NULL OR ct.GenreCode = @GenreCode)
      AND (@IsHungarian IS NULL OR ct.IsHungarian = @IsHungarian)
      AND (
          @Query IS NULL
          OR ct.Artist LIKE N'%' + @Query + N'%'
          OR ct.Title LIKE N'%' + @Query + N'%'
          OR (ct.Artist + N' - ' + ct.Title) LIKE N'%' + @Query + N'%'
          OR ISNULL(e.LabelHu, N'') LIKE N'%' + @Query + N'%'
          OR ISNULL(g.LabelHu, N'') LIKE N'%' + @Query + N'%'
      );

    -- Materialize requested page (<= 200 rows) before computing AlreadyOn for fast lookup
    DECLARE @Page TABLE (
        RowNum          INT NOT NULL PRIMARY KEY,
        Id              BIGINT NOT NULL,
        Artist          NVARCHAR(250) NOT NULL,
        Title           NVARCHAR(250) NOT NULL,
        IsHungarian     BIT NOT NULL,
        EraCode         NVARCHAR(50) NULL,
        EraLabelHu      NVARCHAR(100) NULL,
        GenreCode       NVARCHAR(50) NULL,
        GenreLabelHu    NVARCHAR(100) NULL,
        PopularityScore TINYINT NULL,
        SourceFileName  NVARCHAR(260) NULL,
        MediaBlobUrl    NVARCHAR(512) NULL,
        YouTubeVideoId  NVARCHAR(32) NULL,
        InEventPool     BIT NULL,
        NormKey         NVARCHAR(520) NULL,
        NormRevKey      NVARCHAR(520) NULL,
        NormFlat        NVARCHAR(520) NULL
    );

    INSERT INTO @Page (
        RowNum, Id, Artist, Title, IsHungarian, EraCode, EraLabelHu,
        GenreCode, GenreLabelHu, PopularityScore, SourceFileName, MediaBlobUrl,
        YouTubeVideoId, InEventPool
    )
    SELECT
        ROW_NUMBER() OVER (
            ORDER BY
                CASE WHEN @Sort = N'popularity' THEN CASE WHEN ct.PopularityScore IS NULL THEN 1 ELSE 0 END ELSE 0 END ASC,
                CASE WHEN @Sort = N'popularity' THEN ct.PopularityScore ELSE NULL END DESC,
                ct.Artist ASC,
                ct.Title ASC,
                ct.Id ASC
        ) AS RowNum,
        ct.Id,
        ct.Artist,
        ct.Title,
        ct.IsHungarian,
        ct.EraCode,
        e.LabelHu AS EraLabelHu,
        ct.GenreCode,
        g.LabelHu AS GenreLabelHu,
        ct.PopularityScore,
        CASE WHEN @IsDJ = 1 THEN ct.SourceFileName ELSE NULL END AS SourceFileName,
        CASE WHEN @IsDJ = 1 THEN NULLIF(LTRIM(RTRIM(ct.MediaBlobUrl)), N'') ELSE NULL END AS MediaBlobUrl,
        NULLIF(LTRIM(RTRIM(ct.YouTubeVideoId)), N'') AS YouTubeVideoId,
        CASE
            WHEN @EventID IS NULL THEN CAST(NULL AS BIT)
            WHEN EXISTS (
                SELECT 1
                FROM [AP].[EventTrackPool] p
                WHERE p.EventId = @EventID
                  AND p.CatalogTrackId = ct.Id
            ) THEN CAST(1 AS BIT)
            ELSE CAST(0 AS BIT)
        END AS InEventPool
    FROM [AP].[CatalogTracks] ct
    LEFT JOIN [AP].[CatalogEras] e ON e.Code = ct.EraCode
    LEFT JOIN [AP].[CatalogGenres] g ON g.Code = ct.GenreCode
    WHERE ct.ActiveFlg = 1
      AND (@EraCode IS NULL OR ct.EraCode = @EraCode)
      AND (@GenreCode IS NULL OR ct.GenreCode = @GenreCode)
      AND (@IsHungarian IS NULL OR ct.IsHungarian = @IsHungarian)
      AND (
          @Query IS NULL
          OR ct.Artist LIKE N'%' + @Query + N'%'
          OR ct.Title LIKE N'%' + @Query + N'%'
          OR (ct.Artist + N' - ' + ct.Title) LIKE N'%' + @Query + N'%'
          OR ISNULL(e.LabelHu, N'') LIKE N'%' + @Query + N'%'
          OR ISNULL(g.LabelHu, N'') LIKE N'%' + @Query + N'%'
      )
    ORDER BY
        CASE WHEN @Sort = N'popularity' THEN CASE WHEN ct.PopularityScore IS NULL THEN 1 ELSE 0 END ELSE 0 END ASC,
        CASE WHEN @Sort = N'popularity' THEN ct.PopularityScore ELSE NULL END DESC,
        ct.Artist ASC,
        ct.Title ASC,
        ct.Id ASC
    OFFSET @Skip ROWS FETCH NEXT @Take ROWS ONLY;

    -- Resolve active session Setlist + Pending Wishlist for AlreadyOn annotation when @EventID is provided
    DECLARE @OpenSessionId BIGINT = NULL;
    IF @EventID IS NOT NULL
    BEGIN
        SELECT TOP 1 @OpenSessionId = s.Id
        FROM [AP].[AfterpartySessions] s
        WHERE s.EventId = @EventID
          AND s.Status IN (N'Draft', N'Active', N'Paused')
        ORDER BY s.Id DESC;
    END

    DECLARE @SetlistKeys TABLE (
        CatalogTrackId BIGINT NULL,
        YouTubeVideoId NVARCHAR(32) NULL,
        NormKey        NVARCHAR(520) NULL,
        NormFlat       NVARCHAR(520) NULL
    );

    DECLARE @WishKeys TABLE (
        CatalogTrackId BIGINT NULL,
        YouTubeVideoId NVARCHAR(32) NULL,
        NormKey        NVARCHAR(520) NULL,
        NormFlat       NVARCHAR(520) NULL
    );

    IF @OpenSessionId IS NOT NULL
    BEGIN
        UPDATE p
        SET NormKey    = [AP].[fnNormalizeTrackKey](p.Artist, p.Title),
            NormRevKey = [AP].[fnNormalizeTrackKey](p.Title, p.Artist),
            NormFlat   = [AP].[fnNormalizeText](p.Artist + N' ' + p.Title)
        FROM @Page p;

        INSERT INTO @SetlistKeys (CatalogTrackId, YouTubeVideoId, NormKey, NormFlat)
        SELECT
            t.CatalogTrackId,
            NULLIF(LTRIM(RTRIM(t.YouTubeVideoId)), N''),
            [AP].[fnNormalizeTrackKey](t.Artist, t.Title),
            [AP].[fnNormalizeText](ISNULL(t.Artist, N'') + N' ' + ISNULL(t.Title, N''))
        FROM [AP].[SetlistItems] si
        INNER JOIN [AP].[Tracks] t ON t.Id = si.TrackId
        WHERE si.SessionId = @OpenSessionId
          AND si.Status IN (N'Playing', N'Queued', N'Held');

        INSERT INTO @WishKeys (CatalogTrackId, YouTubeVideoId, NormKey, NormFlat)
        SELECT
            COALESCE(w.CatalogTrackId, t.CatalogTrackId),
            COALESCE(NULLIF(LTRIM(RTRIM(w.YouTubeVideoId)), N''), NULLIF(LTRIM(RTRIM(t.YouTubeVideoId)), N'')),
            COALESCE(
                NULLIF(w.NormalizedKey, N''),
                NULLIF([AP].[fnNormalizeTrackKey](COALESCE(t.Artist, w.Artist), COALESCE(t.Title, w.Title)), N''),
                [AP].[fnNormalizeText](w.RawQuery)
            ),
            [AP].[fnNormalizeText](
                COALESCE(
                    NULLIF(LTRIM(RTRIM(ISNULL(COALESCE(t.Artist, w.Artist), N'') + N' ' + ISNULL(COALESCE(t.Title, w.Title), N''))), N''),
                    w.RawQuery
                )
            )
        FROM [AP].[Wishes] w
        LEFT JOIN [AP].[Tracks] t ON t.Id = w.TrackId
        WHERE w.SessionId = @OpenSessionId
          AND w.Status = N'Pending';
    END

    -- RS1: Status + Total + CallerIsDJ
    SELECT CAST(1 AS INT) AS ReturnValue,
           N'OK' AS ReturnDescription,
           @Total AS Total,
           @IsDJ AS CallerIsDJ;

    -- RS2: Paged catalog items
    SELECT
        p.Id,
        p.Artist,
        p.Title,
        p.IsHungarian,
        p.EraCode,
        p.EraLabelHu,
        p.GenreCode,
        p.GenreLabelHu,
        p.PopularityScore,
        p.SourceFileName,
        p.MediaBlobUrl,
        p.InEventPool,
        CASE
            WHEN @OpenSessionId IS NULL THEN CAST(NULL AS NVARCHAR(20))
            WHEN EXISTS (
                SELECT 1 FROM @SetlistKeys sk
                WHERE sk.CatalogTrackId = p.Id
                   OR (p.YouTubeVideoId IS NOT NULL AND sk.YouTubeVideoId = p.YouTubeVideoId)
                   OR (NULLIF(p.NormKey, N'') IS NOT NULL AND sk.NormKey IN (p.NormKey, p.NormRevKey))
                   OR (LEN(ISNULL(p.NormFlat, N'')) >= 4 AND sk.NormFlat = p.NormFlat)
            ) THEN N'Setlist'
            WHEN EXISTS (
                SELECT 1 FROM @WishKeys wk
                WHERE wk.CatalogTrackId = p.Id
                   OR (p.YouTubeVideoId IS NOT NULL AND wk.YouTubeVideoId = p.YouTubeVideoId)
                   OR (NULLIF(p.NormKey, N'') IS NOT NULL AND wk.NormKey IN (p.NormKey, p.NormRevKey))
                   OR (LEN(ISNULL(p.NormFlat, N'')) >= 4 AND wk.NormFlat = p.NormFlat)
            ) THEN N'Wishlist'
            ELSE CAST(NULL AS NVARCHAR(20))
        END AS AlreadyOn
    FROM @Page p
    ORDER BY p.RowNum ASC;
END
GO


-- AP.spChangeAfterparty.sql

SET ANSI_NULLS ON;
SET QUOTED_IDENTIFIER ON;
GO

CREATE OR ALTER PROCEDURE [AP].[spChangeAfterparty]
    @EventID              BIGINT,
    @UserID               BIGINT = NULL,
    @DeviceKey            NVARCHAR(128) = NULL,
    @Action               NVARCHAR(100),
    @Json                 NVARCHAR(MAX),
    @ParsedSourceType     NVARCHAR(20) = NULL,
    @ParsedSpotifyTrackId NVARCHAR(64) = NULL,
    @ParsedYouTubeVideoId NVARCHAR(32) = NULL,
    @AllowedBlobBaseUrl   NVARCHAR(500) = NULL,
    @IsSysadmin           BIT = 0,
    @IsGuest              BIT = 0,
    @GuestNickname        NVARCHAR(150) = NULL
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;

    DECLARE @Now DATETIMEOFFSET(0) = SYSDATETIMEOFFSET();
    SET @DeviceKey = NULLIF(LOWER(LTRIM(RTRIM(@DeviceKey))), N'');
    SET @GuestNickname = NULLIF(LTRIM(RTRIM(@GuestNickname)), N'');
    SET @Action = LTRIM(RTRIM(ISNULL(@Action, N'')));
    SET @ParsedSourceType = NULLIF(LTRIM(RTRIM(@ParsedSourceType)), N'');
    SET @ParsedSpotifyTrackId = NULLIF(LTRIM(RTRIM(@ParsedSpotifyTrackId)), N'');
    SET @ParsedYouTubeVideoId = NULLIF(LTRIM(RTRIM(@ParsedYouTubeVideoId)), N'');
    SET @AllowedBlobBaseUrl = NULLIF(LTRIM(RTRIM(@AllowedBlobBaseUrl)), N'');
    WHILE @AllowedBlobBaseUrl IS NOT NULL AND RIGHT(@AllowedBlobBaseUrl, 1) = N'/'
        SET @AllowedBlobBaseUrl = LEFT(@AllowedBlobBaseUrl, LEN(@AllowedBlobBaseUrl) - 1);

    DECLARE @ExpectedLocalPrefix   NVARCHAR(550) = NULL;
    DECLARE @ExpectedCatalogPrefix NVARCHAR(550) = NULL;
    DECLARE @EventPathSegment      NVARCHAR(64) = N'/ap-media/' + CAST(ISNULL(@EventID, 0) AS NVARCHAR(20)) + N'/';
    DECLARE @CatalogPathSegment    NVARCHAR(64) = N'/ap-media/catalog/';

    IF @AllowedBlobBaseUrl IS NOT NULL AND @EventID IS NOT NULL AND @EventID > 0
    BEGIN
        DECLARE @NormBase NVARCHAR(500) = LOWER(@AllowedBlobBaseUrl);
        IF LEFT(@NormBase, 8) <> N'https://' AND LEFT(@NormBase, 7) <> N'http://'
            SET @NormBase = N'https://' + @NormBase;
        IF RIGHT(@NormBase, 9) <> N'/ap-media'
            SET @NormBase = @NormBase + N'/ap-media';
        SET @ExpectedLocalPrefix   = @NormBase + N'/' + CAST(@EventID AS NVARCHAR(20)) + N'/';
        SET @ExpectedCatalogPrefix = @NormBase + N'/catalog/';
    END

    IF @EventID IS NULL OR @EventID <= 0 OR @Action = N''
    BEGIN
        SELECT CAST(-1 AS INT) AS ReturnValue,
               N'EventID és Action megadása kötelező.' AS ReturnDescription,
               CAST(NULL AS NVARCHAR(MAX)) AS ResultJson;
        RETURN;
    END

    IF NOT EXISTS (SELECT 1 FROM [EJ].[tblEvent] WHERE id = @EventID AND ActiveFlg = 1)
    BEGIN
        SELECT CAST(-404 AS INT) AS ReturnValue,
               N'Az esemény nem található.' AS ReturnDescription,
               CAST(NULL AS NVARCHAR(MAX)) AS ResultJson;
        RETURN;
    END

    -- Role & membership check (consistent with OP.spChangeGame + SignalREndpoints; supports AP guest tokens)
    DECLARE @IsDJ BIT = 0;
    DECLARE @CallerEventUserID BIGINT = NULL;

    DECLARE @IsAudienceAction BIT = CASE
        WHEN @Action IN (N'Ap.SetReaction', N'Ap.SubmitWish', N'Ap.SetWishVote', N'Ap.ToggleWishVote') THEN 1
        ELSE 0
    END;

    IF @IsGuest = 1
    BEGIN
        IF @DeviceKey IS NULL
        BEGIN
            SELECT CAST(-401 AS INT) AS ReturnValue,
                   N'Érvénytelen vendég azonosító.' AS ReturnDescription,
                   CAST(NULL AS NVARCHAR(MAX)) AS ResultJson;
            RETURN;
        END

        SET @UserID = NULL;
        SET @IsDJ = 0;
        SET @IsSysadmin = 0;

        IF @IsAudienceAction = 0
        BEGIN
            SELECT CAST(-403 AS INT) AS ReturnValue,
                   N'Nincs DJ vagy szervezői jogosultságod ehhez a művelethez.' AS ReturnDescription,
                   CAST(NULL AS NVARCHAR(MAX)) AS ResultJson;
            RETURN;
        END
    END
    ELSE
    BEGIN
        IF @UserID IS NULL
        BEGIN
            SELECT CAST(-401 AS INT) AS ReturnValue,
                   N'Érvénytelen vagy lejárt bejelentkezési token!' AS ReturnDescription,
                   CAST(NULL AS NVARCHAR(MAX)) AS ResultJson;
            RETURN;
        END

        SELECT
            @IsDJ = CAST(ISNULL(MAX(CASE
                WHEN r.RoleTypeID IN (1, 2)
                  OR r.id = 7
                  OR LOWER(LTRIM(RTRIM(ISNULL(r.Code, N'')))) IN (
                      N'organizer', N'host', N'owner',
                      N'game_master', N'gamemaster', N'quizmaster', N'qm',
                      N'staff', N'contributor', N'dj'
                  )
                THEN 1 ELSE 0 END), 0) AS BIT),
            @CallerEventUserID = MAX(eu.id)
        FROM [EJ].[tblEventUser] eu
        LEFT JOIN [EJ].[tblEventRole] er ON eu.EventRoleID = er.id
        LEFT JOIN [EJ].[tblRole] r ON er.RoleID = r.id
        WHERE eu.EventID = @EventID
          AND eu.UserID = @UserID
          AND eu.ActiveFlg = 1;

        IF @CallerEventUserID IS NULL AND NOT (@IsSysadmin = 1 AND @Action = N'Ap.ImportCatalog')
        BEGIN
            SELECT CAST(-403 AS INT) AS ReturnValue,
                   N'Nem vagy résztvevője ennek az eseménynek.' AS ReturnDescription,
                   CAST(NULL AS NVARCHAR(MAX)) AS ResultJson;
            RETURN;
        END

        IF @IsAudienceAction = 0 AND @IsDJ = 0 AND NOT (@IsSysadmin = 1 AND @Action = N'Ap.ImportCatalog')
        BEGIN
            SELECT CAST(-403 AS INT) AS ReturnValue,
                   N'Nincs DJ vagy szervezői jogosultságod ehhez a művelethez.' AS ReturnDescription,
                   CAST(NULL AS NVARCHAR(MAX)) AS ResultJson;
            RETURN;
        END
    END

    -- SignalR outbox (DJ: _gamemaster [organizers+gamemasters], Audience: _participant, Display: _display)
    -- Never double-publish _organizer + _gamemaster.
    DECLARE @Outbox TABLE (
        TargetGroup NVARCHAR(100) NOT NULL,
        EventName   NVARCHAR(50) NOT NULL,
        PayloadJson NVARCHAR(MAX) NOT NULL
    );

    DECLARE @GrpDJ          NVARCHAR(100) = N'event_' + CAST(@EventID AS NVARCHAR(20)) + N'_gamemaster';
    DECLARE @GrpAudience    NVARCHAR(100) = N'event_' + CAST(@EventID AS NVARCHAR(20)) + N'_participant';
    DECLARE @GrpDisplay     NVARCHAR(100) = N'event_' + CAST(@EventID AS NVARCHAR(20)) + N'_display';

    DECLARE @SessionId      BIGINT = NULL;
    DECLARE @SessionStatus  NVARCHAR(20) = NULL;
    DECLARE @AllowReactions BIT = 1;
    DECLARE @AllowWishes    BIT = 1;
    DECLARE @AllowWishVotes BIT = 1;
    DECLARE @MaxWishes      INT = 3;
    DECLARE @StateVersion   BIGINT = 0;

    DECLARE @ResultJson     NVARCHAR(MAX) = NULL;
    DECLARE @ReturnDesc     NVARCHAR(500) = N'Sikeres művelet.';
    DECLARE @EmitState      BIT = 0;
    DECLARE @EmitSetlist    BIT = 0;
    DECLARE @EmitWish       BIT = 0;
    DECLARE @EmitReaction   BIT = 0;
    DECLARE @ChangedSetlistItemId BIGINT = NULL;
    DECLARE @ChangedWishId        BIGINT = NULL;
    DECLARE @WishChangeType       NVARCHAR(20) = NULL;
    DECLARE @ReactionLikeCount    INT = 0;
    DECLARE @ReactionDislikeCount INT = 0;

    BEGIN TRY
        BEGIN TRANSACTION;

        -- Load current open session (or latest session for SetStatus)
        SELECT TOP 1
            @SessionId      = s.Id,
            @SessionStatus  = s.Status,
            @AllowReactions = s.AllowReactions,
            @AllowWishes    = s.AllowWishes,
            @AllowWishVotes = s.AllowWishVotes,
            @MaxWishes      = s.MaxWishesPerUser,
            @StateVersion   = s.StateVersion
        FROM [AP].[AfterpartySessions] s WITH (UPDLOCK, HOLDLOCK)
        WHERE s.EventId = @EventID
        ORDER BY
            CASE WHEN s.Status IN (N'Draft', N'Active', N'Paused') THEN 0 ELSE 1 END,
            s.Id DESC;

        -- =====================================================================
        -- 1. Ap.EnsureSession
        -- =====================================================================
        IF @Action = N'Ap.EnsureSession'
        BEGIN
            DECLARE @ES_AllowReactionsRaw NVARCHAR(16) = LOWER(LTRIM(RTRIM(JSON_VALUE(@Json, '$.Payload.AllowReactions'))));
            DECLARE @ES_AllowWishesRaw    NVARCHAR(16) = LOWER(LTRIM(RTRIM(JSON_VALUE(@Json, '$.Payload.AllowWishes'))));
            DECLARE @ES_AllowWishVotesRaw NVARCHAR(16) = LOWER(LTRIM(RTRIM(JSON_VALUE(@Json, '$.Payload.AllowWishVotes'))));
            DECLARE @ES_MaxWishes         INT = TRY_CONVERT(INT, JSON_VALUE(@Json, '$.Payload.MaxWishesPerUser'));
            DECLARE @ES_Crossfade         INT = TRY_CONVERT(INT, JSON_VALUE(@Json, '$.Payload.CrossfadeSeconds'));
            DECLARE @ES_InitialStatus     NVARCHAR(20) = NULLIF(LTRIM(RTRIM(JSON_VALUE(@Json, '$.Payload.Status'))), N'');

            DECLARE @ES_AllowReactions BIT = CASE WHEN @ES_AllowReactionsRaw IN (N'true', N'1') THEN 1 WHEN @ES_AllowReactionsRaw IN (N'false', N'0') THEN 0 ELSE NULL END;
            DECLARE @ES_AllowWishes    BIT = CASE WHEN @ES_AllowWishesRaw IN (N'true', N'1') THEN 1 WHEN @ES_AllowWishesRaw IN (N'false', N'0') THEN 0 ELSE NULL END;
            DECLARE @ES_AllowWishVotes BIT = CASE WHEN @ES_AllowWishVotesRaw IN (N'true', N'1') THEN 1 WHEN @ES_AllowWishVotesRaw IN (N'false', N'0') THEN 0 ELSE NULL END;

            IF @ES_MaxWishes IS NOT NULL AND @ES_MaxWishes < 0
            BEGIN
                ROLLBACK TRANSACTION;
                SELECT CAST(-1 AS INT) AS ReturnValue, N'A MaxWishesPerUser értéke nem lehet negatív.' AS ReturnDescription, CAST(NULL AS NVARCHAR(MAX)) AS ResultJson;
                RETURN;
            END

            IF @ES_Crossfade IS NOT NULL AND @ES_Crossfade < 0
            BEGIN
                ROLLBACK TRANSACTION;
                SELECT CAST(-1 AS INT) AS ReturnValue, N'A CrossfadeSeconds értéke nem lehet negatív.' AS ReturnDescription, CAST(NULL AS NVARCHAR(MAX)) AS ResultJson;
                RETURN;
            END

            IF @ES_InitialStatus IS NOT NULL AND @ES_InitialStatus NOT IN (N'Draft', N'Active', N'Paused')
            BEGIN
                ROLLBACK TRANSACTION;
                SELECT CAST(-1 AS INT) AS ReturnValue, N'Érvénytelen kezdő státusz (Draft, Active vagy Paused engedélyezett).' AS ReturnDescription, CAST(NULL AS NVARCHAR(MAX)) AS ResultJson;
                RETURN;
            END

            -- Create new session if none exists or previous one is Ended
            IF @SessionId IS NULL OR @SessionStatus = N'Ended'
            BEGIN
                DECLARE @NewStatus NVARCHAR(20) = ISNULL(@ES_InitialStatus, N'Draft');
                INSERT INTO [AP].[AfterpartySessions] (
                    EventId, Status, AllowReactions, AllowWishes, AllowWishVotes,
                    MaxWishesPerUser, CrossfadeSeconds, StateVersion, CreatedAt, StartedAt, EndedAt, UpdatedAt
                )
                VALUES (
                    @EventID,
                    @NewStatus,
                    ISNULL(@ES_AllowReactions, 1),
                    ISNULL(@ES_AllowWishes, 1),
                    ISNULL(@ES_AllowWishVotes, 1),
                    ISNULL(@ES_MaxWishes, 3),
                    @ES_Crossfade,
                    1,
                    @Now,
                    CASE WHEN @NewStatus = N'Active' THEN @Now ELSE NULL END,
                    NULL,
                    @Now
                );
                SET @SessionId = SCOPE_IDENTITY();
                SET @StateVersion = 1;
                SET @ReturnDesc = N'Afterparty szesszió létrehozva.';
            END
            ELSE
            BEGIN
                -- Optional settings update on existing open session
                IF @ES_AllowReactions IS NOT NULL OR @ES_AllowWishes IS NOT NULL OR @ES_AllowWishVotes IS NOT NULL
                   OR @ES_MaxWishes IS NOT NULL OR @ES_Crossfade IS NOT NULL
                BEGIN
                    UPDATE [AP].[AfterpartySessions]
                    SET AllowReactions   = COALESCE(@ES_AllowReactions, AllowReactions),
                        AllowWishes      = COALESCE(@ES_AllowWishes, AllowWishes),
                        AllowWishVotes   = COALESCE(@ES_AllowWishVotes, AllowWishVotes),
                        MaxWishesPerUser = COALESCE(@ES_MaxWishes, MaxWishesPerUser),
                        CrossfadeSeconds = COALESCE(@ES_Crossfade, CrossfadeSeconds),
                        StateVersion     = StateVersion + 1,
                        UpdatedAt        = @Now
                    WHERE Id = @SessionId;

                    SELECT @StateVersion = StateVersion FROM [AP].[AfterpartySessions] WHERE Id = @SessionId;
                END
                SET @ReturnDesc = N'Aktív afterparty szesszió betöltve.';
            END

            SET @EmitState = 1;
            SET @ResultJson = (
                SELECT
                    s.Id, s.EventId, s.Status, s.AllowReactions, s.AllowWishes, s.AllowWishVotes,
                    s.MaxWishesPerUser, s.CrossfadeSeconds, s.StateVersion, s.CreatedAt, s.StartedAt, s.EndedAt, s.UpdatedAt
                FROM [AP].[AfterpartySessions] s
                WHERE s.Id = @SessionId
                FOR JSON PATH, WITHOUT_ARRAY_WRAPPER, INCLUDE_NULL_VALUES
            );
            SET @ResultJson = N'{"Session":' + @ResultJson + N'}';
        END

        -- =====================================================================
        -- 2. Ap.UpdateSettings
        -- =====================================================================
        ELSE IF @Action = N'Ap.UpdateSettings'
        BEGIN
            IF @SessionId IS NULL OR @SessionStatus = N'Ended'
            BEGIN
                ROLLBACK TRANSACTION;
                SELECT CAST(-1 AS INT) AS ReturnValue, N'Nincs nyitott afterparty szesszió ehhez az eseményhez.' AS ReturnDescription, CAST(NULL AS NVARCHAR(MAX)) AS ResultJson;
                RETURN;
            END

            DECLARE @US_AllowReactionsRaw NVARCHAR(16) = LOWER(LTRIM(RTRIM(JSON_VALUE(@Json, '$.Payload.AllowReactions'))));
            DECLARE @US_AllowWishesRaw    NVARCHAR(16) = LOWER(LTRIM(RTRIM(JSON_VALUE(@Json, '$.Payload.AllowWishes'))));
            DECLARE @US_AllowWishVotesRaw NVARCHAR(16) = LOWER(LTRIM(RTRIM(JSON_VALUE(@Json, '$.Payload.AllowWishVotes'))));
            DECLARE @US_MaxWishes         INT = TRY_CONVERT(INT, JSON_VALUE(@Json, '$.Payload.MaxWishesPerUser'));
            DECLARE @US_Crossfade         INT = TRY_CONVERT(INT, JSON_VALUE(@Json, '$.Payload.CrossfadeSeconds'));

            DECLARE @US_AllowReactions BIT = CASE WHEN @US_AllowReactionsRaw IN (N'true', N'1') THEN 1 WHEN @US_AllowReactionsRaw IN (N'false', N'0') THEN 0 ELSE NULL END;
            DECLARE @US_AllowWishes    BIT = CASE WHEN @US_AllowWishesRaw IN (N'true', N'1') THEN 1 WHEN @US_AllowWishesRaw IN (N'false', N'0') THEN 0 ELSE NULL END;
            DECLARE @US_AllowWishVotes BIT = CASE WHEN @US_AllowWishVotesRaw IN (N'true', N'1') THEN 1 WHEN @US_AllowWishVotesRaw IN (N'false', N'0') THEN 0 ELSE NULL END;

            IF @US_MaxWishes IS NOT NULL AND @US_MaxWishes < 0
            BEGIN
                ROLLBACK TRANSACTION;
                SELECT CAST(-1 AS INT) AS ReturnValue, N'A MaxWishesPerUser értéke nem lehet negatív.' AS ReturnDescription, CAST(NULL AS NVARCHAR(MAX)) AS ResultJson;
                RETURN;
            END

            IF @US_Crossfade IS NOT NULL AND @US_Crossfade < 0
            BEGIN
                ROLLBACK TRANSACTION;
                SELECT CAST(-1 AS INT) AS ReturnValue, N'A CrossfadeSeconds értéke nem lehet negatív.' AS ReturnDescription, CAST(NULL AS NVARCHAR(MAX)) AS ResultJson;
                RETURN;
            END

            UPDATE [AP].[AfterpartySessions]
            SET AllowReactions   = COALESCE(@US_AllowReactions, AllowReactions),
                AllowWishes      = COALESCE(@US_AllowWishes, AllowWishes),
                AllowWishVotes   = COALESCE(@US_AllowWishVotes, AllowWishVotes),
                MaxWishesPerUser = COALESCE(@US_MaxWishes, MaxWishesPerUser),
                CrossfadeSeconds = CASE WHEN EXISTS (SELECT 1 FROM OPENJSON(@Json, '$.Payload') WHERE [key] = N'CrossfadeSeconds') THEN @US_Crossfade ELSE CrossfadeSeconds END,
                StateVersion     = StateVersion + 1,
                UpdatedAt        = @Now
            WHERE Id = @SessionId;

            SELECT @StateVersion = StateVersion FROM [AP].[AfterpartySessions] WHERE Id = @SessionId;
            SET @EmitState = 1;
            SET @ReturnDesc = N'Beállítások mentve.';
            SET @ResultJson = N'{"Session":' + (
                SELECT s.Id, s.EventId, s.Status, s.AllowReactions, s.AllowWishes, s.AllowWishVotes,
                       s.MaxWishesPerUser, s.CrossfadeSeconds, s.StateVersion, s.CreatedAt, s.StartedAt, s.EndedAt, s.UpdatedAt
                FROM [AP].[AfterpartySessions] s WHERE s.Id = @SessionId
                FOR JSON PATH, WITHOUT_ARRAY_WRAPPER, INCLUDE_NULL_VALUES
            ) + N'}';
        END

        -- =====================================================================
        -- 3. Ap.SetStatus
        -- =====================================================================
        ELSE IF @Action = N'Ap.SetStatus'
        BEGIN
            IF @SessionId IS NULL
            BEGIN
                ROLLBACK TRANSACTION;
                SELECT CAST(-404 AS INT) AS ReturnValue, N'Még nincs afterparty szesszió ehhez az eseményhez.' AS ReturnDescription, CAST(NULL AS NVARCHAR(MAX)) AS ResultJson;
                RETURN;
            END

            DECLARE @SS_Status NVARCHAR(20) = LTRIM(RTRIM(ISNULL(JSON_VALUE(@Json, '$.Payload.Status'), N'')));
            IF @SS_Status NOT IN (N'Draft', N'Active', N'Paused', N'Ended')
            BEGIN
                ROLLBACK TRANSACTION;
                SELECT CAST(-1 AS INT) AS ReturnValue, N'Érvénytelen szesszió státusz (Draft, Active, Paused, Ended).' AS ReturnDescription, CAST(NULL AS NVARCHAR(MAX)) AS ResultJson;
                RETURN;
            END

            -- If ending session, mark any currently playing track as Played
            IF @SS_Status = N'Ended'
            BEGIN
                UPDATE [AP].[SetlistItems]
                SET Status = N'Played',
                    PlayedAt = @Now,
                    UpdatedAt = @Now
                WHERE SessionId = @SessionId
                  AND Status = N'Playing';

                IF @@ROWCOUNT > 0
                    SET @EmitSetlist = 1;
            END

            UPDATE [AP].[AfterpartySessions]
            SET Status       = @SS_Status,
                StartedAt    = CASE WHEN @SS_Status = N'Active' THEN COALESCE(StartedAt, @Now) ELSE StartedAt END,
                EndedAt      = CASE WHEN @SS_Status = N'Ended' THEN @Now WHEN @SS_Status IN (N'Active', N'Paused', N'Draft') THEN NULL ELSE EndedAt END,
                StateVersion = StateVersion + 1,
                UpdatedAt    = @Now
            WHERE Id = @SessionId;

            SELECT @StateVersion = StateVersion FROM [AP].[AfterpartySessions] WHERE Id = @SessionId;
            SET @EmitState = 1;
            SET @ReturnDesc = N'Szesszió állapota frissítve.';
            SET @ResultJson = N'{"Session":' + (
                SELECT s.Id, s.EventId, s.Status, s.AllowReactions, s.AllowWishes, s.AllowWishVotes,
                       s.MaxWishesPerUser, s.CrossfadeSeconds, s.StateVersion, s.CreatedAt, s.StartedAt, s.EndedAt, s.UpdatedAt
                FROM [AP].[AfterpartySessions] s WHERE s.Id = @SessionId
                FOR JSON PATH, WITHOUT_ARRAY_WRAPPER, INCLUDE_NULL_VALUES
            ) + N'}';
        END

        -- =====================================================================
        -- 4. Ap.CreateTrack
        -- =====================================================================
        ELSE IF @Action = N'Ap.CreateTrack'
        BEGIN
            DECLARE @CT_TrackId      BIGINT = TRY_CONVERT(BIGINT, JSON_VALUE(@Json, '$.Payload.TrackId'));
            DECLARE @CT_Title        NVARCHAR(250) = NULLIF(LTRIM(RTRIM(JSON_VALUE(@Json, '$.Payload.Title'))), N'');
            DECLARE @CT_Artist       NVARCHAR(250) = ISNULL(LTRIM(RTRIM(JSON_VALUE(@Json, '$.Payload.Artist'))), N'');
            DECLARE @CT_Bpm          INT = TRY_CONVERT(INT, JSON_VALUE(@Json, '$.Payload.Bpm'));
            DECLARE @CT_Genre        NVARCHAR(100) = NULLIF(LTRIM(RTRIM(JSON_VALUE(@Json, '$.Payload.Genre'))), N'');
            DECLARE @CT_Era          NVARCHAR(50)  = NULLIF(LTRIM(RTRIM(JSON_VALUE(@Json, '$.Payload.Era'))), N'');
            DECLARE @CT_Energy       TINYINT = TRY_CONVERT(TINYINT, JSON_VALUE(@Json, '$.Payload.EnergyScore'));
            DECLARE @CT_SourceType   NVARCHAR(20) = COALESCE(@ParsedSourceType, NULLIF(LTRIM(RTRIM(JSON_VALUE(@Json, '$.Payload.SourceType'))), N''), N'Local');
            DECLARE @CT_LocalPath    NVARCHAR(500) = NULLIF(LTRIM(RTRIM(JSON_VALUE(@Json, '$.Payload.LocalFilePath'))), N'');
            DECLARE @CT_SpotifyId    NVARCHAR(64)  = COALESCE(@ParsedSpotifyTrackId, NULLIF(LTRIM(RTRIM(JSON_VALUE(@Json, '$.Payload.SpotifyTrackId'))), N''));
            DECLARE @CT_YouTubeId    NVARCHAR(32)  = COALESCE(@ParsedYouTubeVideoId, NULLIF(LTRIM(RTRIM(JSON_VALUE(@Json, '$.Payload.YouTubeVideoId'))), N''));
            DECLARE @CT_Duration     INT = TRY_CONVERT(INT, JSON_VALUE(@Json, '$.Payload.DurationSeconds'));
            DECLARE @CT_IsGlobalRaw  NVARCHAR(16) = LOWER(LTRIM(RTRIM(JSON_VALUE(@Json, '$.Payload.IsGlobal'))));
            DECLARE @CT_EventId      BIGINT = CASE WHEN @CT_IsGlobalRaw IN (N'true', N'1') THEN NULL ELSE @EventID END;

            IF @CT_Title IS NULL
            BEGIN
                ROLLBACK TRANSACTION;
                SELECT CAST(-1 AS INT) AS ReturnValue, N'A zeneszám címe (Title) kötelező.' AS ReturnDescription, CAST(NULL AS NVARCHAR(MAX)) AS ResultJson;
                RETURN;
            END

            IF @CT_SourceType NOT IN (N'Local', N'Spotify', N'YouTube', N'Text')
            BEGIN
                ROLLBACK TRANSACTION;
                SELECT CAST(-1 AS INT) AS ReturnValue, N'Érvénytelen SourceType (Local, Spotify, YouTube, Text).' AS ReturnDescription, CAST(NULL AS NVARCHAR(MAX)) AS ResultJson;
                RETURN;
            END

            IF @CT_Energy IS NOT NULL AND (@CT_Energy < 1 OR @CT_Energy > 100)
            BEGIN
                ROLLBACK TRANSACTION;
                SELECT CAST(-1 AS INT) AS ReturnValue, N'Az EnergyScore 1 és 100 között lehet.' AS ReturnDescription, CAST(NULL AS NVARCHAR(MAX)) AS ResultJson;
                RETURN;
            END

            IF @CT_Bpm IS NOT NULL AND (@CT_Bpm < 20 OR @CT_Bpm > 300)
            BEGIN
                ROLLBACK TRANSACTION;
                SELECT CAST(-1 AS INT) AS ReturnValue, N'A BPM érték 20 és 300 között lehet.' AS ReturnDescription, CAST(NULL AS NVARCHAR(MAX)) AS ResultJson;
                RETURN;
            END

            IF @CT_Duration IS NOT NULL AND @CT_Duration <= 0
            BEGIN
                ROLLBACK TRANSACTION;
                SELECT CAST(-1 AS INT) AS ReturnValue, N'A DurationSeconds csak pozitív egész szám lehet.' AS ReturnDescription, CAST(NULL AS NVARCHAR(MAX)) AS ResultJson;
                RETURN;
            END

            IF @CT_SourceType = N'Local' AND @CT_LocalPath IS NOT NULL
            BEGIN
                DECLARE @CT_Lower NVARCHAR(500) = LOWER(@CT_LocalPath);
                DECLARE @CT_SlashIdx INT = CASE WHEN LEFT(@CT_Lower, 8) = N'https://' THEN CHARINDEX(N'/', @CT_Lower, 9) ELSE 0 END;
                DECLARE @CT_Host NVARCHAR(255) = CASE WHEN @CT_SlashIdx > 9 THEN SUBSTRING(@CT_Lower, 9, @CT_SlashIdx - 9) ELSE N'' END;
                DECLARE @CT_Path NVARCHAR(500) = CASE WHEN @CT_SlashIdx > 9 THEN SUBSTRING(@CT_Lower, @CT_SlashIdx, LEN(@CT_Lower)) ELSE N'' END;

                DECLARE @CT_UrlValid BIT = CASE
                    WHEN CHARINDEX(N'?', @CT_Lower) > 0
                      OR CHARINDEX(N'#', @CT_Lower) > 0
                      OR CHARINDEX(N'..', @CT_Lower) > 0
                      OR CHARINDEX(N'\', @CT_Lower) > 0
                      OR CHARINDEX(N' ', @CT_Lower) > 0
                      OR CHARINDEX(CHAR(9), @CT_Lower) > 0
                      OR CHARINDEX(CHAR(10), @CT_Lower) > 0
                      OR CHARINDEX(CHAR(13), @CT_Lower) > 0
                    THEN 0
                    WHEN @ExpectedLocalPrefix IS NOT NULL
                         AND LEFT(@CT_Lower, LEN(@ExpectedLocalPrefix)) = @ExpectedLocalPrefix
                         AND LEN(@CT_Lower) > LEN(@ExpectedLocalPrefix)
                         AND CHARINDEX(N'/', SUBSTRING(@CT_Lower, LEN(@ExpectedLocalPrefix) + 1, LEN(@CT_Lower))) = 0
                    THEN 1
                    WHEN @ExpectedCatalogPrefix IS NOT NULL
                         AND LEFT(@CT_Lower, LEN(@ExpectedCatalogPrefix)) = @ExpectedCatalogPrefix
                         AND LEN(@CT_Lower) > LEN(@ExpectedCatalogPrefix)
                         AND CHARINDEX(N'/', SUBSTRING(@CT_Lower, LEN(@ExpectedCatalogPrefix) + 1, LEN(@CT_Lower))) = 0
                    THEN 1
                    WHEN @ExpectedLocalPrefix IS NULL
                         AND LEN(@CT_Host) > 22
                         AND RIGHT(@CT_Host, 22) = N'.blob.core.windows.net'
                         AND CHARINDEX(N'@', @CT_Host) = 0
                         AND (
                             (
                                 LEFT(@CT_Path, LEN(@EventPathSegment)) = @EventPathSegment
                                 AND LEN(@CT_Path) > LEN(@EventPathSegment)
                                 AND CHARINDEX(N'/', SUBSTRING(@CT_Path, LEN(@EventPathSegment) + 1, LEN(@CT_Path))) = 0
                             )
                             OR (
                                 LEFT(@CT_Path, LEN(@CatalogPathSegment)) = @CatalogPathSegment
                                 AND LEN(@CT_Path) > LEN(@CatalogPathSegment)
                                 AND CHARINDEX(N'/', SUBSTRING(@CT_Path, LEN(@CatalogPathSegment) + 1, LEN(@CT_Path))) = 0
                             )
                         )
                    THEN 1
                    ELSE 0
                END;

                IF @CT_UrlValid = 0
                BEGIN
                    ROLLBACK TRANSACTION;
                    SELECT CAST(-1 AS INT) AS ReturnValue, N'Csak feltöltött EventJoy hangfájl engedélyezett' AS ReturnDescription, CAST(NULL AS NVARCHAR(MAX)) AS ResultJson;
                    RETURN;
                END
            END

            IF @CT_TrackId IS NOT NULL AND @CT_TrackId > 0
            BEGIN
                IF NOT EXISTS (SELECT 1 FROM [AP].[Tracks] WHERE Id = @CT_TrackId AND (EventId = @EventID OR EventId IS NULL))
                BEGIN
                    ROLLBACK TRANSACTION;
                    SELECT CAST(-404 AS INT) AS ReturnValue, N'A módosítandó zeneszám nem található.' AS ReturnDescription, CAST(NULL AS NVARCHAR(MAX)) AS ResultJson;
                    RETURN;
                END

                UPDATE [AP].[Tracks]
                SET Title           = @CT_Title,
                    Artist          = @CT_Artist,
                    Bpm             = @CT_Bpm,
                    Genre           = @CT_Genre,
                    Era             = @CT_Era,
                    EnergyScore     = @CT_Energy,
                    SourceType      = @CT_SourceType,
                    LocalFilePath   = @CT_LocalPath,
                    SpotifyTrackId  = @CT_SpotifyId,
                    YouTubeVideoId  = @CT_YouTubeId,
                    DurationSeconds = @CT_Duration
                WHERE Id = @CT_TrackId;
            END
            ELSE
            BEGIN
                INSERT INTO [AP].[Tracks] (
                    EventId, Title, Artist, Bpm, Genre, Era, EnergyScore,
                    SourceType, LocalFilePath, SpotifyTrackId, YouTubeVideoId, DurationSeconds, ActiveFlg, CreatedAt
                )
                VALUES (
                    @CT_EventId, @CT_Title, @CT_Artist, @CT_Bpm, @CT_Genre, @CT_Era, @CT_Energy,
                    @CT_SourceType, @CT_LocalPath, @CT_SpotifyId, @CT_YouTubeId, @CT_Duration, 1, @Now
                );
                SET @CT_TrackId = SCOPE_IDENTITY();
            END

            SET @ReturnDesc = N'Zeneszám elmentve a katalógusba.';
            SET @ResultJson = N'{"Track":' + (
                SELECT Id, EventId, Title, Artist, Bpm, Genre, Era, EnergyScore,
                       SourceType, LocalFilePath, SpotifyTrackId, YouTubeVideoId, DurationSeconds, CreatedAt
                FROM [AP].[Tracks] WHERE Id = @CT_TrackId
                FOR JSON PATH, WITHOUT_ARRAY_WRAPPER, INCLUDE_NULL_VALUES
            ) + N'}';
        END

        -- =====================================================================
        -- 5. Ap.AddTrackToSetlist
        -- =====================================================================
        ELSE IF @Action = N'Ap.AddTrackToSetlist'
        BEGIN
            IF @SessionId IS NULL OR @SessionStatus = N'Ended'
            BEGIN
                ROLLBACK TRANSACTION;
                SELECT CAST(-1 AS INT) AS ReturnValue, N'Nincs nyitott afterparty szesszió.' AS ReturnDescription, CAST(NULL AS NVARCHAR(MAX)) AS ResultJson;
                RETURN;
            END

            DECLARE @AT_TrackId     BIGINT = TRY_CONVERT(BIGINT, JSON_VALUE(@Json, '$.Payload.TrackId'));
            DECLARE @AT_SortOrder   INT = TRY_CONVERT(INT, JSON_VALUE(@Json, '$.Payload.SortOrder'));
            DECLARE @AT_LockedRaw   NVARCHAR(16) = LOWER(LTRIM(RTRIM(JSON_VALUE(@Json, '$.Payload.Locked'))));
            DECLARE @AT_Locked      BIT = CASE WHEN @AT_LockedRaw IN (N'true', N'1') THEN 1 ELSE 0 END;

            IF @AT_TrackId IS NOT NULL AND @AT_TrackId > 0
            BEGIN
                IF NOT EXISTS (SELECT 1 FROM [AP].[Tracks] WHERE Id = @AT_TrackId AND ActiveFlg = 1 AND (EventId = @EventID OR EventId IS NULL))
                BEGIN
                    ROLLBACK TRANSACTION;
                    SELECT CAST(-404 AS INT) AS ReturnValue, N'A kiválasztott zeneszám nem található.' AS ReturnDescription, CAST(NULL AS NVARCHAR(MAX)) AS ResultJson;
                    RETURN;
                END
            END
            ELSE
            BEGIN
                DECLARE @AT_Title      NVARCHAR(250) = NULLIF(LTRIM(RTRIM(JSON_VALUE(@Json, '$.Payload.Title'))), N'');
                DECLARE @AT_Artist     NVARCHAR(250) = ISNULL(LTRIM(RTRIM(JSON_VALUE(@Json, '$.Payload.Artist'))), N'');
                DECLARE @AT_Bpm        INT = TRY_CONVERT(INT, JSON_VALUE(@Json, '$.Payload.Bpm'));
                DECLARE @AT_Genre      NVARCHAR(100) = NULLIF(LTRIM(RTRIM(JSON_VALUE(@Json, '$.Payload.Genre'))), N'');
                DECLARE @AT_Era        NVARCHAR(50)  = NULLIF(LTRIM(RTRIM(JSON_VALUE(@Json, '$.Payload.Era'))), N'');
                DECLARE @AT_Energy     TINYINT = TRY_CONVERT(TINYINT, JSON_VALUE(@Json, '$.Payload.EnergyScore'));
                DECLARE @AT_SourceType NVARCHAR(20) = COALESCE(@ParsedSourceType, NULLIF(LTRIM(RTRIM(JSON_VALUE(@Json, '$.Payload.SourceType'))), N''), N'Local');
                DECLARE @AT_LocalPath  NVARCHAR(500) = NULLIF(LTRIM(RTRIM(JSON_VALUE(@Json, '$.Payload.LocalFilePath'))), N'');
                DECLARE @AT_SpotifyId  NVARCHAR(64)  = COALESCE(@ParsedSpotifyTrackId, NULLIF(LTRIM(RTRIM(JSON_VALUE(@Json, '$.Payload.SpotifyTrackId'))), N''));
                DECLARE @AT_YouTubeId  NVARCHAR(32)  = COALESCE(@ParsedYouTubeVideoId, NULLIF(LTRIM(RTRIM(JSON_VALUE(@Json, '$.Payload.YouTubeVideoId'))), N''));
                DECLARE @AT_Duration   INT = TRY_CONVERT(INT, JSON_VALUE(@Json, '$.Payload.DurationSeconds'));

                IF @AT_Title IS NULL
                BEGIN
                    ROLLBACK TRANSACTION;
                    SELECT CAST(-1 AS INT) AS ReturnValue, N'TrackId vagy Title megadása kötelező.' AS ReturnDescription, CAST(NULL AS NVARCHAR(MAX)) AS ResultJson;
                    RETURN;
                END

                IF @AT_SourceType NOT IN (N'Local', N'Spotify', N'YouTube', N'Text')
                BEGIN
                    ROLLBACK TRANSACTION;
                    SELECT CAST(-1 AS INT) AS ReturnValue, N'Érvénytelen SourceType.' AS ReturnDescription, CAST(NULL AS NVARCHAR(MAX)) AS ResultJson;
                    RETURN;
                END

                IF @AT_Energy IS NOT NULL AND (@AT_Energy < 1 OR @AT_Energy > 100)
                BEGIN
                    ROLLBACK TRANSACTION;
                    SELECT CAST(-1 AS INT) AS ReturnValue, N'Az EnergyScore 1 és 100 között lehet.' AS ReturnDescription, CAST(NULL AS NVARCHAR(MAX)) AS ResultJson;
                    RETURN;
                END

                IF @AT_Bpm IS NOT NULL AND (@AT_Bpm < 20 OR @AT_Bpm > 300)
                BEGIN
                    ROLLBACK TRANSACTION;
                    SELECT CAST(-1 AS INT) AS ReturnValue, N'A BPM érték 20 és 300 között lehet.' AS ReturnDescription, CAST(NULL AS NVARCHAR(MAX)) AS ResultJson;
                    RETURN;
                END

                IF @AT_Duration IS NOT NULL AND @AT_Duration <= 0
                BEGIN
                    ROLLBACK TRANSACTION;
                    SELECT CAST(-1 AS INT) AS ReturnValue, N'A DurationSeconds csak pozitív egész szám lehet.' AS ReturnDescription, CAST(NULL AS NVARCHAR(MAX)) AS ResultJson;
                    RETURN;
                END

                IF @AT_SourceType = N'Local' AND @AT_LocalPath IS NOT NULL
                BEGIN
                    DECLARE @AT_Lower NVARCHAR(500) = LOWER(@AT_LocalPath);
                    DECLARE @AT_SlashIdx INT = CASE WHEN LEFT(@AT_Lower, 8) = N'https://' THEN CHARINDEX(N'/', @AT_Lower, 9) ELSE 0 END;
                    DECLARE @AT_Host NVARCHAR(255) = CASE WHEN @AT_SlashIdx > 9 THEN SUBSTRING(@AT_Lower, 9, @AT_SlashIdx - 9) ELSE N'' END;
                    DECLARE @AT_Path NVARCHAR(500) = CASE WHEN @AT_SlashIdx > 9 THEN SUBSTRING(@AT_Lower, @AT_SlashIdx, LEN(@AT_Lower)) ELSE N'' END;

                    DECLARE @AT_UrlValid BIT = CASE
                        WHEN CHARINDEX(N'?', @AT_Lower) > 0
                          OR CHARINDEX(N'#', @AT_Lower) > 0
                          OR CHARINDEX(N'..', @AT_Lower) > 0
                          OR CHARINDEX(N'\', @AT_Lower) > 0
                          OR CHARINDEX(N' ', @AT_Lower) > 0
                          OR CHARINDEX(CHAR(9), @AT_Lower) > 0
                          OR CHARINDEX(CHAR(10), @AT_Lower) > 0
                          OR CHARINDEX(CHAR(13), @AT_Lower) > 0
                        THEN 0
                        WHEN @ExpectedLocalPrefix IS NOT NULL
                             AND LEFT(@AT_Lower, LEN(@ExpectedLocalPrefix)) = @ExpectedLocalPrefix
                             AND LEN(@AT_Lower) > LEN(@ExpectedLocalPrefix)
                             AND CHARINDEX(N'/', SUBSTRING(@AT_Lower, LEN(@ExpectedLocalPrefix) + 1, LEN(@AT_Lower))) = 0
                        THEN 1
                        WHEN @ExpectedCatalogPrefix IS NOT NULL
                             AND LEFT(@AT_Lower, LEN(@ExpectedCatalogPrefix)) = @ExpectedCatalogPrefix
                             AND LEN(@AT_Lower) > LEN(@ExpectedCatalogPrefix)
                             AND CHARINDEX(N'/', SUBSTRING(@AT_Lower, LEN(@ExpectedCatalogPrefix) + 1, LEN(@AT_Lower))) = 0
                        THEN 1
                        WHEN @ExpectedLocalPrefix IS NULL
                             AND LEN(@AT_Host) > 22
                             AND RIGHT(@AT_Host, 22) = N'.blob.core.windows.net'
                             AND CHARINDEX(N'@', @AT_Host) = 0
                             AND (
                                 (
                                     LEFT(@AT_Path, LEN(@EventPathSegment)) = @EventPathSegment
                                     AND LEN(@AT_Path) > LEN(@EventPathSegment)
                                     AND CHARINDEX(N'/', SUBSTRING(@AT_Path, LEN(@EventPathSegment) + 1, LEN(@AT_Path))) = 0
                                 )
                                 OR (
                                     LEFT(@AT_Path, LEN(@CatalogPathSegment)) = @CatalogPathSegment
                                     AND LEN(@AT_Path) > LEN(@CatalogPathSegment)
                                     AND CHARINDEX(N'/', SUBSTRING(@AT_Path, LEN(@CatalogPathSegment) + 1, LEN(@AT_Path))) = 0
                                 )
                             )
                        THEN 1
                        ELSE 0
                    END;

                    IF @AT_UrlValid = 0
                    BEGIN
                        ROLLBACK TRANSACTION;
                        SELECT CAST(-1 AS INT) AS ReturnValue, N'Csak feltöltött EventJoy hangfájl engedélyezett' AS ReturnDescription, CAST(NULL AS NVARCHAR(MAX)) AS ResultJson;
                        RETURN;
                    END
                END

                INSERT INTO [AP].[Tracks] (
                    EventId, Title, Artist, Bpm, Genre, Era, EnergyScore,
                    SourceType, LocalFilePath, SpotifyTrackId, YouTubeVideoId, DurationSeconds, ActiveFlg, CreatedAt
                )
                VALUES (
                    @EventID, @AT_Title, @AT_Artist, @AT_Bpm, @AT_Genre, @AT_Era, @AT_Energy,
                    @AT_SourceType, @AT_LocalPath, @AT_SpotifyId, @AT_YouTubeId, @AT_Duration, 1, @Now
                );
                SET @AT_TrackId = SCOPE_IDENTITY();
            END

            IF @AT_SortOrder IS NULL OR @AT_SortOrder <= 0
            BEGIN
                SELECT @AT_SortOrder = ISNULL(MAX(SortOrder), 0) + 1
                FROM [AP].[SetlistItems]
                WHERE SessionId = @SessionId;
            END
            ELSE
            BEGIN
                UPDATE [AP].[SetlistItems]
                SET SortOrder = SortOrder + 1,
                    UpdatedAt = @Now
                WHERE SessionId = @SessionId
                  AND SortOrder >= @AT_SortOrder;
            END

            INSERT INTO [AP].[SetlistItems] (
                SessionId, TrackId, SortOrder, Status, LikeCount, DislikeCount, Locked, AcceptedFromWishId, CreatedAt, UpdatedAt
            )
            VALUES (
                @SessionId, @AT_TrackId, @AT_SortOrder, N'Queued', 0, 0, @AT_Locked, NULL, @Now, @Now
            );
            SET @ChangedSetlistItemId = SCOPE_IDENTITY();

            UPDATE [AP].[AfterpartySessions] SET StateVersion = StateVersion + 1, UpdatedAt = @Now WHERE Id = @SessionId;
            SELECT @StateVersion = StateVersion FROM [AP].[AfterpartySessions] WHERE Id = @SessionId;

            SET @EmitSetlist = 1;
            SET @ReturnDesc = N'Szám hozzáadva a setlisthez.';
            SET @ResultJson = (
                SELECT @SessionId AS SessionId, @StateVersion AS StateVersion, @ChangedSetlistItemId AS SetlistItemId, @AT_TrackId AS TrackId, @AT_SortOrder AS SortOrder
                FOR JSON PATH, WITHOUT_ARRAY_WRAPPER
            );
        END

        -- =====================================================================
        -- 6. Ap.ReorderSetlist
        -- =====================================================================
        ELSE IF @Action = N'Ap.ReorderSetlist'
        BEGIN
            IF @SessionId IS NULL OR @SessionStatus = N'Ended'
            BEGIN
                ROLLBACK TRANSACTION;
                SELECT CAST(-1 AS INT) AS ReturnValue, N'Nincs nyitott afterparty szesszió.' AS ReturnDescription, CAST(NULL AS NVARCHAR(MAX)) AS ResultJson;
                RETURN;
            END

            DECLARE @ReorderMap TABLE (
                SetlistItemId BIGINT NOT NULL PRIMARY KEY,
                NewSortOrder  INT NOT NULL
            );

            IF JSON_QUERY(@Json, '$.Payload.OrderedItemIds') IS NOT NULL
            BEGIN
                INSERT INTO @ReorderMap (SetlistItemId, NewSortOrder)
                SELECT
                    TRY_CONVERT(BIGINT, [value]),
                    TRY_CONVERT(INT, [key]) + 1
                FROM OPENJSON(@Json, '$.Payload.OrderedItemIds')
                WHERE TRY_CONVERT(BIGINT, [value]) IS NOT NULL;
            END
            ELSE IF JSON_QUERY(@Json, '$.Payload.Items') IS NOT NULL
            BEGIN
                INSERT INTO @ReorderMap (SetlistItemId, NewSortOrder)
                SELECT
                    SetlistItemId,
                    SortOrder
                FROM OPENJSON(@Json, '$.Payload.Items')
                WITH (
                    SetlistItemId BIGINT '$.SetlistItemId',
                    SortOrder     INT    '$.SortOrder'
                )
                WHERE SetlistItemId IS NOT NULL AND SortOrder IS NOT NULL;
            END

            IF NOT EXISTS (SELECT 1 FROM @ReorderMap)
            BEGIN
                ROLLBACK TRANSACTION;
                SELECT CAST(-1 AS INT) AS ReturnValue, N'Üres átrendezési lista (OrderedItemIds vagy Items kötelező).' AS ReturnDescription, CAST(NULL AS NVARCHAR(MAX)) AS ResultJson;
                RETURN;
            END

            -- Verify all items belong to this session
            IF EXISTS (
                SELECT 1 FROM @ReorderMap m
                WHERE NOT EXISTS (SELECT 1 FROM [AP].[SetlistItems] si WHERE si.Id = m.SetlistItemId AND si.SessionId = @SessionId)
            )
            BEGIN
                ROLLBACK TRANSACTION;
                SELECT CAST(-1 AS INT) AS ReturnValue, N'A lista olyan tételt tartalmaz, amely nem ehhez a szesszióhoz tartozik.' AS ReturnDescription, CAST(NULL AS NVARCHAR(MAX)) AS ResultJson;
                RETURN;
            END

            -- Enforce Locked = 1 items cannot be moved
            IF EXISTS (
                SELECT 1
                FROM @ReorderMap m
                INNER JOIN [AP].[SetlistItems] si ON si.Id = m.SetlistItemId
                WHERE si.Locked = 1 AND si.SortOrder <> m.NewSortOrder
            )
            BEGIN
                ROLLBACK TRANSACTION;
                SELECT CAST(-1 AS INT) AS ReturnValue, N'Zárolt szám sorrendje nem módosítható feloldás nélkül.' AS ReturnDescription, CAST(NULL AS NVARCHAR(MAX)) AS ResultJson;
                RETURN;
            END

            UPDATE si
            SET si.SortOrder = m.NewSortOrder,
                si.UpdatedAt = @Now
            FROM [AP].[SetlistItems] si
            INNER JOIN @ReorderMap m ON m.SetlistItemId = si.Id
            WHERE si.SessionId = @SessionId;

            UPDATE [AP].[AfterpartySessions] SET StateVersion = StateVersion + 1, UpdatedAt = @Now WHERE Id = @SessionId;
            SELECT @StateVersion = StateVersion FROM [AP].[AfterpartySessions] WHERE Id = @SessionId;

            SET @EmitSetlist = 1;
            SET @ReturnDesc = N'Setlist sorrend frissítve.';
            SET @ResultJson = (SELECT @SessionId AS SessionId, @StateVersion AS StateVersion FOR JSON PATH, WITHOUT_ARRAY_WRAPPER);
        END

        -- =====================================================================
        -- 7. Ap.SetPlaying
        -- =====================================================================
        ELSE IF @Action = N'Ap.SetPlaying'
        BEGIN
            IF @SessionId IS NULL OR @SessionStatus = N'Ended'
            BEGIN
                ROLLBACK TRANSACTION;
                SELECT CAST(-1 AS INT) AS ReturnValue, N'Nincs nyitott afterparty szesszió.' AS ReturnDescription, CAST(NULL AS NVARCHAR(MAX)) AS ResultJson;
                RETURN;
            END

            DECLARE @SP_ItemId BIGINT = TRY_CONVERT(BIGINT, JSON_VALUE(@Json, '$.Payload.SetlistItemId'));
            IF @SP_ItemId IS NULL OR NOT EXISTS (SELECT 1 FROM [AP].[SetlistItems] WHERE Id = @SP_ItemId AND SessionId = @SessionId)
            BEGIN
                ROLLBACK TRANSACTION;
                SELECT CAST(-404 AS INT) AS ReturnValue, N'A megadott setlist elem nem található.' AS ReturnDescription, CAST(NULL AS NVARCHAR(MAX)) AS ResultJson;
                RETURN;
            END

            -- Mark previously playing item as Played
            UPDATE [AP].[SetlistItems]
            SET Status    = N'Played',
                PlayedAt  = @Now,
                UpdatedAt = @Now
            WHERE SessionId = @SessionId
              AND Status = N'Playing'
              AND Id <> @SP_ItemId;

            UPDATE [AP].[SetlistItems]
            SET Status    = N'Playing',
                StartedAt = @Now,
                PlayedAt  = NULL,
                UpdatedAt = @Now
            WHERE Id = @SP_ItemId AND SessionId = @SessionId;

            SET @ChangedSetlistItemId = @SP_ItemId;
            UPDATE [AP].[AfterpartySessions] SET StateVersion = StateVersion + 1, UpdatedAt = @Now WHERE Id = @SessionId;
            SELECT @StateVersion = StateVersion FROM [AP].[AfterpartySessions] WHERE Id = @SessionId;

            SET @EmitSetlist = 1;
            SET @ReturnDesc = N'Aktuális szám elindítva.';
            SET @ResultJson = (SELECT @SessionId AS SessionId, @StateVersion AS StateVersion, @SP_ItemId AS SetlistItemId FOR JSON PATH, WITHOUT_ARRAY_WRAPPER);
        END

        -- =====================================================================
        -- 8. Ap.MarkPlayed
        -- =====================================================================
        ELSE IF @Action = N'Ap.MarkPlayed'
        BEGIN
            IF @SessionId IS NULL OR @SessionStatus = N'Ended'
            BEGIN
                ROLLBACK TRANSACTION;
                SELECT CAST(-1 AS INT) AS ReturnValue, N'Nincs nyitott afterparty szesszió.' AS ReturnDescription, CAST(NULL AS NVARCHAR(MAX)) AS ResultJson;
                RETURN;
            END

            DECLARE @MP_ItemId BIGINT = TRY_CONVERT(BIGINT, JSON_VALUE(@Json, '$.Payload.SetlistItemId'));
            DECLARE @MP_AutoAdvanceRaw NVARCHAR(16) = LOWER(LTRIM(RTRIM(JSON_VALUE(@Json, '$.Payload.AutoAdvance'))));
            DECLARE @MP_AutoAdvance BIT = CASE WHEN @MP_AutoAdvanceRaw IN (N'true', N'1') THEN 1 ELSE 0 END;

            IF @MP_ItemId IS NULL
            BEGIN
                SELECT TOP 1 @MP_ItemId = Id
                FROM [AP].[SetlistItems]
                WHERE SessionId = @SessionId AND Status = N'Playing';
            END

            IF @MP_ItemId IS NULL OR NOT EXISTS (SELECT 1 FROM [AP].[SetlistItems] WHERE Id = @MP_ItemId AND SessionId = @SessionId)
            BEGIN
                ROLLBACK TRANSACTION;
                SELECT CAST(-404 AS INT) AS ReturnValue, N'Nincs lejátszottnak jelölhető setlist elem.' AS ReturnDescription, CAST(NULL AS NVARCHAR(MAX)) AS ResultJson;
                RETURN;
            END

            UPDATE [AP].[SetlistItems]
            SET Status    = N'Played',
                PlayedAt  = @Now,
                UpdatedAt = @Now
            WHERE Id = @MP_ItemId AND SessionId = @SessionId;

            DECLARE @MP_NextPlayingId BIGINT = NULL;
            IF @MP_AutoAdvance = 1
            BEGIN
                SELECT TOP 1 @MP_NextPlayingId = Id
                FROM [AP].[SetlistItems]
                WHERE SessionId = @SessionId AND Status = N'Queued'
                ORDER BY SortOrder ASC, Id ASC;

                IF @MP_NextPlayingId IS NOT NULL
                BEGIN
                    UPDATE [AP].[SetlistItems]
                    SET Status    = N'Playing',
                        StartedAt = @Now,
                        PlayedAt  = NULL,
                        UpdatedAt = @Now
                    WHERE Id = @MP_NextPlayingId;
                END
            END

            SET @ChangedSetlistItemId = COALESCE(@MP_NextPlayingId, @MP_ItemId);
            UPDATE [AP].[AfterpartySessions] SET StateVersion = StateVersion + 1, UpdatedAt = @Now WHERE Id = @SessionId;
            SELECT @StateVersion = StateVersion FROM [AP].[AfterpartySessions] WHERE Id = @SessionId;

            SET @EmitSetlist = 1;
            SET @ReturnDesc = N'Szám lejátszottnak jelölve.';
            SET @ResultJson = (
                SELECT @SessionId AS SessionId, @StateVersion AS StateVersion, @MP_ItemId AS PlayedSetlistItemId, @MP_NextPlayingId AS NextPlayingSetlistItemId
                FOR JSON PATH, WITHOUT_ARRAY_WRAPPER, INCLUDE_NULL_VALUES
            );
        END

        -- =====================================================================
        -- 9. Ap.Skip
        -- =====================================================================
        ELSE IF @Action = N'Ap.Skip'
        BEGIN
            IF @SessionId IS NULL OR @SessionStatus = N'Ended'
            BEGIN
                ROLLBACK TRANSACTION;
                SELECT CAST(-1 AS INT) AS ReturnValue, N'Nincs nyitott afterparty szesszió.' AS ReturnDescription, CAST(NULL AS NVARCHAR(MAX)) AS ResultJson;
                RETURN;
            END

            DECLARE @SK_ItemId BIGINT = TRY_CONVERT(BIGINT, JSON_VALUE(@Json, '$.Payload.SetlistItemId'));
            DECLARE @SK_AutoAdvanceRaw NVARCHAR(16) = LOWER(LTRIM(RTRIM(JSON_VALUE(@Json, '$.Payload.AutoAdvance'))));
            DECLARE @SK_AutoAdvance BIT = CASE WHEN @SK_AutoAdvanceRaw IN (N'true', N'1') THEN 1 ELSE 0 END;
            DECLARE @SK_PrevStatus NVARCHAR(20) = NULL;
            DECLARE @SK_Locked BIT = 0;

            SELECT @SK_PrevStatus = Status, @SK_Locked = Locked
            FROM [AP].[SetlistItems]
            WHERE Id = @SK_ItemId AND SessionId = @SessionId;

            IF @SK_PrevStatus IS NULL
            BEGIN
                ROLLBACK TRANSACTION;
                SELECT CAST(-404 AS INT) AS ReturnValue, N'A megadott setlist elem nem található.' AS ReturnDescription, CAST(NULL AS NVARCHAR(MAX)) AS ResultJson;
                RETURN;
            END

            IF @SK_Locked = 1
            BEGIN
                ROLLBACK TRANSACTION;
                SELECT CAST(-1 AS INT) AS ReturnValue, N'Zárolt szám nem ugorható át feloldás nélkül.' AS ReturnDescription, CAST(NULL AS NVARCHAR(MAX)) AS ResultJson;
                RETURN;
            END

            UPDATE [AP].[SetlistItems]
            SET Status    = N'Skipped',
                PlayedAt  = @Now,
                UpdatedAt = @Now
            WHERE Id = @SK_ItemId AND SessionId = @SessionId;

            DECLARE @SK_NextPlayingId BIGINT = NULL;
            IF @SK_AutoAdvance = 1 AND @SK_PrevStatus = N'Playing'
            BEGIN
                SELECT TOP 1 @SK_NextPlayingId = Id
                FROM [AP].[SetlistItems]
                WHERE SessionId = @SessionId AND Status = N'Queued'
                ORDER BY SortOrder ASC, Id ASC;

                IF @SK_NextPlayingId IS NOT NULL
                BEGIN
                    UPDATE [AP].[SetlistItems]
                    SET Status    = N'Playing',
                        StartedAt = @Now,
                        PlayedAt  = NULL,
                        UpdatedAt = @Now
                    WHERE Id = @SK_NextPlayingId;
                END
            END

            SET @ChangedSetlistItemId = @SK_ItemId;
            UPDATE [AP].[AfterpartySessions] SET StateVersion = StateVersion + 1, UpdatedAt = @Now WHERE Id = @SessionId;
            SELECT @StateVersion = StateVersion FROM [AP].[AfterpartySessions] WHERE Id = @SessionId;

            SET @EmitSetlist = 1;
            SET @ReturnDesc = N'Szám átugorva.';
            SET @ResultJson = (
                SELECT @SessionId AS SessionId, @StateVersion AS StateVersion, @SK_ItemId AS SkippedSetlistItemId, @SK_NextPlayingId AS NextPlayingSetlistItemId
                FOR JSON PATH, WITHOUT_ARRAY_WRAPPER, INCLUDE_NULL_VALUES
            );
        END

        -- =====================================================================
        -- 10. Ap.SetHoldLock (aliases: Ap.Hold, Ap.Lock, Ap.HoldLock)
        -- =====================================================================
        ELSE IF @Action IN (N'Ap.SetHoldLock', N'Ap.Hold', N'Ap.Lock', N'Ap.HoldLock')
        BEGIN
            IF @SessionId IS NULL OR @SessionStatus = N'Ended'
            BEGIN
                ROLLBACK TRANSACTION;
                SELECT CAST(-1 AS INT) AS ReturnValue, N'Nincs nyitott afterparty szesszió.' AS ReturnDescription, CAST(NULL AS NVARCHAR(MAX)) AS ResultJson;
                RETURN;
            END

            DECLARE @HL_ItemId BIGINT = TRY_CONVERT(BIGINT, JSON_VALUE(@Json, '$.Payload.SetlistItemId'));
            DECLARE @HL_HoldRaw   NVARCHAR(16) = LOWER(LTRIM(RTRIM(JSON_VALUE(@Json, '$.Payload.Hold'))));
            DECLARE @HL_LockedRaw NVARCHAR(16) = LOWER(LTRIM(RTRIM(JSON_VALUE(@Json, '$.Payload.Locked'))));
            DECLARE @HL_Hold      BIT = CASE WHEN @HL_HoldRaw IN (N'true', N'1') THEN 1 WHEN @HL_HoldRaw IN (N'false', N'0') THEN 0 ELSE NULL END;
            DECLARE @HL_Locked    BIT = CASE WHEN @HL_LockedRaw IN (N'true', N'1') THEN 1 WHEN @HL_LockedRaw IN (N'false', N'0') THEN 0 ELSE NULL END;

            DECLARE @HL_CurrentStatus NVARCHAR(20) = NULL;
            SELECT @HL_CurrentStatus = Status
            FROM [AP].[SetlistItems]
            WHERE Id = @HL_ItemId AND SessionId = @SessionId;

            IF @HL_CurrentStatus IS NULL
            BEGIN
                ROLLBACK TRANSACTION;
                SELECT CAST(-404 AS INT) AS ReturnValue, N'A megadott setlist elem nem található.' AS ReturnDescription, CAST(NULL AS NVARCHAR(MAX)) AS ResultJson;
                RETURN;
            END

            IF @HL_Hold IS NOT NULL AND @HL_CurrentStatus NOT IN (N'Queued', N'Held')
            BEGIN
                ROLLBACK TRANSACTION;
                SELECT CAST(-1 AS INT) AS ReturnValue, N'Csak várakozó (Queued) vagy félretett (Held) szám állítható Held állapotba.' AS ReturnDescription, CAST(NULL AS NVARCHAR(MAX)) AS ResultJson;
                RETURN;
            END

            UPDATE [AP].[SetlistItems]
            SET Status    = CASE
                                WHEN @HL_Hold = 1 THEN N'Held'
                                WHEN @HL_Hold = 0 THEN N'Queued'
                                ELSE Status
                            END,
                Locked    = COALESCE(@HL_Locked, Locked),
                UpdatedAt = @Now
            WHERE Id = @HL_ItemId AND SessionId = @SessionId;

            SET @ChangedSetlistItemId = @HL_ItemId;
            UPDATE [AP].[AfterpartySessions] SET StateVersion = StateVersion + 1, UpdatedAt = @Now WHERE Id = @SessionId;
            SELECT @StateVersion = StateVersion FROM [AP].[AfterpartySessions] WHERE Id = @SessionId;

            SET @EmitSetlist = 1;
            SET @ReturnDesc = N'Setlist elem állapota frissítve.';
            SET @ResultJson = (
                SELECT Id AS SetlistItemId, Status, Locked, @StateVersion AS StateVersion
                FROM [AP].[SetlistItems] WHERE Id = @HL_ItemId
                FOR JSON PATH, WITHOUT_ARRAY_WRAPPER
            );
        END

        -- =====================================================================
        -- 11. Ap.DeleteSetlistItem
        -- =====================================================================
        ELSE IF @Action = N'Ap.DeleteSetlistItem'
        BEGIN
            IF @SessionId IS NULL OR @SessionStatus = N'Ended'
            BEGIN
                ROLLBACK TRANSACTION;
                SELECT CAST(-1 AS INT) AS ReturnValue, N'Nincs nyitott afterparty szesszió.' AS ReturnDescription, CAST(NULL AS NVARCHAR(MAX)) AS ResultJson;
                RETURN;
            END

            DECLARE @DL_ItemId BIGINT = TRY_CONVERT(BIGINT, JSON_VALUE(@Json, '$.Payload.SetlistItemId'));
            DECLARE @DL_Status NVARCHAR(20) = NULL;
            DECLARE @DL_Locked BIT = 0;

            SELECT @DL_Status = Status, @DL_Locked = Locked
            FROM [AP].[SetlistItems]
            WHERE Id = @DL_ItemId AND SessionId = @SessionId;

            IF @DL_Status IS NULL
            BEGIN
                ROLLBACK TRANSACTION;
                SELECT CAST(-404 AS INT) AS ReturnValue, N'A törlendő setlist elem nem található.' AS ReturnDescription, CAST(NULL AS NVARCHAR(MAX)) AS ResultJson;
                RETURN;
            END

            IF @DL_Locked = 1 OR @DL_Status = N'Playing'
            BEGIN
                ROLLBACK TRANSACTION;
                SELECT CAST(-1 AS INT) AS ReturnValue, N'Zárolt vagy épp játszott szám nem törölhető.' AS ReturnDescription, CAST(NULL AS NVARCHAR(MAX)) AS ResultJson;
                RETURN;
            END

            UPDATE [AP].[Wishes]
            SET ResolvedSetlistItemId = NULL,
                UpdatedAt = @Now
            WHERE ResolvedSetlistItemId = @DL_ItemId;

            DELETE FROM [AP].[SetlistItems]
            WHERE Id = @DL_ItemId AND SessionId = @SessionId;

            SET @ChangedSetlistItemId = @DL_ItemId;
            UPDATE [AP].[AfterpartySessions] SET StateVersion = StateVersion + 1, UpdatedAt = @Now WHERE Id = @SessionId;
            SELECT @StateVersion = StateVersion FROM [AP].[AfterpartySessions] WHERE Id = @SessionId;

            SET @EmitSetlist = 1;
            SET @ReturnDesc = N'Szám törölve a setlistből.';
            SET @ResultJson = (SELECT @SessionId AS SessionId, @StateVersion AS StateVersion, @DL_ItemId AS DeletedSetlistItemId FOR JSON PATH, WITHOUT_ARRAY_WRAPPER);
        END

        -- =====================================================================
        -- 12. Ap.AcceptWish
        -- =====================================================================
        ELSE IF @Action = N'Ap.AcceptWish'
        BEGIN
            IF @SessionId IS NULL OR @SessionStatus = N'Ended'
            BEGIN
                ROLLBACK TRANSACTION;
                SELECT CAST(-1 AS INT) AS ReturnValue, N'Nincs nyitott afterparty szesszió.' AS ReturnDescription, CAST(NULL AS NVARCHAR(MAX)) AS ResultJson;
                RETURN;
            END

            DECLARE @AW_WishId      BIGINT = TRY_CONVERT(BIGINT, JSON_VALUE(@Json, '$.Payload.WishId'));
            DECLARE @AW_SortOrder   INT = TRY_CONVERT(INT, JSON_VALUE(@Json, '$.Payload.SortOrder'));
            DECLARE @AW_TrackIdIn   BIGINT = TRY_CONVERT(BIGINT, JSON_VALUE(@Json, '$.Payload.TrackId'));
            DECLARE @AW_TitleIn     NVARCHAR(250) = NULLIF(LTRIM(RTRIM(JSON_VALUE(@Json, '$.Payload.Title'))), N'');
            DECLARE @AW_ArtistIn    NVARCHAR(250) = NULLIF(LTRIM(RTRIM(JSON_VALUE(@Json, '$.Payload.Artist'))), N'');
            DECLARE @AW_LocalPathIn NVARCHAR(500) = NULLIF(LTRIM(RTRIM(JSON_VALUE(@Json, '$.Payload.LocalFilePath'))), N'');
            DECLARE @AW_LockedRaw   NVARCHAR(16) = LOWER(LTRIM(RTRIM(JSON_VALUE(@Json, '$.Payload.Locked'))));
            DECLARE @AW_Locked      BIT = CASE WHEN @AW_LockedRaw IN (N'true', N'1') THEN 1 ELSE 0 END;

            DECLARE @AW_Status         NVARCHAR(20) = NULL;
            DECLARE @AW_TrackId        BIGINT = NULL;
            DECLARE @AW_CatalogTrackId BIGINT = NULL;
            DECLARE @AW_WishArtist     NVARCHAR(250) = NULL;
            DECLARE @AW_WishTitle      NVARCHAR(250) = NULL;
            DECLARE @AW_RawQuery       NVARCHAR(500) = NULL;
            DECLARE @AW_SourceType     NVARCHAR(20) = NULL;
            DECLARE @AW_SpotifyId      NVARCHAR(64) = NULL;
            DECLARE @AW_YouTubeId      NVARCHAR(32) = NULL;

            SELECT
                @AW_Status         = w.Status,
                @AW_TrackId        = w.TrackId,
                @AW_CatalogTrackId = w.CatalogTrackId,
                @AW_WishArtist     = NULLIF(LTRIM(RTRIM(w.Artist)), N''),
                @AW_WishTitle      = NULLIF(LTRIM(RTRIM(w.Title)), N''),
                @AW_RawQuery       = w.RawQuery,
                @AW_SourceType     = w.SourceType,
                @AW_SpotifyId      = w.SpotifyTrackId,
                @AW_YouTubeId      = w.YouTubeVideoId
            FROM [AP].[Wishes] w WITH (UPDLOCK, HOLDLOCK)
            WHERE w.Id = @AW_WishId AND w.SessionId = @SessionId;

            IF @AW_Status IS NULL
            BEGIN
                ROLLBACK TRANSACTION;
                SELECT CAST(-404 AS INT) AS ReturnValue, N'A kívánság nem található.' AS ReturnDescription, CAST(NULL AS NVARCHAR(MAX)) AS ResultJson;
                RETURN;
            END

            IF @AW_Status <> N'Pending'
            BEGIN
                ROLLBACK TRANSACTION;
                SELECT CAST(-1 AS INT) AS ReturnValue, N'Csak függőben lévő (Pending) kívánság fogadható el.' AS ReturnDescription, CAST(NULL AS NVARCHAR(MAX)) AS ResultJson;
                RETURN;
            END

            IF @AW_LocalPathIn IS NOT NULL
            BEGIN
                DECLARE @AW_Lower NVARCHAR(500) = LOWER(@AW_LocalPathIn);
                DECLARE @AW_SlashIdx INT = CASE WHEN LEFT(@AW_Lower, 8) = N'https://' THEN CHARINDEX(N'/', @AW_Lower, 9) ELSE 0 END;
                DECLARE @AW_Host NVARCHAR(255) = CASE WHEN @AW_SlashIdx > 9 THEN SUBSTRING(@AW_Lower, 9, @AW_SlashIdx - 9) ELSE N'' END;
                DECLARE @AW_Path NVARCHAR(500) = CASE WHEN @AW_SlashIdx > 9 THEN SUBSTRING(@AW_Lower, @AW_SlashIdx, LEN(@AW_Lower)) ELSE N'' END;

                DECLARE @AW_UrlValid BIT = CASE
                    WHEN CHARINDEX(N'?', @AW_Lower) > 0
                      OR CHARINDEX(N'#', @AW_Lower) > 0
                      OR CHARINDEX(N'..', @AW_Lower) > 0
                      OR CHARINDEX(N'\', @AW_Lower) > 0
                      OR CHARINDEX(N' ', @AW_Lower) > 0
                      OR CHARINDEX(CHAR(9), @AW_Lower) > 0
                      OR CHARINDEX(CHAR(10), @AW_Lower) > 0
                      OR CHARINDEX(CHAR(13), @AW_Lower) > 0
                    THEN 0
                    WHEN @ExpectedLocalPrefix IS NOT NULL
                         AND LEFT(@AW_Lower, LEN(@ExpectedLocalPrefix)) = @ExpectedLocalPrefix
                         AND LEN(@AW_Lower) > LEN(@ExpectedLocalPrefix)
                         AND CHARINDEX(N'/', SUBSTRING(@AW_Lower, LEN(@ExpectedLocalPrefix) + 1, LEN(@AW_Lower))) = 0
                    THEN 1
                    WHEN @ExpectedCatalogPrefix IS NOT NULL
                         AND LEFT(@AW_Lower, LEN(@ExpectedCatalogPrefix)) = @ExpectedCatalogPrefix
                         AND LEN(@AW_Lower) > LEN(@ExpectedCatalogPrefix)
                         AND CHARINDEX(N'/', SUBSTRING(@AW_Lower, LEN(@ExpectedCatalogPrefix) + 1, LEN(@AW_Lower))) = 0
                    THEN 1
                    WHEN @ExpectedLocalPrefix IS NULL
                         AND LEN(@AW_Host) > 22
                         AND RIGHT(@AW_Host, 22) = N'.blob.core.windows.net'
                         AND CHARINDEX(N'@', @AW_Host) = 0
                         AND (
                             (
                                 LEFT(@AW_Path, LEN(@EventPathSegment)) = @EventPathSegment
                                 AND LEN(@AW_Path) > LEN(@EventPathSegment)
                                 AND CHARINDEX(N'/', SUBSTRING(@AW_Path, LEN(@EventPathSegment) + 1, LEN(@AW_Path))) = 0
                             )
                             OR (
                                 LEFT(@AW_Path, LEN(@CatalogPathSegment)) = @CatalogPathSegment
                                 AND LEN(@AW_Path) > LEN(@CatalogPathSegment)
                                 AND CHARINDEX(N'/', SUBSTRING(@AW_Path, LEN(@CatalogPathSegment) + 1, LEN(@AW_Path))) = 0
                             )
                         )
                    THEN 1
                    ELSE 0
                END;

                IF @AW_UrlValid = 0
                BEGIN
                    ROLLBACK TRANSACTION;
                    SELECT CAST(-1 AS INT) AS ReturnValue, N'Csak feltöltött EventJoy hangfájl engedélyezett' AS ReturnDescription, CAST(NULL AS NVARCHAR(MAX)) AS ResultJson;
                    RETURN;
                END
            END

            -- Resolve TrackId
            IF @AW_TrackIdIn IS NOT NULL AND @AW_TrackIdIn > 0
            BEGIN
                IF NOT EXISTS (SELECT 1 FROM [AP].[Tracks] WHERE Id = @AW_TrackIdIn AND ActiveFlg = 1 AND (EventId = @EventID OR EventId IS NULL))
                BEGIN
                    ROLLBACK TRANSACTION;
                    SELECT CAST(-404 AS INT) AS ReturnValue, N'A megadott TrackId nem található a katalógusban.' AS ReturnDescription, CAST(NULL AS NVARCHAR(MAX)) AS ResultJson;
                    RETURN;
                END
                SET @AW_TrackId = @AW_TrackIdIn;
            END

            IF @AW_TrackId IS NULL AND @AW_SpotifyId IS NOT NULL
            BEGIN
                SELECT TOP 1 @AW_TrackId = Id
                FROM [AP].[Tracks]
                WHERE ActiveFlg = 1 AND SpotifyTrackId = @AW_SpotifyId AND (EventId = @EventID OR EventId IS NULL)
                ORDER BY CASE WHEN EventId = @EventID THEN 0 ELSE 1 END, Id ASC;
            END

            IF @AW_TrackId IS NULL AND @AW_YouTubeId IS NOT NULL
            BEGIN
                SELECT TOP 1 @AW_TrackId = Id
                FROM [AP].[Tracks]
                WHERE ActiveFlg = 1 AND YouTubeVideoId = @AW_YouTubeId AND (EventId = @EventID OR EventId IS NULL)
                ORDER BY CASE WHEN EventId = @EventID THEN 0 ELSE 1 END, Id ASC;
            END

            IF @AW_TrackId IS NULL
            BEGIN
                DECLARE @AW_CatArtist    NVARCHAR(250) = NULL;
                DECLARE @AW_CatTitle     NVARCHAR(250) = NULL;
                DECLARE @AW_CatGenre     NVARCHAR(100) = NULL;
                DECLARE @AW_CatEra       NVARCHAR(50) = NULL;
                DECLARE @AW_CatMediaBlob NVARCHAR(512) = NULL;
                DECLARE @AW_CatYt        NVARCHAR(32) = NULL;

                IF @AW_CatalogTrackId IS NOT NULL
                BEGIN
                    SELECT TOP 1
                        @AW_CatArtist    = ct.Artist,
                        @AW_CatTitle     = ct.Title,
                        @AW_CatGenre     = LEFT(COALESCE(g.LabelHu, ct.GenreCode), 100),
                        @AW_CatEra       = LEFT(COALESCE(e.LabelHu, ct.EraCode), 50),
                        @AW_CatMediaBlob = NULLIF(LTRIM(RTRIM(ct.MediaBlobUrl)), N''),
                        @AW_CatYt        = NULLIF(LTRIM(RTRIM(ct.YouTubeVideoId)), N'')
                    FROM [AP].[CatalogTracks] ct
                    LEFT JOIN [AP].[CatalogEras] e ON e.Code = ct.EraCode
                    LEFT JOIN [AP].[CatalogGenres] g ON g.Code = ct.GenreCode
                    WHERE ct.Id = @AW_CatalogTrackId
                      AND ct.ActiveFlg = 1;
                END

                -- Auto-create track from wish query / catalog / DJ overrides
                DECLARE @DerivedArtist NVARCHAR(250) = N'';
                DECLARE @DerivedTitle  NVARCHAR(250) = LEFT(@AW_RawQuery, 250);
                DECLARE @SepPos INT = CHARINDEX(N' - ', @AW_RawQuery);
                IF @SepPos = 0 SET @SepPos = CHARINDEX(N' – ', @AW_RawQuery);
                IF @SepPos = 0 SET @SepPos = CHARINDEX(N' — ', @AW_RawQuery);

                IF @AW_TitleIn IS NULL AND @AW_ArtistIn IS NULL AND @AW_WishTitle IS NULL AND @AW_CatTitle IS NULL AND @SepPos > 1 AND @AW_SourceType = N'Text'
                BEGIN
                    SET @DerivedArtist = LTRIM(RTRIM(LEFT(@AW_RawQuery, @SepPos - 1)));
                    SET @DerivedTitle  = LTRIM(RTRIM(SUBSTRING(@AW_RawQuery, @SepPos + 3, 250)));
                    IF @DerivedTitle = N'' SET @DerivedTitle = LEFT(@AW_RawQuery, 250);
                END

                DECLARE @AW_EffectiveLocalPath NVARCHAR(500) = COALESCE(@AW_LocalPathIn, LEFT(@AW_CatMediaBlob, 500));
                DECLARE @AW_EffectiveYt NVARCHAR(32) = COALESCE(@AW_YouTubeId, @AW_CatYt);
                DECLARE @AW_EffectiveSource NVARCHAR(20) = CASE
                    WHEN @AW_EffectiveLocalPath IS NOT NULL THEN N'Local'
                    WHEN @AW_SpotifyId IS NOT NULL THEN N'Spotify'
                    WHEN @AW_EffectiveYt IS NOT NULL THEN N'YouTube'
                    ELSE @AW_SourceType
                END;

                INSERT INTO [AP].[Tracks] (
                    EventId, Title, Artist, Genre, Era, SourceType, LocalFilePath, SpotifyTrackId, YouTubeVideoId, CatalogTrackId, ActiveFlg, CreatedAt
                )
                VALUES (
                    @EventID,
                    COALESCE(@AW_TitleIn, @AW_CatTitle, @AW_WishTitle, @DerivedTitle),
                    COALESCE(@AW_ArtistIn, @AW_CatArtist, @AW_WishArtist, @DerivedArtist),
                    @AW_CatGenre,
                    @AW_CatEra,
                    @AW_EffectiveSource,
                    @AW_EffectiveLocalPath,
                    @AW_SpotifyId,
                    @AW_EffectiveYt,
                    @AW_CatalogTrackId,
                    1,
                    @Now
                );
                SET @AW_TrackId = SCOPE_IDENTITY();
            END

            IF @AW_SortOrder IS NULL OR @AW_SortOrder <= 0
            BEGIN
                SELECT @AW_SortOrder = ISNULL(MAX(SortOrder), 0) + 1
                FROM [AP].[SetlistItems]
                WHERE SessionId = @SessionId;
            END
            ELSE
            BEGIN
                UPDATE [AP].[SetlistItems]
                SET SortOrder = SortOrder + 1,
                    UpdatedAt = @Now
                WHERE SessionId = @SessionId
                  AND SortOrder >= @AW_SortOrder;
            END

            INSERT INTO [AP].[SetlistItems] (
                SessionId, TrackId, SortOrder, Status, LikeCount, DislikeCount, Locked, AcceptedFromWishId, CreatedAt, UpdatedAt
            )
            VALUES (
                @SessionId, @AW_TrackId, @AW_SortOrder, N'Queued', 0, 0, @AW_Locked, @AW_WishId, @Now, @Now
            );
            SET @ChangedSetlistItemId = SCOPE_IDENTITY();

            UPDATE [AP].[Wishes]
            SET TrackId               = @AW_TrackId,
                Status                = N'Accepted',
                ResolvedSetlistItemId = @ChangedSetlistItemId,
                UpdatedAt             = @Now
            WHERE Id = @AW_WishId;

            SET @ChangedWishId = @AW_WishId;
            SET @WishChangeType = N'Accepted';
            UPDATE [AP].[AfterpartySessions] SET StateVersion = StateVersion + 1, UpdatedAt = @Now WHERE Id = @SessionId;
            SELECT @StateVersion = StateVersion FROM [AP].[AfterpartySessions] WHERE Id = @SessionId;

            SET @EmitWish = 1;
            SET @EmitSetlist = 1;
            SET @ReturnDesc = N'Kívánság elfogadva és hozzáadva a setlisthez.';
            SET @ResultJson = (
                SELECT @SessionId AS SessionId, @StateVersion AS StateVersion, @AW_WishId AS WishId,
                       @ChangedSetlistItemId AS SetlistItemId, @AW_TrackId AS TrackId, @AW_SortOrder AS SortOrder
                FOR JSON PATH, WITHOUT_ARRAY_WRAPPER
            );
        END

        -- =====================================================================
        -- 13. Ap.RejectWish
        -- =====================================================================
        ELSE IF @Action = N'Ap.RejectWish'
        BEGIN
            IF @SessionId IS NULL OR @SessionStatus = N'Ended'
            BEGIN
                ROLLBACK TRANSACTION;
                SELECT CAST(-1 AS INT) AS ReturnValue, N'Nincs nyitott afterparty szesszió.' AS ReturnDescription, CAST(NULL AS NVARCHAR(MAX)) AS ResultJson;
                RETURN;
            END

            DECLARE @RW_WishId BIGINT = TRY_CONVERT(BIGINT, JSON_VALUE(@Json, '$.Payload.WishId'));
            DECLARE @RW_Status NVARCHAR(20) = NULL;

            SELECT @RW_Status = Status
            FROM [AP].[Wishes] WITH (UPDLOCK, HOLDLOCK)
            WHERE Id = @RW_WishId AND SessionId = @SessionId;

            IF @RW_Status IS NULL
            BEGIN
                ROLLBACK TRANSACTION;
                SELECT CAST(-404 AS INT) AS ReturnValue, N'A kívánság nem található.' AS ReturnDescription, CAST(NULL AS NVARCHAR(MAX)) AS ResultJson;
                RETURN;
            END

            IF @RW_Status <> N'Pending'
            BEGIN
                ROLLBACK TRANSACTION;
                SELECT CAST(-1 AS INT) AS ReturnValue, N'Csak függőben lévő (Pending) kívánság utasítható el.' AS ReturnDescription, CAST(NULL AS NVARCHAR(MAX)) AS ResultJson;
                RETURN;
            END

            UPDATE [AP].[Wishes]
            SET Status    = N'Rejected',
                UpdatedAt = @Now
            WHERE Id = @RW_WishId;

            SET @ChangedWishId = @RW_WishId;
            SET @WishChangeType = N'Rejected';
            UPDATE [AP].[AfterpartySessions] SET StateVersion = StateVersion + 1, UpdatedAt = @Now WHERE Id = @SessionId;
            SELECT @StateVersion = StateVersion FROM [AP].[AfterpartySessions] WHERE Id = @SessionId;

            SET @EmitWish = 1;
            SET @ReturnDesc = N'Kívánság elutasítva.';
            SET @ResultJson = (SELECT @SessionId AS SessionId, @StateVersion AS StateVersion, @RW_WishId AS WishId, N'Rejected' AS Status FOR JSON PATH, WITHOUT_ARRAY_WRAPPER);
        END

        -- =====================================================================
        -- 14. Ap.SetReaction (Audience)
        -- =====================================================================
        ELSE IF @Action = N'Ap.SetReaction'
        BEGIN
            IF @SessionId IS NULL
            BEGIN
                ROLLBACK TRANSACTION;
                SELECT CAST(-404 AS INT) AS ReturnValue, N'Még nincs aktív afterparty szesszió.' AS ReturnDescription, CAST(NULL AS NVARCHAR(MAX)) AS ResultJson;
                RETURN;
            END

            IF @SessionStatus <> N'Active'
            BEGIN
                ROLLBACK TRANSACTION;
                SELECT CAST(-1 AS INT) AS ReturnValue,
                       CASE @SessionStatus
                           WHEN N'Paused' THEN N'Az afterparty jelenleg szünetel.'
                           WHEN N'Ended'  THEN N'Az afterparty már véget ért.'
                           ELSE N'Az afterparty még nem indult el.'
                       END AS ReturnDescription,
                       CAST(NULL AS NVARCHAR(MAX)) AS ResultJson;
                RETURN;
            END

            IF @AllowReactions = 0
            BEGIN
                ROLLBACK TRANSACTION;
                SELECT CAST(-1 AS INT) AS ReturnValue, N'A reakciók jelenleg ki vannak kapcsolva.' AS ReturnDescription, CAST(NULL AS NVARCHAR(MAX)) AS ResultJson;
                RETURN;
            END

            DECLARE @SR_ItemId   BIGINT = TRY_CONVERT(BIGINT, JSON_VALUE(@Json, '$.Payload.SetlistItemId'));
            DECLARE @SR_ValueRaw NVARCHAR(20) = NULLIF(LTRIM(RTRIM(JSON_VALUE(@Json, '$.Payload.Value'))), N'');
            DECLARE @SR_Value    NVARCHAR(16) = CASE
                WHEN @SR_ValueRaw IS NULL OR LOWER(@SR_ValueRaw) = N'clear' OR LOWER(@SR_ValueRaw) = N'none' THEN NULL
                WHEN LOWER(@SR_ValueRaw) = N'like' THEN N'Like'
                WHEN LOWER(@SR_ValueRaw) = N'dislike' THEN N'Dislike'
                ELSE N'__INVALID__'
            END;

            IF @SR_Value = N'__INVALID__'
            BEGIN
                ROLLBACK TRANSACTION;
                SELECT CAST(-1 AS INT) AS ReturnValue, N'Érvénytelen reakció érték (Like, Dislike vagy null/Clear).' AS ReturnDescription, CAST(NULL AS NVARCHAR(MAX)) AS ResultJson;
                RETURN;
            END

            -- Lock target SetlistItem row to serialize count updates
            IF NOT EXISTS (SELECT 1 FROM [AP].[SetlistItems] WITH (UPDLOCK, HOLDLOCK) WHERE Id = @SR_ItemId AND SessionId = @SessionId)
            BEGIN
                ROLLBACK TRANSACTION;
                SELECT CAST(-404 AS INT) AS ReturnValue, N'A megadott setlist elem nem található.' AS ReturnDescription, CAST(NULL AS NVARCHAR(MAX)) AS ResultJson;
                RETURN;
            END

            DECLARE @ExistingReactionId BIGINT = NULL;
            SELECT TOP 1 @ExistingReactionId = r.Id
            FROM [AP].[TrackReactions] r WITH (UPDLOCK, HOLDLOCK)
            WHERE r.SetlistItemId = @SR_ItemId
              AND (
                  (@UserID IS NOT NULL AND r.UserId = @UserID)
                  OR (@DeviceKey IS NOT NULL AND r.DeviceKey = @DeviceKey)
              );

            IF @SR_Value IS NULL
            BEGIN
                IF @ExistingReactionId IS NOT NULL
                BEGIN
                    DELETE FROM [AP].[TrackReactions] WHERE Id = @ExistingReactionId;
                END
            END
            ELSE IF @ExistingReactionId IS NOT NULL
            BEGIN
                UPDATE [AP].[TrackReactions]
                SET Value     = @SR_Value,
                    UserId    = COALESCE(UserId, @UserID),
                    DeviceKey = COALESCE(DeviceKey, @DeviceKey),
                    UpdatedAt = @Now
                WHERE Id = @ExistingReactionId;
            END
            ELSE
            BEGIN
                INSERT INTO [AP].[TrackReactions] (SetlistItemId, UserId, DeviceKey, Value, CreatedAt, UpdatedAt)
                VALUES (@SR_ItemId, @UserID, @DeviceKey, @SR_Value, @Now, @Now);
            END

            -- Recompute exact counts under row lock
            SELECT
                @ReactionLikeCount    = ISNULL(SUM(CASE WHEN Value = N'Like' THEN 1 ELSE 0 END), 0),
                @ReactionDislikeCount = ISNULL(SUM(CASE WHEN Value = N'Dislike' THEN 1 ELSE 0 END), 0)
            FROM [AP].[TrackReactions]
            WHERE SetlistItemId = @SR_ItemId;

            UPDATE [AP].[SetlistItems]
            SET LikeCount    = @ReactionLikeCount,
                DislikeCount = @ReactionDislikeCount,
                UpdatedAt    = @Now
            WHERE Id = @SR_ItemId;

            SET @ChangedSetlistItemId = @SR_ItemId;
            UPDATE [AP].[AfterpartySessions] SET StateVersion = StateVersion + 1, UpdatedAt = @Now WHERE Id = @SessionId;
            SELECT @StateVersion = StateVersion FROM [AP].[AfterpartySessions] WHERE Id = @SessionId;

            SET @EmitReaction = 1;
            SET @ReturnDesc = CASE WHEN @SR_Value IS NULL THEN N'Reakció törölve.' ELSE N'Reakció mentve.' END;
            SET @ResultJson = (
                SELECT
                    @SessionId AS SessionId,
                    @StateVersion AS StateVersion,
                    @SR_ItemId AS SetlistItemId,
                    @SR_Value AS MyReaction,
                    @ReactionLikeCount AS LikeCount,
                    @ReactionDislikeCount AS DislikeCount
                FOR JSON PATH, WITHOUT_ARRAY_WRAPPER, INCLUDE_NULL_VALUES
            );
        END

        -- =====================================================================
        -- 15. Ap.SubmitWish (Audience)
        -- =====================================================================
        ELSE IF @Action = N'Ap.SubmitWish'
        BEGIN
            IF @SessionId IS NULL
            BEGIN
                ROLLBACK TRANSACTION;
                SELECT CAST(-404 AS INT) AS ReturnValue, N'Még nincs aktív afterparty szesszió.' AS ReturnDescription, CAST(NULL AS NVARCHAR(MAX)) AS ResultJson;
                RETURN;
            END

            IF @SessionStatus <> N'Active'
            BEGIN
                ROLLBACK TRANSACTION;
                SELECT CAST(-1 AS INT) AS ReturnValue,
                       CASE @SessionStatus
                           WHEN N'Paused' THEN N'Az afterparty jelenleg szünetel.'
                           WHEN N'Ended'  THEN N'Az afterparty már véget ért.'
                           ELSE N'Az afterparty még nem indult el.'
                       END AS ReturnDescription,
                       CAST(NULL AS NVARCHAR(MAX)) AS ResultJson;
                RETURN;
            END

            IF @AllowWishes = 0
            BEGIN
                ROLLBACK TRANSACTION;
                SELECT CAST(-1 AS INT) AS ReturnValue, N'A számkérés jelenleg ki van kapcsolva.' AS ReturnDescription, CAST(NULL AS NVARCHAR(MAX)) AS ResultJson;
                RETURN;
            END

            DECLARE @SW_RawQuery       NVARCHAR(500) = NULLIF(LTRIM(RTRIM(COALESCE(
                JSON_VALUE(@Json, '$.Payload.Query'),
                JSON_VALUE(@Json, '$.Payload.RawQuery'),
                JSON_VALUE(@Json, '$.Payload.Url')
            ))), N'');
            DECLARE @SW_TrackIdIn      BIGINT = TRY_CONVERT(BIGINT, JSON_VALUE(@Json, '$.Payload.TrackId'));
            DECLARE @SW_CatalogIdIn    BIGINT = TRY_CONVERT(BIGINT, JSON_VALUE(@Json, '$.Payload.CatalogTrackId'));
            DECLARE @SW_ArtistIn       NVARCHAR(250) = NULLIF(LTRIM(RTRIM(JSON_VALUE(@Json, '$.Payload.Artist'))), N'');
            DECLARE @SW_TitleIn        NVARCHAR(250) = NULLIF(LTRIM(RTRIM(JSON_VALUE(@Json, '$.Payload.Title'))), N'');
            DECLARE @SW_PayloadYt      NVARCHAR(32)  = NULLIF(LTRIM(RTRIM(LEFT(COALESCE(
                JSON_VALUE(@Json, '$.Payload.YouTubeVideoId'),
                JSON_VALUE(@Json, '$.Payload.VideoId')
            ), 32))), N'');
            DECLARE @SW_PayloadSp      NVARCHAR(64)  = NULLIF(LTRIM(RTRIM(LEFT(JSON_VALUE(@Json, '$.Payload.SpotifyTrackId'), 64))), N'');

            DECLARE @SW_SourceType     NVARCHAR(20) = COALESCE(@ParsedSourceType, N'Text');
            DECLARE @SW_SpotifyId      NVARCHAR(64) = COALESCE(@ParsedSpotifyTrackId, @SW_PayloadSp);
            DECLARE @SW_YouTubeId      NVARCHAR(32) = COALESCE(@ParsedYouTubeVideoId, @SW_PayloadYt);
            DECLARE @SW_TrackId        BIGINT = NULL;
            DECLARE @SW_CatalogTrackId BIGINT = NULL;
            DECLARE @SW_Artist         NVARCHAR(250) = @SW_ArtistIn;
            DECLARE @SW_Title          NVARCHAR(250) = @SW_TitleIn;

            IF @SW_SpotifyId IS NOT NULL AND @SW_SourceType = N'Text'
                SET @SW_SourceType = N'Spotify';
            ELSE IF @SW_YouTubeId IS NOT NULL AND @SW_SourceType = N'Text'
                SET @SW_SourceType = N'YouTube';

            -- Resolve explicit TrackId if provided
            IF @SW_TrackIdIn IS NOT NULL AND @SW_TrackIdIn > 0
            BEGIN
                DECLARE @T_Title NVARCHAR(250) = NULL;
                DECLARE @T_Artist NVARCHAR(250) = NULL;
                DECLARE @T_Source NVARCHAR(20) = NULL;
                DECLARE @T_Sp NVARCHAR(64) = NULL;
                DECLARE @T_Yt NVARCHAR(32) = NULL;
                DECLARE @T_CatId BIGINT = NULL;

                SELECT TOP 1
                    @SW_TrackId = t.Id,
                    @T_Title    = NULLIF(LTRIM(RTRIM(t.Title)), N''),
                    @T_Artist   = NULLIF(LTRIM(RTRIM(t.Artist)), N''),
                    @T_Source   = t.SourceType,
                    @T_Sp       = NULLIF(LTRIM(RTRIM(t.SpotifyTrackId)), N''),
                    @T_Yt       = NULLIF(LTRIM(RTRIM(t.YouTubeVideoId)), N''),
                    @T_CatId    = t.CatalogTrackId
                FROM [AP].[Tracks] t
                WHERE t.Id = @SW_TrackIdIn
                  AND t.ActiveFlg = 1
                  AND (t.EventId = @EventID OR t.EventId IS NULL);

                IF @SW_TrackId IS NULL
                BEGIN
                    ROLLBACK TRANSACTION;
                    SELECT CAST(-404 AS INT) AS ReturnValue, N'A kiválasztott zeneszám nem található.' AS ReturnDescription, CAST(NULL AS NVARCHAR(MAX)) AS ResultJson;
                    RETURN;
                END

                SET @SW_Artist         = COALESCE(@SW_Artist, @T_Artist);
                SET @SW_Title          = COALESCE(@SW_Title, @T_Title);
                SET @SW_SourceType     = COALESCE(@T_Source, @SW_SourceType);
                SET @SW_SpotifyId      = COALESCE(@SW_SpotifyId, @T_Sp);
                SET @SW_YouTubeId      = COALESCE(@SW_YouTubeId, @T_Yt);
                SET @SW_CatalogTrackId = COALESCE(@SW_CatalogIdIn, @T_CatId);
            END

            -- Resolve explicit CatalogTrackId if provided
            IF @SW_CatalogIdIn IS NOT NULL AND @SW_CatalogIdIn > 0
            BEGIN
                DECLARE @C_Artist NVARCHAR(250) = NULL;
                DECLARE @C_Title  NVARCHAR(250) = NULL;
                DECLARE @C_Yt     NVARCHAR(32) = NULL;

                SELECT TOP 1
                    @SW_CatalogTrackId = ct.Id,
                    @C_Artist          = NULLIF(LTRIM(RTRIM(ct.Artist)), N''),
                    @C_Title           = NULLIF(LTRIM(RTRIM(ct.Title)), N''),
                    @C_Yt              = NULLIF(LTRIM(RTRIM(ct.YouTubeVideoId)), N'')
                FROM [AP].[CatalogTracks] ct
                WHERE ct.Id = @SW_CatalogIdIn
                  AND ct.ActiveFlg = 1;

                IF @SW_CatalogTrackId IS NULL
                BEGIN
                    ROLLBACK TRANSACTION;
                    SELECT CAST(-404 AS INT) AS ReturnValue, N'A kiválasztott katalógusszám nem található.' AS ReturnDescription, CAST(NULL AS NVARCHAR(MAX)) AS ResultJson;
                    RETURN;
                END

                SET @SW_Artist    = COALESCE(@SW_Artist, @C_Artist);
                SET @SW_Title     = COALESCE(@SW_Title, @C_Title);
                SET @SW_YouTubeId = COALESCE(@SW_YouTubeId, @C_Yt);
            END

            -- Build RawQuery fallback from Artist / Title / YouTubeVideoId / SpotifyTrackId
            IF @SW_RawQuery IS NULL
            BEGIN
                IF @SW_Artist IS NOT NULL AND @SW_Title IS NOT NULL
                    SET @SW_RawQuery = LEFT(@SW_Artist + N' - ' + @SW_Title, 500);
                ELSE IF @SW_Title IS NOT NULL
                    SET @SW_RawQuery = LEFT(@SW_Title, 500);
                ELSE IF @SW_YouTubeId IS NOT NULL
                    SET @SW_RawQuery = N'https://www.youtube.com/watch?v=' + @SW_YouTubeId;
                ELSE IF @SW_SpotifyId IS NOT NULL
                    SET @SW_RawQuery = N'https://open.spotify.com/track/' + @SW_SpotifyId;
            END

            IF @SW_RawQuery IS NULL OR LEN(@SW_RawQuery) < 2
            BEGIN
                ROLLBACK TRANSACTION;
                SELECT CAST(-1 AS INT) AS ReturnValue, N'Adj meg egy számcímet ("Előadó - Cím") vagy Spotify/YouTube linket!' AS ReturnDescription, CAST(NULL AS NVARCHAR(MAX)) AS ResultJson;
                RETURN;
            END

            -- Parse Artist & Title from RawQuery when not explicitly provided (and not a raw URL)
            IF @SW_Title IS NULL AND LEFT(LOWER(@SW_RawQuery), 4) <> N'http' AND LEFT(LOWER(@SW_RawQuery), 8) <> N'spotify:'
            BEGIN
                DECLARE @SW_DashPos INT = CHARINDEX(N' - ', @SW_RawQuery);
                IF @SW_DashPos = 0 SET @SW_DashPos = CHARINDEX(N' – ', @SW_RawQuery);
                IF @SW_DashPos = 0 SET @SW_DashPos = CHARINDEX(N' — ', @SW_RawQuery);

                IF @SW_DashPos > 1
                BEGIN
                    SET @SW_Artist = COALESCE(@SW_Artist, NULLIF(LTRIM(RTRIM(LEFT(@SW_RawQuery, @SW_DashPos - 1))), N''));
                    SET @SW_Title  = NULLIF(LTRIM(RTRIM(SUBSTRING(@SW_RawQuery, @SW_DashPos + 3, 250))), N'');
                END
                ELSE
                BEGIN
                    SET @SW_Title = LEFT(@SW_RawQuery, 250);
                END
            END

            -- Local AP.Tracks matching before duplicate check so TrackId/CatalogTrackId duplicates are always caught
            IF @SW_TrackId IS NULL AND @SW_SpotifyId IS NOT NULL
            BEGIN
                SELECT TOP 1 @SW_TrackId = t.Id, @SW_CatalogTrackId = COALESCE(@SW_CatalogTrackId, t.CatalogTrackId)
                FROM [AP].[Tracks] t
                WHERE t.ActiveFlg = 1 AND t.SpotifyTrackId = @SW_SpotifyId AND (t.EventId = @EventID OR t.EventId IS NULL)
                ORDER BY CASE WHEN t.EventId = @EventID THEN 0 ELSE 1 END, t.Id ASC;
            END
            ELSE IF @SW_TrackId IS NULL AND @SW_YouTubeId IS NOT NULL
            BEGIN
                SELECT TOP 1 @SW_TrackId = t.Id, @SW_CatalogTrackId = COALESCE(@SW_CatalogTrackId, t.CatalogTrackId)
                FROM [AP].[Tracks] t
                WHERE t.ActiveFlg = 1 AND t.YouTubeVideoId = @SW_YouTubeId AND (t.EventId = @EventID OR t.EventId IS NULL)
                ORDER BY CASE WHEN t.EventId = @EventID THEN 0 ELSE 1 END, t.Id ASC;
            END
            ELSE IF @SW_TrackId IS NULL AND @SW_CatalogTrackId IS NOT NULL
            BEGIN
                SELECT TOP 1 @SW_TrackId = t.Id
                FROM [AP].[Tracks] t
                WHERE t.ActiveFlg = 1 AND t.CatalogTrackId = @SW_CatalogTrackId AND (t.EventId = @EventID OR t.EventId IS NULL)
                ORDER BY CASE WHEN t.EventId = @EventID THEN 0 ELSE 1 END, t.Id ASC;
            END
            ELSE IF @SW_TrackId IS NULL
            BEGIN
                DECLARE @QArtist NVARCHAR(250) = @SW_Artist;
                DECLARE @QTitle  NVARCHAR(250) = @SW_Title;
                DECLARE @MatchedSource NVARCHAR(20) = NULL;
                DECLARE @MatchedSpotify NVARCHAR(64) = NULL;
                DECLARE @MatchedYouTube NVARCHAR(32) = NULL;
                DECLARE @MatchedCatId BIGINT = NULL;

                SELECT TOP 1
                    @SW_TrackId     = t.Id,
                    @MatchedSource  = t.SourceType,
                    @MatchedSpotify = t.SpotifyTrackId,
                    @MatchedYouTube = t.YouTubeVideoId,
                    @MatchedCatId   = t.CatalogTrackId
                FROM [AP].[Tracks] t
                WHERE t.ActiveFlg = 1
                  AND (t.EventId = @EventID OR t.EventId IS NULL)
                  AND (
                      LOWER(t.Artist + N' - ' + t.Title) = LOWER(@SW_RawQuery)
                      OR LOWER(t.Title + N' - ' + t.Artist) = LOWER(@SW_RawQuery)
                      OR LOWER(t.Title) = LOWER(@SW_RawQuery)
                      OR (@QArtist IS NOT NULL AND @QTitle IS NOT NULL AND t.Artist LIKE N'%' + @QArtist + N'%' AND t.Title LIKE N'%' + @QTitle + N'%')
                  )
                ORDER BY
                    CASE
                        WHEN LOWER(t.Artist + N' - ' + t.Title) = LOWER(@SW_RawQuery) THEN 0
                        WHEN LOWER(t.Title) = LOWER(@SW_RawQuery) THEN 1
                        WHEN @QArtist IS NOT NULL AND @QTitle IS NOT NULL AND t.Artist LIKE N'%' + @QArtist + N'%' AND t.Title LIKE N'%' + @QTitle + N'%' THEN 2
                        ELSE 3
                    END,
                    CASE WHEN t.EventId = @EventID THEN 0 ELSE 1 END,
                    t.Id ASC;

                IF @SW_TrackId IS NOT NULL
                BEGIN
                    SET @SW_SourceType     = ISNULL(@MatchedSource, N'Local');
                    SET @SW_SpotifyId      = COALESCE(@SW_SpotifyId, @MatchedSpotify);
                    SET @SW_YouTubeId      = COALESCE(@SW_YouTubeId, @MatchedYouTube);
                    SET @SW_CatalogTrackId = COALESCE(@SW_CatalogTrackId, @MatchedCatId);
                END
            END

            -- Compute normalized keys for duplicate detection (artist+title & flat)
            DECLARE @SW_NormKey    NVARCHAR(520) = [AP].[fnNormalizeTrackKey](@SW_Artist, @SW_Title);
            DECLARE @SW_NormRevKey NVARCHAR(520) = CASE
                WHEN NULLIF(LTRIM(RTRIM(ISNULL(@SW_Artist, N''))), N'') IS NOT NULL
                 AND NULLIF(LTRIM(RTRIM(ISNULL(@SW_Title, N''))), N'') IS NOT NULL
                THEN [AP].[fnNormalizeTrackKey](@SW_Title, @SW_Artist)
                ELSE NULL
            END;
            DECLARE @SW_NormFlat   NVARCHAR(520) = [AP].[fnNormalizeText](
                CASE
                    WHEN NULLIF(LTRIM(RTRIM(ISNULL(@SW_Artist, N''))), N'') IS NOT NULL
                     AND NULLIF(LTRIM(RTRIM(ISNULL(@SW_Title, N''))), N'') IS NOT NULL
                    THEN @SW_Artist + N' ' + @SW_Title
                    WHEN NULLIF(LTRIM(RTRIM(ISNULL(@SW_Title, N''))), N'') IS NOT NULL
                    THEN @SW_Title
                    WHEN LEFT(LOWER(@SW_RawQuery), 4) <> N'http' AND LEFT(LOWER(@SW_RawQuery), 8) <> N'spotify:'
                    THEN @SW_RawQuery
                    ELSE N''
                END
            );
            IF @SW_NormKey = N'' SET @SW_NormKey = NULL;
            IF @SW_NormFlat = N'' SET @SW_NormFlat = NULL;

            -- 1. Duplicate check against active Setlist (Playing, Queued, Held) -> 409 AlreadyListed Where=Setlist
            DECLARE @DupSetlistItemId BIGINT = NULL;
            DECLARE @DupSetlistWishId BIGINT = NULL;

            SELECT TOP 1
                @DupSetlistItemId = si.Id,
                @DupSetlistWishId = si.AcceptedFromWishId
            FROM [AP].[SetlistItems] si
            INNER JOIN [AP].[Tracks] t ON t.Id = si.TrackId
            WHERE si.SessionId = @SessionId
              AND si.Status IN (N'Playing', N'Queued', N'Held')
              AND (
                  (@SW_YouTubeId IS NOT NULL AND t.YouTubeVideoId = @SW_YouTubeId)
                  OR (@SW_SpotifyId IS NOT NULL AND t.SpotifyTrackId = @SW_SpotifyId)
                  OR (@SW_TrackId IS NOT NULL AND si.TrackId = @SW_TrackId)
                  OR (@SW_CatalogTrackId IS NOT NULL AND t.CatalogTrackId = @SW_CatalogTrackId)
                  OR (@SW_NormKey IS NOT NULL AND [AP].[fnNormalizeTrackKey](t.Artist, t.Title) IN (@SW_NormKey, ISNULL(@SW_NormRevKey, @SW_NormKey)))
                  OR (LEN(ISNULL(@SW_NormFlat, N'')) >= 4 AND [AP].[fnNormalizeText](ISNULL(t.Artist, N'') + N' ' + ISNULL(t.Title, N'')) = @SW_NormFlat)
              );

            IF @DupSetlistItemId IS NOT NULL
            BEGIN
                ROLLBACK TRANSACTION;
                SELECT CAST(-409 AS INT) AS ReturnValue,
                       N'Ez a szám már szerepel a lejátszási listán!' AS ReturnDescription,
                       (
                           SELECT
                               N'AlreadyListed' AS Code,
                               N'Setlist' AS [Where],
                               @DupSetlistItemId AS ExistingSetlistItemId,
                               @DupSetlistWishId AS ExistingWishId
                           FOR JSON PATH, WITHOUT_ARRAY_WRAPPER, INCLUDE_NULL_VALUES
                       ) AS ResultJson;
                RETURN;
            END

            -- 2. Duplicate check against open Wishlist (Pending) -> 409 AlreadyListed Where=Wishlist
            DECLARE @DuplicateWishId BIGINT = NULL;

            SELECT TOP 1 @DuplicateWishId = w.Id
            FROM [AP].[Wishes] w
            LEFT JOIN [AP].[Tracks] t ON t.Id = w.TrackId
            WHERE w.SessionId = @SessionId
              AND w.Status = N'Pending'
              AND (
                  (@SW_YouTubeId IS NOT NULL AND (w.YouTubeVideoId = @SW_YouTubeId OR t.YouTubeVideoId = @SW_YouTubeId))
                  OR (@SW_SpotifyId IS NOT NULL AND (w.SpotifyTrackId = @SW_SpotifyId OR t.SpotifyTrackId = @SW_SpotifyId))
                  OR (@SW_TrackId IS NOT NULL AND w.TrackId = @SW_TrackId)
                  OR (@SW_CatalogTrackId IS NOT NULL AND (w.CatalogTrackId = @SW_CatalogTrackId OR t.CatalogTrackId = @SW_CatalogTrackId))
                  OR (
                      @SW_NormKey IS NOT NULL
                      AND COALESCE(
                          NULLIF(w.NormalizedKey, N''),
                          NULLIF([AP].[fnNormalizeTrackKey](COALESCE(t.Artist, w.Artist), COALESCE(t.Title, w.Title)), N''),
                          NULLIF([AP].[fnNormalizeText](w.RawQuery), N'')
                      ) IN (@SW_NormKey, ISNULL(@SW_NormRevKey, @SW_NormKey))
                  )
                  OR (
                      LEN(ISNULL(@SW_NormFlat, N'')) >= 4
                      AND [AP].[fnNormalizeText](
                          COALESCE(
                              NULLIF(LTRIM(RTRIM(ISNULL(COALESCE(t.Artist, w.Artist), N'') + N' ' + ISNULL(COALESCE(t.Title, w.Title), N''))), N''),
                              w.RawQuery
                          )
                      ) = @SW_NormFlat
                  )
              );

            IF @DuplicateWishId IS NOT NULL
            BEGIN
                ROLLBACK TRANSACTION;
                SELECT CAST(-409 AS INT) AS ReturnValue,
                       N'Ez a szám már szerepel a kívánságlistán — szavazz rá inkább!' AS ReturnDescription,
                       (
                           SELECT
                               N'AlreadyListed' AS Code,
                               N'Wishlist' AS [Where],
                               @DuplicateWishId AS ExistingWishId,
                               CAST(NULL AS BIGINT) AS ExistingSetlistItemId
                           FOR JSON PATH, WITHOUT_ARRAY_WRAPPER, INCLUDE_NULL_VALUES
                       ) AS ResultJson;
                RETURN;
            END

            -- 3. Enforce MaxWishesPerUser (0 = unlimited; Rejected does NOT count) -> Code: WishLimit
            IF @MaxWishes > 0
            BEGIN
                DECLARE @CallerWishCount INT = 0;
                SELECT @CallerWishCount = COUNT(*)
                FROM [AP].[Wishes] w
                WHERE w.SessionId = @SessionId
                  AND w.Status IN (N'Pending', N'Accepted')
                  AND (
                      (@UserID IS NOT NULL AND w.RequestedByUserId = @UserID)
                      OR (@DeviceKey IS NOT NULL AND w.RequestedByDeviceKey = @DeviceKey)
                  );

                IF @CallerWishCount >= @MaxWishes
                BEGIN
                    ROLLBACK TRANSACTION;
                    SELECT CAST(-1 AS INT) AS ReturnValue,
                           N'Elérted a maximálisan beküldhető kívánságok számát ebben a szesszióban (' + CAST(@MaxWishes AS NVARCHAR(10)) + N').' AS ReturnDescription,
                           (
                               SELECT
                                   N'WishLimit' AS Code,
                                   @MaxWishes AS MaxWishesPerUser,
                                   @CallerWishCount AS CurrentWishCount
                               FOR JSON PATH, WITHOUT_ARRAY_WRAPPER
                           ) AS ResultJson;
                    RETURN;
                END
            END

            DECLARE @CallerName NVARCHAR(150) = NULL;
            IF @IsGuest = 1
            BEGIN
                SET @CallerName = @GuestNickname;
            END
            ELSE IF @UserID IS NOT NULL
            BEGIN
                SELECT TOP 1
                    @CallerName = COALESCE(
                        NULLIF(LTRIM(RTRIM(u.Nickname)), N''),
                        NULLIF(LTRIM(RTRIM(CONCAT(ISNULL(u.FirstName, N''), N' ', ISNULL(u.LastName, N'')))), N'')
                    )
                FROM [EJ].[tblUser] u
                WHERE u.id = @UserID;
            END

            INSERT INTO [AP].[Wishes] (
                SessionId, TrackId, CatalogTrackId, RawQuery, Artist, Title, NormalizedKey,
                SourceType, SpotifyTrackId, YouTubeVideoId,
                RequestedByUserId, RequestedByDeviceKey, RequestedByName,
                Status, LikeCount, DislikeCount, VoteCount, ResolvedSetlistItemId, CreatedAt, UpdatedAt
            )
            VALUES (
                @SessionId, @SW_TrackId, @SW_CatalogTrackId, @SW_RawQuery, @SW_Artist, @SW_Title, @SW_NormKey,
                @SW_SourceType, @SW_SpotifyId, @SW_YouTubeId,
                @UserID, @DeviceKey, @CallerName,
                N'Pending', 0, 0, 0, NULL, @Now, @Now
            );
            SET @ChangedWishId = SCOPE_IDENTITY();
            SET @WishChangeType = N'Created';

            UPDATE [AP].[AfterpartySessions] SET StateVersion = StateVersion + 1, UpdatedAt = @Now WHERE Id = @SessionId;
            SELECT @StateVersion = StateVersion FROM [AP].[AfterpartySessions] WHERE Id = @SessionId;

            SET @EmitWish = 1;
            SET @ReturnDesc = N'Kívánság beküldve!';
            SET @ResultJson = N'{"SessionId":' + CAST(@SessionId AS NVARCHAR(20))
                + N',"StateVersion":' + CAST(@StateVersion AS NVARCHAR(20))
                + N',"Wish":' + (
                    SELECT
                        w.Id, w.SessionId, w.TrackId,
                        COALESCE(w.CatalogTrackId, t.CatalogTrackId) AS CatalogTrackId,
                        w.RawQuery, w.SourceType,
                        w.SpotifyTrackId, w.YouTubeVideoId, w.RequestedByUserId, w.RequestedByName,
                        w.Status, w.LikeCount, w.DislikeCount,
                        (w.LikeCount - w.DislikeCount) AS Score,
                        (w.LikeCount - w.DislikeCount) AS VoteCount,
                        w.ResolvedSetlistItemId, w.CreatedAt,
                        COALESCE(t.Title, w.Title) AS TrackTitle,
                        COALESCE(t.Artist, w.Artist) AS TrackArtist,
                        CAST(NULL AS NVARCHAR(16)) AS MyVote,
                        CAST(1 AS BIT) AS CanVote
                    FROM [AP].[Wishes] w
                    LEFT JOIN [AP].[Tracks] t ON t.Id = w.TrackId
                    WHERE w.Id = @ChangedWishId
                    FOR JSON PATH, WITHOUT_ARRAY_WRAPPER, INCLUDE_NULL_VALUES
                ) + N'}';
        END

        -- =====================================================================
        -- 16. Ap.SetWishVote & Ap.ToggleWishVote (Audience — Like / Dislike / null)
        -- =====================================================================
        ELSE IF @Action IN (N'Ap.SetWishVote', N'Ap.ToggleWishVote')
        BEGIN
            IF @SessionId IS NULL
            BEGIN
                ROLLBACK TRANSACTION;
                SELECT CAST(-404 AS INT) AS ReturnValue, N'Még nincs aktív afterparty szesszió.' AS ReturnDescription, CAST(NULL AS NVARCHAR(MAX)) AS ResultJson;
                RETURN;
            END

            IF @SessionStatus <> N'Active'
            BEGIN
                ROLLBACK TRANSACTION;
                SELECT CAST(-1 AS INT) AS ReturnValue,
                       CASE @SessionStatus
                           WHEN N'Paused' THEN N'Az afterparty jelenleg szünetel.'
                           WHEN N'Ended'  THEN N'Az afterparty már véget ért.'
                           ELSE N'Az afterparty még nem indult el.'
                       END AS ReturnDescription,
                       CAST(NULL AS NVARCHAR(MAX)) AS ResultJson;
                RETURN;
            END

            IF @AllowWishVotes = 0
            BEGIN
                ROLLBACK TRANSACTION;
                SELECT CAST(-1 AS INT) AS ReturnValue, N'A kívánságokra való szavazás jelenleg ki van kapcsolva.' AS ReturnDescription, CAST(NULL AS NVARCHAR(MAX)) AS ResultJson;
                RETURN;
            END

            DECLARE @WV_WishId BIGINT = TRY_CONVERT(BIGINT, JSON_VALUE(@Json, '$.Payload.WishId'));
            DECLARE @WV_WishStatus NVARCHAR(20) = NULL;
            DECLARE @WV_ResolvedItemId BIGINT = NULL;
            DECLARE @WV_SetlistStatus NVARCHAR(20) = NULL;

            SELECT
                @WV_WishStatus     = w.Status,
                @WV_ResolvedItemId = w.ResolvedSetlistItemId,
                @WV_SetlistStatus  = si.Status
            FROM [AP].[Wishes] w WITH (UPDLOCK, HOLDLOCK)
            LEFT JOIN [AP].[SetlistItems] si ON si.Id = w.ResolvedSetlistItemId
            WHERE w.Id = @WV_WishId AND w.SessionId = @SessionId;

            IF @WV_WishStatus IS NULL
            BEGIN
                ROLLBACK TRANSACTION;
                SELECT CAST(-404 AS INT) AS ReturnValue, N'A kívánság nem található.' AS ReturnDescription, CAST(NULL AS NVARCHAR(MAX)) AS ResultJson;
                RETURN;
            END

            -- Allowed on Pending OR Accepted-not-yet-played (Queued / Held)
            IF @WV_WishStatus = N'Rejected'
               OR (@WV_WishStatus = N'Accepted' AND @WV_ResolvedItemId IS NOT NULL AND @WV_SetlistStatus NOT IN (N'Queued', N'Held'))
            BEGIN
                ROLLBACK TRANSACTION;
                SELECT CAST(-1 AS INT) AS ReturnValue, N'Erre a kívánságra már nem lehet szavazni.' AS ReturnDescription, CAST(NULL AS NVARCHAR(MAX)) AS ResultJson;
                RETURN;
            END

            DECLARE @ExistingVoteId    BIGINT = NULL;
            DECLARE @ExistingVoteValue NVARCHAR(16) = NULL;
            DECLARE @NewMyVote         NVARCHAR(16) = NULL;

            SELECT TOP 1
                @ExistingVoteId    = wv.Id,
                @ExistingVoteValue = wv.Value
            FROM [AP].[WishVotes] wv WITH (UPDLOCK, HOLDLOCK)
            WHERE wv.WishId = @WV_WishId
              AND (
                  (@UserID IS NOT NULL AND wv.UserId = @UserID)
                  OR (@DeviceKey IS NOT NULL AND wv.DeviceKey = @DeviceKey)
              );

            IF @Action = N'Ap.SetWishVote'
            BEGIN
                DECLARE @WV_ValueRaw NVARCHAR(20) = NULLIF(LTRIM(RTRIM(JSON_VALUE(@Json, '$.Payload.Value'))), N'');
                DECLARE @WV_Target   NVARCHAR(16) = CASE
                    WHEN @WV_ValueRaw IS NULL OR LOWER(@WV_ValueRaw) IN (N'clear', N'none', N'null') THEN NULL
                    WHEN LOWER(@WV_ValueRaw) = N'like' THEN N'Like'
                    WHEN LOWER(@WV_ValueRaw) = N'dislike' THEN N'Dislike'
                    ELSE N'__INVALID__'
                END;

                IF @WV_Target = N'__INVALID__'
                BEGIN
                    ROLLBACK TRANSACTION;
                    SELECT CAST(-1 AS INT) AS ReturnValue, N'Érvénytelen szavazat érték (Like, Dislike vagy null).' AS ReturnDescription, CAST(NULL AS NVARCHAR(MAX)) AS ResultJson;
                    RETURN;
                END

                IF @WV_Target IS NULL
                BEGIN
                    IF @ExistingVoteId IS NOT NULL
                        DELETE FROM [AP].[WishVotes] WHERE Id = @ExistingVoteId;
                    SET @NewMyVote = NULL;
                    SET @ReturnDesc = N'Szavazat visszavonva.';
                END
                ELSE IF @ExistingVoteId IS NOT NULL
                BEGIN
                    UPDATE [AP].[WishVotes]
                    SET Value     = @WV_Target,
                        UserId    = COALESCE(UserId, @UserID),
                        DeviceKey = COALESCE(DeviceKey, @DeviceKey),
                        UpdatedAt = @Now
                    WHERE Id = @ExistingVoteId;
                    SET @NewMyVote = @WV_Target;
                    SET @ReturnDesc = N'Szavazat rögzítve.';
                END
                ELSE
                BEGIN
                    INSERT INTO [AP].[WishVotes] (WishId, UserId, DeviceKey, Value, CreatedAt, UpdatedAt)
                    VALUES (@WV_WishId, @UserID, @DeviceKey, @WV_Target, @Now, @Now);
                    SET @NewMyVote = @WV_Target;
                    SET @ReturnDesc = N'Szavazat rögzítve.';
                END
            END
            ELSE
            BEGIN
                -- Ap.ToggleWishVote backward compatibility: toggles Like on/off (Dislike -> Like, Like -> null, null -> Like)
                IF @ExistingVoteId IS NOT NULL AND @ExistingVoteValue = N'Like'
                BEGIN
                    DELETE FROM [AP].[WishVotes] WHERE Id = @ExistingVoteId;
                    SET @NewMyVote = NULL;
                    SET @ReturnDesc = N'Szavazat visszavonva.';
                END
                ELSE IF @ExistingVoteId IS NOT NULL
                BEGIN
                    UPDATE [AP].[WishVotes]
                    SET Value     = N'Like',
                        UserId    = COALESCE(UserId, @UserID),
                        DeviceKey = COALESCE(DeviceKey, @DeviceKey),
                        UpdatedAt = @Now
                    WHERE Id = @ExistingVoteId;
                    SET @NewMyVote = N'Like';
                    SET @ReturnDesc = N'Szavazat rögzítve.';
                END
                ELSE
                BEGIN
                    INSERT INTO [AP].[WishVotes] (WishId, UserId, DeviceKey, Value, CreatedAt, UpdatedAt)
                    VALUES (@WV_WishId, @UserID, @DeviceKey, N'Like', @Now, @Now);
                    SET @NewMyVote = N'Like';
                    SET @ReturnDesc = N'Szavazat rögzítve.';
                END
            END

            DECLARE @WV_LikeCount    INT = 0;
            DECLARE @WV_DislikeCount INT = 0;
            DECLARE @WV_Score        INT = 0;

            SELECT
                @WV_LikeCount    = ISNULL(SUM(CASE WHEN Value = N'Like' THEN 1 ELSE 0 END), 0),
                @WV_DislikeCount = ISNULL(SUM(CASE WHEN Value = N'Dislike' THEN 1 ELSE 0 END), 0)
            FROM [AP].[WishVotes]
            WHERE WishId = @WV_WishId;

            SET @WV_Score = @WV_LikeCount - @WV_DislikeCount;

            UPDATE [AP].[Wishes]
            SET LikeCount    = @WV_LikeCount,
                DislikeCount = @WV_DislikeCount,
                VoteCount    = @WV_Score,
                UpdatedAt    = @Now
            WHERE Id = @WV_WishId;

            SET @ChangedWishId = @WV_WishId;
            SET @WishChangeType = N'Voted';
            UPDATE [AP].[AfterpartySessions] SET StateVersion = StateVersion + 1, UpdatedAt = @Now WHERE Id = @SessionId;
            SELECT @StateVersion = StateVersion FROM [AP].[AfterpartySessions] WHERE Id = @SessionId;

            SET @EmitWish = 1;
            SET @ResultJson = (
                SELECT
                    @SessionId AS SessionId,
                    @StateVersion AS StateVersion,
                    @WV_WishId AS WishId,
                    @WV_LikeCount AS LikeCount,
                    @WV_DislikeCount AS DislikeCount,
                    @WV_Score AS Score,
                    @WV_Score AS VoteCount,
                    @NewMyVote AS MyVote
                FOR JSON PATH, WITHOUT_ARRAY_WRAPPER, INCLUDE_NULL_VALUES
            );
        END

        -- =====================================================================
        -- 17. Ap.ImportCatalog (DEPRECATED for DJ; Sysadmin-only backward-compat wrapper)
        -- =====================================================================
        ELSE IF @Action = N'Ap.ImportCatalog'
        BEGIN
            IF ISNULL(@IsSysadmin, 0) <> 1
            BEGIN
                ROLLBACK TRANSACTION;
                SELECT CAST(-1 AS INT) AS ReturnValue,
                       N'A DJ-szintű Ap.ImportCatalog művelet elavult. Használd a sysadmin POST /api/sysadmin/ap/catalog/import végpontot.' AS ReturnDescription,
                       CAST(NULL AS NVARCHAR(MAX)) AS ResultJson;
                RETURN;
            END

            -- Thin wrapper for sysadmin backward compatibility: release empty outer transaction and delegate
            IF @@TRANCOUNT > 0 COMMIT TRANSACTION;

            DECLARE @IC_Mode     NVARCHAR(20)  = JSON_VALUE(@Json, '$.Payload.Mode');
            DECLARE @IC_RowsJson NVARCHAR(MAX) = JSON_QUERY(@Json, '$.Payload.Rows');

            EXEC [AP].[spImportCatalog]
                @UserID   = @UserID,
                @Mode     = @IC_Mode,
                @RowsJson = @IC_RowsJson;
            RETURN;
        END

        -- =====================================================================
        -- 18. Ap.AddCatalogToPool (DJ — Phase A)
        -- =====================================================================
        ELSE IF @Action = N'Ap.AddCatalogToPool'
        BEGIN
            DECLARE @ACP_SingleId  BIGINT = TRY_CONVERT(BIGINT, JSON_VALUE(@Json, '$.Payload.CatalogTrackId'));
            DECLARE @ACP_SortOrder INT = TRY_CONVERT(INT, JSON_VALUE(@Json, '$.Payload.SortOrder'));
            DECLARE @ACP_Notes     NVARCHAR(500) = NULLIF(LTRIM(RTRIM(JSON_VALUE(@Json, '$.Payload.Notes'))), N'');

            DECLARE @ACP_RequestedIds TABLE (
                Seq            INT IDENTITY(1,1) NOT NULL PRIMARY KEY,
                CatalogTrackId BIGINT NOT NULL
            );

            IF JSON_QUERY(@Json, '$.Payload.CatalogTrackIds') IS NOT NULL
            BEGIN
                INSERT INTO @ACP_RequestedIds (CatalogTrackId)
                SELECT q.CatalogTrackId
                FROM (
                    SELECT
                        TRY_CONVERT(BIGINT, j.[value]) AS CatalogTrackId,
                        MIN(TRY_CONVERT(INT, j.[key])) AS FirstPos
                    FROM OPENJSON(@Json, '$.Payload.CatalogTrackIds') j
                    WHERE TRY_CONVERT(BIGINT, j.[value]) > 0
                    GROUP BY TRY_CONVERT(BIGINT, j.[value])
                ) q
                ORDER BY q.FirstPos ASC;
            END
            ELSE IF @ACP_SingleId IS NOT NULL AND @ACP_SingleId > 0
            BEGIN
                INSERT INTO @ACP_RequestedIds (CatalogTrackId) VALUES (@ACP_SingleId);
            END

            IF NOT EXISTS (SELECT 1 FROM @ACP_RequestedIds)
            BEGIN
                ROLLBACK TRANSACTION;
                SELECT CAST(-1 AS INT) AS ReturnValue, N'CatalogTrackId vagy CatalogTrackIds megadása kötelező.' AS ReturnDescription, CAST(NULL AS NVARCHAR(MAX)) AS ResultJson;
                RETURN;
            END

            IF EXISTS (
                SELECT 1
                FROM @ACP_RequestedIds r
                WHERE NOT EXISTS (
                    SELECT 1 FROM [AP].[CatalogTracks] ct WHERE ct.Id = r.CatalogTrackId AND ct.ActiveFlg = 1
                )
            )
            BEGIN
                ROLLBACK TRANSACTION;
                SELECT CAST(-404 AS INT) AS ReturnValue, N'Egy vagy több kiválasztott katalógusszám nem található.' AS ReturnDescription, CAST(NULL AS NVARCHAR(MAX)) AS ResultJson;
                RETURN;
            END

            DECLARE @ACP_MaxSort INT = 0;
            SELECT @ACP_MaxSort = ISNULL(MAX(p.SortOrder), 0)
            FROM [AP].[EventTrackPool] p WITH (UPDLOCK, HOLDLOCK)
            WHERE p.EventId = @EventID;

            DECLARE @ACP_TotalReq INT = (SELECT COUNT(*) FROM @ACP_RequestedIds);
            DECLARE @ACP_AddedCount INT = 0;
            DECLARE @ACP_SkippedCount INT = 0;
            DECLARE @ACP_PoolIds TABLE (Seq INT IDENTITY(1,1) NOT NULL PRIMARY KEY, PoolId BIGINT NOT NULL);

            DECLARE @ACP_Seq INT = 0;
            DECLARE @ACP_CurrTrackId BIGINT;
            DECLARE @ACP_ExistingPoolId BIGINT;
            DECLARE @ACP_TargetSort INT;

            WHILE 1 = 1
            BEGIN
                SELECT TOP 1 @ACP_Seq = Seq, @ACP_CurrTrackId = CatalogTrackId
                FROM @ACP_RequestedIds
                WHERE Seq > @ACP_Seq
                ORDER BY Seq ASC;

                IF @@ROWCOUNT = 0 BREAK;

                SET @ACP_ExistingPoolId = NULL;
                SELECT @ACP_ExistingPoolId = Id
                FROM [AP].[EventTrackPool]
                WHERE EventId = @EventID AND CatalogTrackId = @ACP_CurrTrackId;

                IF @ACP_ExistingPoolId IS NOT NULL
                BEGIN
                    SET @ACP_SkippedCount = @ACP_SkippedCount + 1;
                    INSERT INTO @ACP_PoolIds (PoolId) VALUES (@ACP_ExistingPoolId);
                END
                ELSE
                BEGIN
                    IF @ACP_TotalReq = 1 AND @ACP_SortOrder IS NOT NULL AND @ACP_SortOrder > 0
                    BEGIN
                        UPDATE [AP].[EventTrackPool]
                        SET SortOrder = SortOrder + 1
                        WHERE EventId = @EventID AND SortOrder >= @ACP_SortOrder;
                        SET @ACP_TargetSort = @ACP_SortOrder;
                    END
                    ELSE
                    BEGIN
                        SET @ACP_MaxSort = @ACP_MaxSort + 1;
                        SET @ACP_TargetSort = @ACP_MaxSort;
                    END

                    INSERT INTO [AP].[EventTrackPool] (EventId, CatalogTrackId, SortOrder, Notes, CreatedAt)
                    VALUES (@EventID, @ACP_CurrTrackId, @ACP_TargetSort, @ACP_Notes, @Now);

                    INSERT INTO @ACP_PoolIds (PoolId) VALUES (SCOPE_IDENTITY());
                    SET @ACP_AddedCount = @ACP_AddedCount + 1;
                END
            END

            DECLARE @ACP_PoolIdsJson NVARCHAR(MAX) = N'[' + ISNULL((
                SELECT STRING_AGG(CAST(PoolId AS NVARCHAR(20)), N',') WITHIN GROUP (ORDER BY Seq ASC)
                FROM @ACP_PoolIds
            ), N'') + N']';

            SET @ReturnDesc = N'Katalógusszám(ok) hozzáadva az esemény pooljához.';
            SET @ResultJson = (
                SELECT
                    @EventID AS EventId,
                    @ACP_AddedCount AS AddedCount,
                    @ACP_SkippedCount AS SkippedCount,
                    JSON_QUERY(@ACP_PoolIdsJson) AS PoolIds
                FOR JSON PATH, WITHOUT_ARRAY_WRAPPER
            );
        END

        -- =====================================================================
        -- 19. Ap.RemoveFromPool (DJ — Phase A)
        -- =====================================================================
        ELSE IF @Action = N'Ap.RemoveFromPool'
        BEGIN
            DECLARE @RFP_PoolItemId BIGINT = COALESCE(
                TRY_CONVERT(BIGINT, JSON_VALUE(@Json, '$.Payload.PoolItemId')),
                TRY_CONVERT(BIGINT, JSON_VALUE(@Json, '$.Payload.PoolId'))
            );
            DECLARE @RFP_CatalogTrackId BIGINT = TRY_CONVERT(BIGINT, JSON_VALUE(@Json, '$.Payload.CatalogTrackId'));

            IF (@RFP_PoolItemId IS NULL OR @RFP_PoolItemId <= 0)
               AND (@RFP_CatalogTrackId IS NULL OR @RFP_CatalogTrackId <= 0)
            BEGIN
                ROLLBACK TRANSACTION;
                SELECT CAST(-1 AS INT) AS ReturnValue, N'PoolItemId vagy CatalogTrackId megadása kötelező.' AS ReturnDescription, CAST(NULL AS NVARCHAR(MAX)) AS ResultJson;
                RETURN;
            END

            DECLARE @RFP_FoundPoolId BIGINT = NULL;
            DECLARE @RFP_FoundCatalogId BIGINT = NULL;

            SELECT TOP 1
                @RFP_FoundPoolId    = p.Id,
                @RFP_FoundCatalogId = p.CatalogTrackId
            FROM [AP].[EventTrackPool] p WITH (UPDLOCK, HOLDLOCK)
            WHERE p.EventId = @EventID
              AND (
                  (@RFP_PoolItemId IS NOT NULL AND @RFP_PoolItemId > 0 AND p.Id = @RFP_PoolItemId)
                  OR ((@RFP_PoolItemId IS NULL OR @RFP_PoolItemId <= 0) AND p.CatalogTrackId = @RFP_CatalogTrackId)
              );

            IF @RFP_FoundPoolId IS NULL
            BEGIN
                ROLLBACK TRANSACTION;
                SELECT CAST(-404 AS INT) AS ReturnValue, N'A megadott elem nem található az esemény zenei pooljában.' AS ReturnDescription, CAST(NULL AS NVARCHAR(MAX)) AS ResultJson;
                RETURN;
            END

            DELETE FROM [AP].[EventTrackPool]
            WHERE Id = @RFP_FoundPoolId AND EventId = @EventID;

            SET @ReturnDesc = N'Szám eltávolítva az esemény pooljából.';
            SET @ResultJson = (
                SELECT
                    @EventID AS EventId,
                    @RFP_FoundPoolId AS RemovedPoolItemId,
                    @RFP_FoundCatalogId AS CatalogTrackId
                FOR JSON PATH, WITHOUT_ARRAY_WRAPPER
            );
        END

        -- =====================================================================
        -- 20. Ap.ReorderPool (DJ — Phase A)
        -- =====================================================================
        ELSE IF @Action = N'Ap.ReorderPool'
        BEGIN
            DECLARE @PoolReorderMap TABLE (
                PoolItemId   BIGINT NOT NULL PRIMARY KEY,
                NewSortOrder INT NOT NULL
            );

            IF JSON_QUERY(@Json, '$.Payload.OrderedPoolItemIds') IS NOT NULL
            BEGIN
                INSERT INTO @PoolReorderMap (PoolItemId, NewSortOrder)
                SELECT
                    q.PoolItemId,
                    ROW_NUMBER() OVER (ORDER BY q.FirstPos ASC) AS NewSortOrder
                FROM (
                    SELECT
                        TRY_CONVERT(BIGINT, j.[value]) AS PoolItemId,
                        MIN(TRY_CONVERT(INT, j.[key])) AS FirstPos
                    FROM OPENJSON(@Json, '$.Payload.OrderedPoolItemIds') j
                    WHERE TRY_CONVERT(BIGINT, j.[value]) > 0
                    GROUP BY TRY_CONVERT(BIGINT, j.[value])
                ) q;
            END

            IF NOT EXISTS (SELECT 1 FROM @PoolReorderMap)
            BEGIN
                ROLLBACK TRANSACTION;
                SELECT CAST(-1 AS INT) AS ReturnValue, N'Üres átrendezési lista (OrderedPoolItemIds kötelező).' AS ReturnDescription, CAST(NULL AS NVARCHAR(MAX)) AS ResultJson;
                RETURN;
            END

            IF EXISTS (
                SELECT 1
                FROM @PoolReorderMap m
                WHERE NOT EXISTS (
                    SELECT 1 FROM [AP].[EventTrackPool] p WHERE p.Id = m.PoolItemId AND p.EventId = @EventID
                )
            )
            BEGIN
                ROLLBACK TRANSACTION;
                SELECT CAST(-1 AS INT) AS ReturnValue, N'A lista olyan pool elemet tartalmaz, amely nem ehhez az eseményhez tartozik.' AS ReturnDescription, CAST(NULL AS NVARCHAR(MAX)) AS ResultJson;
                RETURN;
            END

            UPDATE p
            SET p.SortOrder = m.NewSortOrder
            FROM [AP].[EventTrackPool] p
            INNER JOIN @PoolReorderMap m ON m.PoolItemId = p.Id
            WHERE p.EventId = @EventID;

            DECLARE @ReorderedPoolCount INT = @@ROWCOUNT;

            SET @ReturnDesc = N'Esemény pool sorrend frissítve.';
            SET @ResultJson = (
                SELECT
                    @EventID AS EventId,
                    @ReorderedPoolCount AS ReorderedCount
                FOR JSON PATH, WITHOUT_ARRAY_WRAPPER
            );
        END

        -- =====================================================================
        -- 21. Ap.AddPoolToSetlist (DJ — Phase A, emits Ap.Setlist)
        -- =====================================================================
        ELSE IF @Action = N'Ap.AddPoolToSetlist'
        BEGIN
            IF @SessionId IS NULL OR @SessionStatus = N'Ended'
            BEGIN
                ROLLBACK TRANSACTION;
                SELECT CAST(-1 AS INT) AS ReturnValue, N'Nincs nyitott afterparty szesszió.' AS ReturnDescription, CAST(NULL AS NVARCHAR(MAX)) AS ResultJson;
                RETURN;
            END

            DECLARE @APS_PoolItemId BIGINT = COALESCE(
                TRY_CONVERT(BIGINT, JSON_VALUE(@Json, '$.Payload.PoolItemId')),
                TRY_CONVERT(BIGINT, JSON_VALUE(@Json, '$.Payload.PoolId'))
            );
            DECLARE @APS_CatalogTrackId BIGINT = TRY_CONVERT(BIGINT, JSON_VALUE(@Json, '$.Payload.CatalogTrackId'));
            DECLARE @APS_SortOrder      INT = TRY_CONVERT(INT, JSON_VALUE(@Json, '$.Payload.SortOrder'));
            DECLARE @APS_LockedRaw      NVARCHAR(16) = LOWER(LTRIM(RTRIM(JSON_VALUE(@Json, '$.Payload.Locked'))));
            DECLARE @APS_Locked         BIT = CASE WHEN @APS_LockedRaw IN (N'true', N'1') THEN 1 ELSE 0 END;

            IF (@APS_PoolItemId IS NULL OR @APS_PoolItemId <= 0)
               AND (@APS_CatalogTrackId IS NULL OR @APS_CatalogTrackId <= 0)
            BEGIN
                ROLLBACK TRANSACTION;
                SELECT CAST(-1 AS INT) AS ReturnValue, N'PoolItemId vagy CatalogTrackId megadása kötelező.' AS ReturnDescription, CAST(NULL AS NVARCHAR(MAX)) AS ResultJson;
                RETURN;
            END

            DECLARE @APS_ResolvedPoolId  BIGINT = NULL;
            DECLARE @APS_ResolvedCatId   BIGINT = NULL;
            DECLARE @APS_Artist          NVARCHAR(250) = NULL;
            DECLARE @APS_Title           NVARCHAR(250) = NULL;
            DECLARE @APS_EraLabel        NVARCHAR(50) = NULL;
            DECLARE @APS_GenreLabel      NVARCHAR(100) = NULL;

            SELECT TOP 1
                @APS_ResolvedPoolId = p.Id,
                @APS_ResolvedCatId  = ct.Id,
                @APS_Artist         = ct.Artist,
                @APS_Title          = ct.Title,
                @APS_EraLabel       = LEFT(COALESCE(e.LabelHu, ct.EraCode), 50),
                @APS_GenreLabel     = LEFT(COALESCE(g.LabelHu, ct.GenreCode), 100)
            FROM [AP].[EventTrackPool] p
            INNER JOIN [AP].[CatalogTracks] ct ON ct.Id = p.CatalogTrackId AND ct.ActiveFlg = 1
            LEFT JOIN [AP].[CatalogEras] e ON e.Code = ct.EraCode
            LEFT JOIN [AP].[CatalogGenres] g ON g.Code = ct.GenreCode
            WHERE p.EventId = @EventID
              AND (
                  (@APS_PoolItemId IS NOT NULL AND @APS_PoolItemId > 0 AND p.Id = @APS_PoolItemId)
                  OR ((@APS_PoolItemId IS NULL OR @APS_PoolItemId <= 0) AND p.CatalogTrackId = @APS_CatalogTrackId)
              );

            IF @APS_ResolvedCatId IS NULL
            BEGIN
                ROLLBACK TRANSACTION;
                SELECT CAST(-404 AS INT) AS ReturnValue, N'A kiválasztott elem nem található az esemény zenei pooljában.' AS ReturnDescription, CAST(NULL AS NVARCHAR(MAX)) AS ResultJson;
                RETURN;
            END

            DECLARE @APS_MediaBlobUrl NVARCHAR(512) = NULL;
            IF COL_LENGTH(N'AP.CatalogTracks', N'MediaBlobUrl') IS NOT NULL
            BEGIN
                EXEC sp_executesql
                    N'SELECT @MediaOut = NULLIF(LTRIM(RTRIM(MediaBlobUrl)), N'''') FROM [AP].[CatalogTracks] WHERE Id = @CatId;',
                    N'@CatId BIGINT, @MediaOut NVARCHAR(512) OUTPUT',
                    @CatId = @APS_ResolvedCatId,
                    @MediaOut = @APS_MediaBlobUrl OUTPUT;
            END

            DECLARE @APS_CachedYt NVARCHAR(32) = NULL;
            IF COL_LENGTH(N'AP.CatalogTracks', N'YouTubeVideoId') IS NOT NULL
            BEGIN
                EXEC sp_executesql
                    N'SELECT @YtOut = NULLIF(LTRIM(RTRIM(YouTubeVideoId)), N'''') FROM [AP].[CatalogTracks] WHERE Id = @CatId;',
                    N'@CatId BIGINT, @YtOut NVARCHAR(32) OUTPUT',
                    @CatId = @APS_ResolvedCatId,
                    @YtOut = @APS_CachedYt OUTPUT;
            END

            DECLARE @APS_PayloadYt  NVARCHAR(32) = NULLIF(LTRIM(RTRIM(LEFT(JSON_VALUE(@Json, '$.Payload.YouTubeVideoId'), 32))), N'');
            DECLARE @APS_ResolvedYt NVARCHAR(32) = COALESCE(@APS_PayloadYt, @ParsedYouTubeVideoId, @APS_CachedYt);
            DECLARE @APS_LocalPath  NVARCHAR(500) = CASE WHEN @APS_MediaBlobUrl IS NOT NULL THEN LEFT(@APS_MediaBlobUrl, 500) ELSE NULL END;
            DECLARE @APS_SourceType NVARCHAR(20) = CASE
                WHEN @APS_LocalPath IS NOT NULL THEN N'Local'
                WHEN @APS_ResolvedYt IS NOT NULL THEN N'YouTube'
                ELSE N'Text'
            END;

            INSERT INTO [AP].[Tracks] (
                EventId, Title, Artist, Genre, Era, SourceType, LocalFilePath, YouTubeVideoId, CatalogTrackId, ActiveFlg, CreatedAt
            )
            VALUES (
                @EventID, @APS_Title, @APS_Artist, @APS_GenreLabel, @APS_EraLabel, @APS_SourceType, @APS_LocalPath, @APS_ResolvedYt, @APS_ResolvedCatId, 1, @Now
            );
            DECLARE @APS_NewTrackId BIGINT = SCOPE_IDENTITY();

            IF @APS_ResolvedYt IS NOT NULL
               AND @APS_CachedYt IS NULL
               AND COL_LENGTH(N'AP.CatalogTracks', N'YouTubeVideoId') IS NOT NULL
            BEGIN
                EXEC sp_executesql
                    N'UPDATE [AP].[CatalogTracks] SET YouTubeVideoId = @Yt, UpdatedAt = @UpdAt WHERE Id = @CatId AND YouTubeVideoId IS NULL;',
                    N'@Yt NVARCHAR(32), @UpdAt DATETIMEOFFSET(0), @CatId BIGINT',
                    @Yt = @APS_ResolvedYt,
                    @UpdAt = @Now,
                    @CatId = @APS_ResolvedCatId;
            END

            IF @APS_SortOrder IS NULL OR @APS_SortOrder <= 0
            BEGIN
                SELECT @APS_SortOrder = ISNULL(MAX(SortOrder), 0) + 1
                FROM [AP].[SetlistItems]
                WHERE SessionId = @SessionId;
            END
            ELSE
            BEGIN
                UPDATE [AP].[SetlistItems]
                SET SortOrder = SortOrder + 1,
                    UpdatedAt = @Now
                WHERE SessionId = @SessionId
                  AND SortOrder >= @APS_SortOrder;
            END

            INSERT INTO [AP].[SetlistItems] (
                SessionId, TrackId, SortOrder, Status, LikeCount, DislikeCount, Locked, AcceptedFromWishId, CreatedAt, UpdatedAt
            )
            VALUES (
                @SessionId, @APS_NewTrackId, @APS_SortOrder, N'Queued', 0, 0, @APS_Locked, NULL, @Now, @Now
            );
            SET @ChangedSetlistItemId = SCOPE_IDENTITY();

            UPDATE [AP].[AfterpartySessions] SET StateVersion = StateVersion + 1, UpdatedAt = @Now WHERE Id = @SessionId;
            SELECT @StateVersion = StateVersion FROM [AP].[AfterpartySessions] WHERE Id = @SessionId;

            SET @EmitSetlist = 1;
            SET @ReturnDesc = N'Pool szám hozzáadva a setlisthez.';
            SET @ResultJson = (
                SELECT
                    @SessionId AS SessionId,
                    @StateVersion AS StateVersion,
                    @ChangedSetlistItemId AS SetlistItemId,
                    @APS_NewTrackId AS TrackId,
                    @APS_ResolvedCatId AS CatalogTrackId,
                    @APS_ResolvedPoolId AS PoolItemId,
                    @APS_SortOrder AS SortOrder,
                    @APS_SourceType AS SourceType,
                    @APS_LocalPath AS LocalFilePath,
                    @APS_MediaBlobUrl AS MediaBlobUrl,
                    @APS_ResolvedYt AS YouTubeVideoId
                FOR JSON PATH, WITHOUT_ARRAY_WRAPPER, INCLUDE_NULL_VALUES
            );
        END

        -- =====================================================================
        -- 22. Ap.AddCatalogToSetlist (DJ — Phase A shortcut, emits Ap.Setlist)
        -- =====================================================================
        ELSE IF @Action = N'Ap.AddCatalogToSetlist'
        BEGIN
            IF @SessionId IS NULL OR @SessionStatus = N'Ended'
            BEGIN
                ROLLBACK TRANSACTION;
                SELECT CAST(-1 AS INT) AS ReturnValue, N'Nincs nyitott afterparty szesszió.' AS ReturnDescription, CAST(NULL AS NVARCHAR(MAX)) AS ResultJson;
                RETURN;
            END

            DECLARE @ACS_CatalogTrackId BIGINT = TRY_CONVERT(BIGINT, JSON_VALUE(@Json, '$.Payload.CatalogTrackId'));
            DECLARE @ACS_SortOrder      INT = TRY_CONVERT(INT, JSON_VALUE(@Json, '$.Payload.SortOrder'));
            DECLARE @ACS_LockedRaw      NVARCHAR(16) = LOWER(LTRIM(RTRIM(JSON_VALUE(@Json, '$.Payload.Locked'))));
            DECLARE @ACS_Locked         BIT = CASE WHEN @ACS_LockedRaw IN (N'true', N'1') THEN 1 ELSE 0 END;

            IF @ACS_CatalogTrackId IS NULL OR @ACS_CatalogTrackId <= 0
            BEGIN
                ROLLBACK TRANSACTION;
                SELECT CAST(-1 AS INT) AS ReturnValue, N'CatalogTrackId megadása kötelező.' AS ReturnDescription, CAST(NULL AS NVARCHAR(MAX)) AS ResultJson;
                RETURN;
            END

            DECLARE @ACS_Artist     NVARCHAR(250) = NULL;
            DECLARE @ACS_Title      NVARCHAR(250) = NULL;
            DECLARE @ACS_EraLabel   NVARCHAR(50) = NULL;
            DECLARE @ACS_GenreLabel NVARCHAR(100) = NULL;

            SELECT TOP 1
                @ACS_Artist     = ct.Artist,
                @ACS_Title      = ct.Title,
                @ACS_EraLabel   = LEFT(COALESCE(e.LabelHu, ct.EraCode), 50),
                @ACS_GenreLabel = LEFT(COALESCE(g.LabelHu, ct.GenreCode), 100)
            FROM [AP].[CatalogTracks] ct
            LEFT JOIN [AP].[CatalogEras] e ON e.Code = ct.EraCode
            LEFT JOIN [AP].[CatalogGenres] g ON g.Code = ct.GenreCode
            WHERE ct.Id = @ACS_CatalogTrackId
              AND ct.ActiveFlg = 1;

            IF @ACS_Title IS NULL
            BEGIN
                ROLLBACK TRANSACTION;
                SELECT CAST(-404 AS INT) AS ReturnValue, N'A kiválasztott katalógusszám nem található.' AS ReturnDescription, CAST(NULL AS NVARCHAR(MAX)) AS ResultJson;
                RETURN;
            END

            DECLARE @ACS_MediaBlobUrl NVARCHAR(512) = NULL;
            IF COL_LENGTH(N'AP.CatalogTracks', N'MediaBlobUrl') IS NOT NULL
            BEGIN
                EXEC sp_executesql
                    N'SELECT @MediaOut = NULLIF(LTRIM(RTRIM(MediaBlobUrl)), N'''') FROM [AP].[CatalogTracks] WHERE Id = @CatId;',
                    N'@CatId BIGINT, @MediaOut NVARCHAR(512) OUTPUT',
                    @CatId = @ACS_CatalogTrackId,
                    @MediaOut = @ACS_MediaBlobUrl OUTPUT;
            END

            DECLARE @ACS_CachedYt NVARCHAR(32) = NULL;
            IF COL_LENGTH(N'AP.CatalogTracks', N'YouTubeVideoId') IS NOT NULL
            BEGIN
                EXEC sp_executesql
                    N'SELECT @YtOut = NULLIF(LTRIM(RTRIM(YouTubeVideoId)), N'''') FROM [AP].[CatalogTracks] WHERE Id = @CatId;',
                    N'@CatId BIGINT, @YtOut NVARCHAR(32) OUTPUT',
                    @CatId = @ACS_CatalogTrackId,
                    @YtOut = @ACS_CachedYt OUTPUT;
            END

            DECLARE @ACS_PayloadYt  NVARCHAR(32) = NULLIF(LTRIM(RTRIM(LEFT(JSON_VALUE(@Json, '$.Payload.YouTubeVideoId'), 32))), N'');
            DECLARE @ACS_ResolvedYt NVARCHAR(32) = COALESCE(@ACS_PayloadYt, @ParsedYouTubeVideoId, @ACS_CachedYt);
            DECLARE @ACS_LocalPath  NVARCHAR(500) = CASE WHEN @ACS_MediaBlobUrl IS NOT NULL THEN LEFT(@ACS_MediaBlobUrl, 500) ELSE NULL END;
            DECLARE @ACS_SourceType NVARCHAR(20) = CASE
                WHEN @ACS_LocalPath IS NOT NULL THEN N'Local'
                WHEN @ACS_ResolvedYt IS NOT NULL THEN N'YouTube'
                ELSE N'Text'
            END;

            INSERT INTO [AP].[Tracks] (
                EventId, Title, Artist, Genre, Era, SourceType, LocalFilePath, YouTubeVideoId, CatalogTrackId, ActiveFlg, CreatedAt
            )
            VALUES (
                @EventID, @ACS_Title, @ACS_Artist, @ACS_GenreLabel, @ACS_EraLabel, @ACS_SourceType, @ACS_LocalPath, @ACS_ResolvedYt, @ACS_CatalogTrackId, 1, @Now
            );
            DECLARE @ACS_NewTrackId BIGINT = SCOPE_IDENTITY();

            IF @ACS_ResolvedYt IS NOT NULL
               AND @ACS_CachedYt IS NULL
               AND COL_LENGTH(N'AP.CatalogTracks', N'YouTubeVideoId') IS NOT NULL
            BEGIN
                EXEC sp_executesql
                    N'UPDATE [AP].[CatalogTracks] SET YouTubeVideoId = @Yt, UpdatedAt = @UpdAt WHERE Id = @CatId AND YouTubeVideoId IS NULL;',
                    N'@Yt NVARCHAR(32), @UpdAt DATETIMEOFFSET(0), @CatId BIGINT',
                    @Yt = @ACS_ResolvedYt,
                    @UpdAt = @Now,
                    @CatId = @ACS_CatalogTrackId;
            END

            IF @ACS_SortOrder IS NULL OR @ACS_SortOrder <= 0
            BEGIN
                SELECT @ACS_SortOrder = ISNULL(MAX(SortOrder), 0) + 1
                FROM [AP].[SetlistItems]
                WHERE SessionId = @SessionId;
            END
            ELSE
            BEGIN
                UPDATE [AP].[SetlistItems]
                SET SortOrder = SortOrder + 1,
                    UpdatedAt = @Now
                WHERE SessionId = @SessionId
                  AND SortOrder >= @ACS_SortOrder;
            END

            INSERT INTO [AP].[SetlistItems] (
                SessionId, TrackId, SortOrder, Status, LikeCount, DislikeCount, Locked, AcceptedFromWishId, CreatedAt, UpdatedAt
            )
            VALUES (
                @SessionId, @ACS_NewTrackId, @ACS_SortOrder, N'Queued', 0, 0, @ACS_Locked, NULL, @Now, @Now
            );
            SET @ChangedSetlistItemId = SCOPE_IDENTITY();

            UPDATE [AP].[AfterpartySessions] SET StateVersion = StateVersion + 1, UpdatedAt = @Now WHERE Id = @SessionId;
            SELECT @StateVersion = StateVersion FROM [AP].[AfterpartySessions] WHERE Id = @SessionId;

            SET @EmitSetlist = 1;
            SET @ReturnDesc = N'Katalógusszám hozzáadva a setlisthez.';
            SET @ResultJson = (
                SELECT
                    @SessionId AS SessionId,
                    @StateVersion AS StateVersion,
                    @ChangedSetlistItemId AS SetlistItemId,
                    @ACS_NewTrackId AS TrackId,
                    @ACS_CatalogTrackId AS CatalogTrackId,
                    @ACS_SortOrder AS SortOrder,
                    @ACS_SourceType AS SourceType,
                    @ACS_LocalPath AS LocalFilePath,
                    @ACS_MediaBlobUrl AS MediaBlobUrl,
                    @ACS_ResolvedYt AS YouTubeVideoId
                FOR JSON PATH, WITHOUT_ARRAY_WRAPPER, INCLUDE_NULL_VALUES
            );
        END
        ELSE
        BEGIN
            ROLLBACK TRANSACTION;
            SELECT CAST(-1 AS INT) AS ReturnValue, N'Ismeretlen Afterparty művelet: ' + @Action AS ReturnDescription, CAST(NULL AS NVARCHAR(MAX)) AS ResultJson;
            RETURN;
        END

        -- =====================================================================
        -- Build SignalR Outbox payloads (thick / versioned deltas to avoid GET storm)
        -- =====================================================================
        IF @EmitState = 1 AND @SessionId IS NOT NULL
        BEGIN
            DECLARE @SessionObjJson NVARCHAR(MAX) = (
                SELECT
                    s.Id, s.EventId, s.Status, s.AllowReactions, s.AllowWishes, s.AllowWishVotes,
                    s.MaxWishesPerUser, s.CrossfadeSeconds, s.StateVersion,
                    s.CreatedAt, s.StartedAt, s.EndedAt, s.UpdatedAt
                FROM [AP].[AfterpartySessions] s
                WHERE s.Id = @SessionId
                FOR JSON PATH, WITHOUT_ARRAY_WRAPPER, INCLUDE_NULL_VALUES
            );

            DECLARE @StatePayload NVARCHAR(MAX) = (
                SELECT
                    @Action AS Action,
                    @EventID AS EventID,
                    @SessionId AS SessionId,
                    @StateVersion AS StateVersion,
                    JSON_QUERY(@SessionObjJson) AS Session
                FOR JSON PATH, WITHOUT_ARRAY_WRAPPER, INCLUDE_NULL_VALUES
            );

            INSERT INTO @Outbox (TargetGroup, EventName, PayloadJson) VALUES
                (@GrpDJ,       N'Ap.State', @StatePayload),
                (@GrpAudience, N'Ap.State', @StatePayload),
                (@GrpDisplay,  N'Ap.State', @StatePayload);
        END

        IF @EmitSetlist = 1 AND @SessionId IS NOT NULL
        BEGIN
            DECLARE @NowPlayingJson NVARCHAR(MAX) = (
                SELECT TOP 1
                    si.Id, si.SessionId, si.TrackId, si.SortOrder, si.Status,
                    si.LikeCount, si.DislikeCount, si.Locked, si.AcceptedFromWishId,
                    si.StartedAt, si.PlayedAt, si.CreatedAt,
                    t.Title, t.Artist, t.Bpm, t.Genre, t.Era, t.EnergyScore,
                    t.SourceType, t.LocalFilePath, t.SpotifyTrackId, t.YouTubeVideoId, t.DurationSeconds,
                    w.LikeCount AS WishLikeCount,
                    w.DislikeCount AS WishDislikeCount,
                    CASE WHEN w.Id IS NOT NULL THEN (w.LikeCount - w.DislikeCount) ELSE NULL END AS WishScore,
                    CASE WHEN w.Id IS NOT NULL THEN (w.LikeCount - w.DislikeCount) ELSE NULL END AS WishVoteCount
                FROM [AP].[SetlistItems] si
                INNER JOIN [AP].[Tracks] t ON t.Id = si.TrackId
                LEFT JOIN [AP].[Wishes] w ON w.Id = si.AcceptedFromWishId
                WHERE si.SessionId = @SessionId AND si.Status = N'Playing'
                FOR JSON PATH, WITHOUT_ARRAY_WRAPPER, INCLUDE_NULL_VALUES
            );

            DECLARE @NextUpJson NVARCHAR(MAX) = (
                SELECT TOP 1
                    si.Id, si.SessionId, si.TrackId, si.SortOrder, si.Status,
                    si.LikeCount, si.DislikeCount, si.Locked, si.AcceptedFromWishId,
                    si.StartedAt, si.PlayedAt, si.CreatedAt,
                    t.Title, t.Artist, t.Bpm, t.Genre, t.Era, t.EnergyScore,
                    t.SourceType, t.LocalFilePath, t.SpotifyTrackId, t.YouTubeVideoId, t.DurationSeconds,
                    w.LikeCount AS WishLikeCount,
                    w.DislikeCount AS WishDislikeCount,
                    CASE WHEN w.Id IS NOT NULL THEN (w.LikeCount - w.DislikeCount) ELSE NULL END AS WishScore,
                    CASE WHEN w.Id IS NOT NULL THEN (w.LikeCount - w.DislikeCount) ELSE NULL END AS WishVoteCount
                FROM [AP].[SetlistItems] si
                INNER JOIN [AP].[Tracks] t ON t.Id = si.TrackId
                LEFT JOIN [AP].[Wishes] w ON w.Id = si.AcceptedFromWishId
                WHERE si.SessionId = @SessionId AND si.Status = N'Queued'
                ORDER BY si.SortOrder ASC, si.Id ASC
                FOR JSON PATH, WITHOUT_ARRAY_WRAPPER, INCLUDE_NULL_VALUES
            );

            DECLARE @SetlistArrJson NVARCHAR(MAX) = ISNULL((
                SELECT
                    si.Id, si.SessionId, si.TrackId, si.SortOrder, si.Status,
                    si.LikeCount, si.DislikeCount, si.Locked, si.AcceptedFromWishId,
                    si.StartedAt, si.PlayedAt, si.CreatedAt,
                    t.Title, t.Artist, t.Bpm, t.Genre, t.Era, t.EnergyScore,
                    t.SourceType, t.LocalFilePath, t.SpotifyTrackId, t.YouTubeVideoId, t.DurationSeconds,
                    w.LikeCount AS WishLikeCount,
                    w.DislikeCount AS WishDislikeCount,
                    CASE WHEN w.Id IS NOT NULL THEN (w.LikeCount - w.DislikeCount) ELSE NULL END AS WishScore,
                    CASE WHEN w.Id IS NOT NULL THEN (w.LikeCount - w.DislikeCount) ELSE NULL END AS WishVoteCount
                FROM [AP].[SetlistItems] si
                INNER JOIN [AP].[Tracks] t ON t.Id = si.TrackId
                LEFT JOIN [AP].[Wishes] w ON w.Id = si.AcceptedFromWishId
                WHERE si.SessionId = @SessionId
                  AND si.Status IN (N'Playing', N'Queued', N'Held')
                ORDER BY
                    CASE WHEN si.Status = N'Playing' THEN 0 ELSE 1 END,
                    si.SortOrder ASC,
                    si.Id ASC
                FOR JSON PATH, INCLUDE_NULL_VALUES
            ), N'[]');

            DECLARE @RecentArrJson NVARCHAR(MAX) = ISNULL((
                SELECT
                    si.Id, si.SessionId, si.TrackId, si.SortOrder, si.Status,
                    si.LikeCount, si.DislikeCount, si.Locked, si.AcceptedFromWishId,
                    si.StartedAt, si.PlayedAt, si.CreatedAt,
                    t.Title, t.Artist, t.Bpm, t.Genre, t.Era, t.EnergyScore,
                    t.SourceType, t.LocalFilePath, t.SpotifyTrackId, t.YouTubeVideoId, t.DurationSeconds
                FROM [AP].[SetlistItems] si
                INNER JOIN [AP].[Tracks] t ON t.Id = si.TrackId
                WHERE si.SessionId = @SessionId
                  AND si.Status IN (N'Played', N'Skipped')
                ORDER BY COALESCE(si.PlayedAt, si.UpdatedAt) DESC, si.SortOrder DESC, si.Id DESC
                FOR JSON PATH, INCLUDE_NULL_VALUES
            ), N'[]');

            DECLARE @SetlistPayload NVARCHAR(MAX) = (
                SELECT
                    @Action AS Action,
                    @EventID AS EventID,
                    @SessionId AS SessionId,
                    @StateVersion AS StateVersion,
                    @ChangedSetlistItemId AS ChangedSetlistItemId,
                    JSON_QUERY(@NowPlayingJson) AS NowPlaying,
                    JSON_QUERY(@NextUpJson) AS NextUp,
                    JSON_QUERY(@SetlistArrJson) AS Setlist,
                    JSON_QUERY(@RecentArrJson) AS RecentlyPlayed
                FOR JSON PATH, WITHOUT_ARRAY_WRAPPER, INCLUDE_NULL_VALUES
            );

            INSERT INTO @Outbox (TargetGroup, EventName, PayloadJson) VALUES
                (@GrpDJ,       N'Ap.Setlist', @SetlistPayload),
                (@GrpAudience, N'Ap.Setlist', @SetlistPayload),
                (@GrpDisplay,  N'Ap.Setlist', @SetlistPayload);
        END

        IF @EmitWish = 1 AND @ChangedWishId IS NOT NULL
        BEGIN
            DECLARE @WishObjJson NVARCHAR(MAX) = (
                SELECT
                    w.Id, w.SessionId, w.TrackId,
                    COALESCE(w.CatalogTrackId, t.CatalogTrackId) AS CatalogTrackId,
                    w.RawQuery, w.SourceType,
                    w.SpotifyTrackId, w.YouTubeVideoId, w.RequestedByUserId, w.RequestedByName,
                    w.Status, w.LikeCount, w.DislikeCount,
                    (w.LikeCount - w.DislikeCount) AS Score,
                    (w.LikeCount - w.DislikeCount) AS VoteCount,
                    w.ResolvedSetlistItemId,
                    si.Status AS ResolvedSetlistStatus,
                    w.CreatedAt,
                    COALESCE(t.Title, w.Title) AS TrackTitle,
                    COALESCE(t.Artist, w.Artist) AS TrackArtist,
                    t.Bpm AS TrackBpm, t.Genre AS TrackGenre, t.Era AS TrackEra, t.EnergyScore AS TrackEnergyScore,
                    CAST(CASE
                        WHEN w.Status = N'Pending' THEN 1
                        WHEN w.Status = N'Accepted' AND (si.Id IS NULL OR si.Status IN (N'Queued', N'Held')) THEN 1
                        ELSE 0
                    END AS BIT) AS CanVote
                FROM [AP].[Wishes] w
                LEFT JOIN [AP].[Tracks] t ON t.Id = w.TrackId
                LEFT JOIN [AP].[SetlistItems] si ON si.Id = w.ResolvedSetlistItemId
                WHERE w.Id = @ChangedWishId
                FOR JSON PATH, WITHOUT_ARRAY_WRAPPER, INCLUDE_NULL_VALUES
            );

            DECLARE @WishPayload NVARCHAR(MAX) = (
                SELECT
                    @Action AS Action,
                    @EventID AS EventID,
                    @SessionId AS SessionId,
                    @StateVersion AS StateVersion,
                    @WishChangeType AS ChangeType,
                    JSON_QUERY(@WishObjJson) AS Wish
                FOR JSON PATH, WITHOUT_ARRAY_WRAPPER, INCLUDE_NULL_VALUES
            );

            INSERT INTO @Outbox (TargetGroup, EventName, PayloadJson) VALUES
                (@GrpDJ,       N'Ap.Wish', @WishPayload),
                (@GrpAudience, N'Ap.Wish', @WishPayload),
                (@GrpDisplay,  N'Ap.Wish', @WishPayload);
        END

        IF @EmitReaction = 1 AND @ChangedSetlistItemId IS NOT NULL
        BEGIN
            DECLARE @ReactionPayload NVARCHAR(MAX) = (
                SELECT
                    @Action AS Action,
                    @EventID AS EventID,
                    @SessionId AS SessionId,
                    @StateVersion AS StateVersion,
                    @ChangedSetlistItemId AS SetlistItemId,
                    @ReactionLikeCount AS LikeCount,
                    @ReactionDislikeCount AS DislikeCount
                FOR JSON PATH, WITHOUT_ARRAY_WRAPPER
            );

            INSERT INTO @Outbox (TargetGroup, EventName, PayloadJson) VALUES
                (@GrpDJ,       N'Ap.Reaction', @ReactionPayload),
                (@GrpAudience, N'Ap.Reaction', @ReactionPayload),
                (@GrpDisplay,  N'Ap.Reaction', @ReactionPayload);
        END

        COMMIT TRANSACTION;

        -- RS1: API response
        SELECT CAST(1 AS INT) AS ReturnValue, @ReturnDesc AS ReturnDescription, @ResultJson AS ResultJson;

        -- RS2: SignalR Service Bus Outbox
        SELECT TargetGroup, EventName, PayloadJson FROM @Outbox;
    END TRY
    BEGIN CATCH
        IF @@TRANCOUNT > 0 ROLLBACK TRANSACTION;

        IF ERROR_NUMBER() IN (2601, 2627)
        BEGIN
            SELECT CAST(-1 AS INT) AS ReturnValue,
                   N'Ütköző vagy duplikált adat — próbáld újra!' AS ReturnDescription,
                   CAST(NULL AS NVARCHAR(MAX)) AS ResultJson;
            RETURN;
        END

        SELECT CAST(-1 AS INT) AS ReturnValue,
               ERROR_MESSAGE() AS ReturnDescription,
               CAST(NULL AS NVARCHAR(MAX)) AS ResultJson;
    END CATCH
END
GO
