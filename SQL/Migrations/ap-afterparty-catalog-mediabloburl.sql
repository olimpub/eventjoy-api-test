/*
  EventJoy — Afterparty Step 1 (MP3 catalog blob PRIMARY playback):
  AP.CatalogTracks.MediaBlobUrl NVARCHAR(512) + SP frissítések.
  HTTP & SignalR szerződés: docs/api-contracts.md.
  Cél adatbázisok: eventjoy-apptest és eventjoy-test (mindig párosan, lásd scripts/apply-ap-sql-dual-env.ps1).

  Idempotens migrációs szkript: többször is biztonságosan futtatható.
  Tartalom:
    - Módosítás: AP.CatalogTracks.MediaBlobUrl NVARCHAR(512) NULL (idempotens COL_LENGTH ellenőrzéssel)
    - Eljárás frissítése: AP.spSearchCatalog (MediaBlobUrl visszaadása)
    - Eljárás frissítése: AP.spGetEventTrackPool (MediaBlobUrl visszaadása)
    - Eljárás frissítése: AP.spChangeAfterparty (Ap.AddPoolToSetlist / Ap.AddCatalogToSetlist MediaBlobUrl -> Local elsődleges lejátszás + /ap-media/catalog/ blob URL keményítés)

  Tükörfájl forrása:
    C:\Dev\VsCode\EventJoy.Api\SQL\Tables\AP.CatalogTracks.sql
    C:\Dev\VsCode\EventJoy.Api\SQL\Procedures\AP.spSearchCatalog.sql
    C:\Dev\VsCode\EventJoy.Api\SQL\Procedures\AP.spGetEventTrackPool.sql
    C:\Dev\VsCode\EventJoy.Api\SQL\Procedures\AP.spChangeAfterparty.sql
*/
SET ANSI_NULLS ON;
SET QUOTED_IDENTIFIER ON;
GO

IF NOT EXISTS (SELECT 1 FROM sys.schemas WHERE name = N'AP')
    EXEC(N'CREATE SCHEMA [AP]');
GO

-- =============================================================================
-- AP.CatalogTracks (MediaBlobUrl column)
-- =============================================================================
IF OBJECT_ID(N'[AP].[CatalogTracks]', N'U') IS NOT NULL
   AND COL_LENGTH(N'AP.CatalogTracks', N'MediaBlobUrl') IS NULL
BEGIN
    ALTER TABLE [AP].[CatalogTracks]
        ADD [MediaBlobUrl] NVARCHAR(512) NULL;
END
GO
-- =============================================================================
-- AP.spSearchCatalog.sql
-- =============================================================================
SET ANSI_NULLS ON;
SET QUOTED_IDENTIFIER ON;
GO

CREATE OR ALTER PROCEDURE [AP].[spSearchCatalog]
    @UserID      BIGINT,
    @IsSysadmin  BIT = 0,
    @EventID     BIGINT = NULL,
    @Query       NVARCHAR(200) = NULL,
    @EraCode     NVARCHAR(50) = NULL,
    @GenreCode   NVARCHAR(50) = NULL,
    @IsHungarian BIT = NULL,
    @Skip        INT = 0,
    @Take        INT = 50,
    @Sort        NVARCHAR(32) = NULL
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
                   CAST(0 AS INT) AS Total;
            RETURN;
        END
    END
    ELSE
    BEGIN
        SET @EventID = NULL;
    END

    -- Role check (@IsDJ same as Afterparty; Sysadmin also allowed)
    DECLARE @IsDJ BIT = CASE WHEN @IsSysadmin = 1 THEN 1 ELSE 0 END;

    IF @IsDJ = 0
    BEGIN
        IF @EventID IS NOT NULL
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
            LEFT JOIN [EJ].[tblEventRole] er ON eu.EventRoleID = er.id
            LEFT JOIN [EJ].[tblRole] r ON er.RoleID = r.id
            WHERE eu.EventID = @EventID
              AND eu.UserID = @UserID
              AND eu.ActiveFlg = 1;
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

    IF @IsDJ = 0
    BEGIN
        SELECT CAST(-403 AS INT) AS ReturnValue,
               N'Nincs DJ vagy szervezői jogosultságod a zenei katalógus megtekintéséhez.' AS ReturnDescription,
               CAST(0 AS INT) AS Total;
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

    -- RS1: Status + Total
    SELECT CAST(1 AS INT) AS ReturnValue,
           N'OK' AS ReturnDescription,
           @Total AS Total;

    -- RS2: Paged catalog items
    SELECT
        ct.Id,
        ct.Artist,
        ct.Title,
        ct.IsHungarian,
        ct.EraCode,
        e.LabelHu AS EraLabelHu,
        ct.GenreCode,
        g.LabelHu AS GenreLabelHu,
        ct.PopularityScore,
        ct.SourceFileName,
        NULLIF(LTRIM(RTRIM(ct.MediaBlobUrl)), N'') AS MediaBlobUrl,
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
END
GO

-- =============================================================================
-- AP.spGetEventTrackPool.sql
-- =============================================================================
SET ANSI_NULLS ON;
SET QUOTED_IDENTIFIER ON;
GO

CREATE OR ALTER PROCEDURE [AP].[spGetEventTrackPool]
    @EventID    BIGINT,
    @UserID     BIGINT,
    @IsSysadmin BIT = 0
AS
BEGIN
    SET NOCOUNT ON;

    IF NOT EXISTS (SELECT 1 FROM [EJ].[tblEvent] WHERE id = @EventID AND ActiveFlg = 1)
    BEGIN
        SELECT CAST(-404 AS INT) AS ReturnValue,
               N'Az esemény nem található.' AS ReturnDescription,
               CAST(NULL AS BIGINT) AS SessionId;
        RETURN;
    END

    DECLARE @IsDJ BIT = CASE WHEN @IsSysadmin = 1 THEN 1 ELSE 0 END;

    IF @IsDJ = 0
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
        LEFT JOIN [EJ].[tblEventRole] er ON eu.EventRoleID = er.id
        LEFT JOIN [EJ].[tblRole] r ON er.RoleID = r.id
        WHERE eu.EventID = @EventID
          AND eu.UserID = @UserID
          AND eu.ActiveFlg = 1;
    END

    IF @IsDJ = 0
    BEGIN
        SELECT CAST(-403 AS INT) AS ReturnValue,
               N'Nincs DJ vagy szervezői jogosultságod az esemény zenei pooljának megtekintéséhez.' AS ReturnDescription,
               CAST(NULL AS BIGINT) AS SessionId;
        RETURN;
    END

    DECLARE @SessionId BIGINT = NULL;
    SELECT TOP 1 @SessionId = s.Id
    FROM [AP].[AfterpartySessions] s
    WHERE s.EventId = @EventID
      AND s.Status IN (N'Draft', N'Active', N'Paused')
    ORDER BY s.Id DESC;

    -- RS1: Status
    SELECT CAST(1 AS INT) AS ReturnValue,
           N'OK' AS ReturnDescription,
           @SessionId AS SessionId;

    -- RS2: Ordered event pool items
    SELECT
        p.Id AS PoolId,
        ct.Id AS CatalogTrackId,
        ct.Artist,
        ct.Title,
        ct.IsHungarian,
        ct.EraCode,
        e.LabelHu AS EraLabelHu,
        ct.GenreCode,
        g.LabelHu AS GenreLabelHu,
        ct.PopularityScore,
        ct.SourceFileName,
        NULLIF(LTRIM(RTRIM(ct.MediaBlobUrl)), N'') AS MediaBlobUrl,
        p.SortOrder,
        p.Notes,
        p.CreatedAt,
        CAST(CASE
            WHEN @SessionId IS NOT NULL AND EXISTS (
                SELECT 1
                FROM [AP].[SetlistItems] si
                INNER JOIN [AP].[Tracks] t ON t.Id = si.TrackId
                WHERE si.SessionId = @SessionId
                  AND si.Status IN (N'Playing', N'Queued', N'Held', N'Played')
                  AND t.CatalogTrackId = ct.Id
            ) THEN 1
            ELSE 0
        END AS BIT) AS InSetlist
    FROM [AP].[EventTrackPool] p
    INNER JOIN [AP].[CatalogTracks] ct ON ct.Id = p.CatalogTrackId
    LEFT JOIN [AP].[CatalogEras] e ON e.Code = ct.EraCode
    LEFT JOIN [AP].[CatalogGenres] g ON g.Code = ct.GenreCode
    WHERE p.EventId = @EventID
      AND ct.ActiveFlg = 1
    ORDER BY p.SortOrder ASC, p.Id ASC;
END
GO

-- =============================================================================
-- AP.spChangeAfterparty.sql
-- =============================================================================
SET ANSI_NULLS ON;
SET QUOTED_IDENTIFIER ON;
GO

CREATE OR ALTER PROCEDURE [AP].[spChangeAfterparty]
    @EventID              BIGINT,
    @UserID               BIGINT,
    @DeviceKey            NVARCHAR(128) = NULL,
    @Action               NVARCHAR(100),
    @Json                 NVARCHAR(MAX),
    @ParsedSourceType     NVARCHAR(20) = NULL,
    @ParsedSpotifyTrackId NVARCHAR(64) = NULL,
    @ParsedYouTubeVideoId NVARCHAR(32) = NULL,
    @AllowedBlobBaseUrl   NVARCHAR(500) = NULL,
    @IsSysadmin           BIT = 0
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;

    DECLARE @Now DATETIMEOFFSET(0) = SYSDATETIMEOFFSET();
    SET @DeviceKey = NULLIF(LOWER(LTRIM(RTRIM(@DeviceKey))), N'');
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

    -- Role & membership check (consistent with OP.spChangeGame + SignalREndpoints)
    DECLARE @IsDJ BIT = 0;
    DECLARE @CallerEventUserID BIGINT = NULL;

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

    DECLARE @IsAudienceAction BIT = CASE
        WHEN @Action IN (N'Ap.SetReaction', N'Ap.SubmitWish', N'Ap.ToggleWishVote') THEN 1
        ELSE 0
    END;

    IF @IsAudienceAction = 0 AND @IsDJ = 0 AND NOT (@IsSysadmin = 1 AND @Action = N'Ap.ImportCatalog')
    BEGIN
        SELECT CAST(-403 AS INT) AS ReturnValue,
               N'Nincs DJ vagy szervezői jogosultságod ehhez a művelethez.' AS ReturnDescription,
               CAST(NULL AS NVARCHAR(MAX)) AS ResultJson;
        RETURN;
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

            DECLARE @AW_Status      NVARCHAR(20) = NULL;
            DECLARE @AW_TrackId     BIGINT = NULL;
            DECLARE @AW_RawQuery    NVARCHAR(500) = NULL;
            DECLARE @AW_SourceType  NVARCHAR(20) = NULL;
            DECLARE @AW_SpotifyId   NVARCHAR(64) = NULL;
            DECLARE @AW_YouTubeId   NVARCHAR(32) = NULL;

            SELECT
                @AW_Status     = w.Status,
                @AW_TrackId    = w.TrackId,
                @AW_RawQuery   = w.RawQuery,
                @AW_SourceType = w.SourceType,
                @AW_SpotifyId  = w.SpotifyTrackId,
                @AW_YouTubeId  = w.YouTubeVideoId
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
                -- Auto-create catalog track from wish query / DJ overrides
                DECLARE @DerivedArtist NVARCHAR(250) = N'';
                DECLARE @DerivedTitle  NVARCHAR(250) = LEFT(@AW_RawQuery, 250);
                DECLARE @SepPos INT = CHARINDEX(N' - ', @AW_RawQuery);
                IF @SepPos = 0 SET @SepPos = CHARINDEX(N' – ', @AW_RawQuery);
                IF @SepPos = 0 SET @SepPos = CHARINDEX(N' — ', @AW_RawQuery);

                IF @AW_TitleIn IS NULL AND @AW_ArtistIn IS NULL AND @SepPos > 1 AND @AW_SourceType = N'Text'
                BEGIN
                    SET @DerivedArtist = LTRIM(RTRIM(LEFT(@AW_RawQuery, @SepPos - 1)));
                    SET @DerivedTitle  = LTRIM(RTRIM(SUBSTRING(@AW_RawQuery, @SepPos + 3, 250)));
                    IF @DerivedTitle = N'' SET @DerivedTitle = LEFT(@AW_RawQuery, 250);
                END

                INSERT INTO [AP].[Tracks] (
                    EventId, Title, Artist, SourceType, LocalFilePath, SpotifyTrackId, YouTubeVideoId, ActiveFlg, CreatedAt
                )
                VALUES (
                    @EventID,
                    COALESCE(@AW_TitleIn, @DerivedTitle),
                    COALESCE(@AW_ArtistIn, @DerivedArtist),
                    CASE WHEN @AW_LocalPathIn IS NOT NULL THEN N'Local' ELSE @AW_SourceType END,
                    @AW_LocalPathIn,
                    @AW_SpotifyId,
                    @AW_YouTubeId,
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

            DECLARE @SW_RawQuery NVARCHAR(500) = NULLIF(LTRIM(RTRIM(COALESCE(
                JSON_VALUE(@Json, '$.Payload.Query'),
                JSON_VALUE(@Json, '$.Payload.RawQuery'),
                JSON_VALUE(@Json, '$.Payload.Url')
            ))), N'');

            IF @SW_RawQuery IS NULL OR LEN(@SW_RawQuery) < 2
            BEGIN
                ROLLBACK TRANSACTION;
                SELECT CAST(-1 AS INT) AS ReturnValue, N'Adj meg egy számcímet ("Előadó - Cím") vagy Spotify/YouTube linket!' AS ReturnDescription, CAST(NULL AS NVARCHAR(MAX)) AS ResultJson;
                RETURN;
            END

            DECLARE @SW_SourceType  NVARCHAR(20) = ISNULL(@ParsedSourceType, N'Text');
            DECLARE @SW_SpotifyId   NVARCHAR(64) = @ParsedSpotifyTrackId;
            DECLARE @SW_YouTubeId   NVARCHAR(32) = @ParsedYouTubeVideoId;
            DECLARE @SW_TrackId     BIGINT = NULL;

            -- Duplicate open wish check (same SpotifyTrackId or YouTubeVideoId in Pending or Accepted-not-yet-played)
            DECLARE @DuplicateWishId BIGINT = NULL;
            IF @SW_SpotifyId IS NOT NULL
            BEGIN
                SELECT TOP 1 @DuplicateWishId = w.Id
                FROM [AP].[Wishes] w
                LEFT JOIN [AP].[SetlistItems] si ON si.Id = w.ResolvedSetlistItemId
                WHERE w.SessionId = @SessionId
                  AND w.SpotifyTrackId = @SW_SpotifyId
                  AND (
                      w.Status = N'Pending'
                      OR (w.Status = N'Accepted' AND (si.Id IS NULL OR si.Status IN (N'Queued', N'Playing', N'Held')))
                  );

                IF @DuplicateWishId IS NOT NULL
                BEGIN
                    ROLLBACK TRANSACTION;
                    SELECT CAST(-409 AS INT) AS ReturnValue,
                           N'Ez a Spotify szám már szerepel a nyitott kívánságok között — szavazz rá inkább!' AS ReturnDescription,
                           (SELECT @DuplicateWishId AS ExistingWishId FOR JSON PATH, WITHOUT_ARRAY_WRAPPER) AS ResultJson;
                    RETURN;
                END
            END

            IF @SW_YouTubeId IS NOT NULL
            BEGIN
                SELECT TOP 1 @DuplicateWishId = w.Id
                FROM [AP].[Wishes] w
                LEFT JOIN [AP].[SetlistItems] si ON si.Id = w.ResolvedSetlistItemId
                WHERE w.SessionId = @SessionId
                  AND w.YouTubeVideoId = @SW_YouTubeId
                  AND (
                      w.Status = N'Pending'
                      OR (w.Status = N'Accepted' AND (si.Id IS NULL OR si.Status IN (N'Queued', N'Playing', N'Held')))
                  );

                IF @DuplicateWishId IS NOT NULL
                BEGIN
                    ROLLBACK TRANSACTION;
                    SELECT CAST(-409 AS INT) AS ReturnValue,
                           N'Ez a YouTube szám már szerepel a nyitott kívánságok között — szavazz rá inkább!' AS ReturnDescription,
                           (SELECT @DuplicateWishId AS ExistingWishId FOR JSON PATH, WITHOUT_ARRAY_WRAPPER) AS ResultJson;
                    RETURN;
                END
            END

            -- Enforce MaxWishesPerUser (0 = unlimited)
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
                           CAST(NULL AS NVARCHAR(MAX)) AS ResultJson;
                    RETURN;
                END
            END

            -- Catalog matching (no external Spotify/YouTube API in phase 1)
            IF @SW_SpotifyId IS NOT NULL
            BEGIN
                SELECT TOP 1 @SW_TrackId = t.Id
                FROM [AP].[Tracks] t
                WHERE t.ActiveFlg = 1 AND t.SpotifyTrackId = @SW_SpotifyId AND (t.EventId = @EventID OR t.EventId IS NULL)
                ORDER BY CASE WHEN t.EventId = @EventID THEN 0 ELSE 1 END, t.Id ASC;
            END
            ELSE IF @SW_YouTubeId IS NOT NULL
            BEGIN
                SELECT TOP 1 @SW_TrackId = t.Id
                FROM [AP].[Tracks] t
                WHERE t.ActiveFlg = 1 AND t.YouTubeVideoId = @SW_YouTubeId AND (t.EventId = @EventID OR t.EventId IS NULL)
                ORDER BY CASE WHEN t.EventId = @EventID THEN 0 ELSE 1 END, t.Id ASC;
            END
            ELSE
            BEGIN
                DECLARE @QArtist NVARCHAR(250) = NULL;
                DECLARE @QTitle  NVARCHAR(250) = NULL;
                DECLARE @DashPos INT = CHARINDEX(N' - ', @SW_RawQuery);
                IF @DashPos = 0 SET @DashPos = CHARINDEX(N' – ', @SW_RawQuery);
                IF @DashPos = 0 SET @DashPos = CHARINDEX(N' — ', @SW_RawQuery);

                IF @DashPos > 1
                BEGIN
                    SET @QArtist = NULLIF(LTRIM(RTRIM(LEFT(@SW_RawQuery, @DashPos - 1))), N'');
                    SET @QTitle  = NULLIF(LTRIM(RTRIM(SUBSTRING(@SW_RawQuery, @DashPos + 3, 250))), N'');
                END

                DECLARE @MatchedSource NVARCHAR(20) = NULL;
                DECLARE @MatchedSpotify NVARCHAR(64) = NULL;
                DECLARE @MatchedYouTube NVARCHAR(32) = NULL;

                SELECT TOP 1
                    @SW_TrackId     = t.Id,
                    @MatchedSource  = t.SourceType,
                    @MatchedSpotify = t.SpotifyTrackId,
                    @MatchedYouTube = t.YouTubeVideoId
                FROM [AP].[Tracks] t
                WHERE t.ActiveFlg = 1
                  AND (t.EventId = @EventID OR t.EventId IS NULL)
                  AND (
                      LOWER(t.Artist + N' - ' + t.Title) = LOWER(@SW_RawQuery)
                      OR LOWER(t.Title + N' - ' + t.Artist) = LOWER(@SW_RawQuery)
                      OR LOWER(t.Title) = LOWER(@SW_RawQuery)
                      OR (@QArtist IS NOT NULL AND @QTitle IS NOT NULL AND t.Artist LIKE N'%' + @QArtist + N'%' AND t.Title LIKE N'%' + @QTitle + N'%')
                      OR t.Title LIKE N'%' + @SW_RawQuery + N'%'
                      OR (t.Artist + N' - ' + t.Title) LIKE N'%' + @SW_RawQuery + N'%'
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
                    SET @SW_SourceType = ISNULL(@MatchedSource, N'Local');
                    SET @SW_SpotifyId  = COALESCE(@SW_SpotifyId, @MatchedSpotify);
                    SET @SW_YouTubeId  = COALESCE(@SW_YouTubeId, @MatchedYouTube);
                END
            END

            DECLARE @CallerName NVARCHAR(150) = NULL;
            SELECT TOP 1
                @CallerName = COALESCE(
                    NULLIF(LTRIM(RTRIM(u.Nickname)), N''),
                    NULLIF(LTRIM(RTRIM(CONCAT(ISNULL(u.FirstName, N''), N' ', ISNULL(u.LastName, N'')))), N'')
                )
            FROM [EJ].[tblUser] u
            WHERE u.id = @UserID;

            INSERT INTO [AP].[Wishes] (
                SessionId, TrackId, RawQuery, SourceType, SpotifyTrackId, YouTubeVideoId,
                RequestedByUserId, RequestedByDeviceKey, RequestedByName,
                Status, VoteCount, ResolvedSetlistItemId, CreatedAt, UpdatedAt
            )
            VALUES (
                @SessionId, @SW_TrackId, @SW_RawQuery, @SW_SourceType, @SW_SpotifyId, @SW_YouTubeId,
                @UserID, @DeviceKey, @CallerName,
                N'Pending', 0, NULL, @Now, @Now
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
                        w.Id, w.SessionId, w.TrackId, w.RawQuery, w.SourceType,
                        w.SpotifyTrackId, w.YouTubeVideoId, w.RequestedByUserId, w.RequestedByName,
                        w.Status, w.VoteCount, w.ResolvedSetlistItemId, w.CreatedAt,
                        t.Title AS TrackTitle, t.Artist AS TrackArtist,
                        CAST(0 AS BIT) AS MyVote, CAST(1 AS BIT) AS CanVote
                    FROM [AP].[Wishes] w
                    LEFT JOIN [AP].[Tracks] t ON t.Id = w.TrackId
                    WHERE w.Id = @ChangedWishId
                    FOR JSON PATH, WITHOUT_ARRAY_WRAPPER, INCLUDE_NULL_VALUES
                ) + N'}';
        END

        -- =====================================================================
        -- 16. Ap.ToggleWishVote (Audience)
        -- =====================================================================
        ELSE IF @Action = N'Ap.ToggleWishVote'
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

            DECLARE @ExistingVoteId BIGINT = NULL;
            DECLARE @NewMyVote BIT = 0;

            SELECT TOP 1 @ExistingVoteId = wv.Id
            FROM [AP].[WishVotes] wv WITH (UPDLOCK, HOLDLOCK)
            WHERE wv.WishId = @WV_WishId
              AND (
                  (@UserID IS NOT NULL AND wv.UserId = @UserID)
                  OR (@DeviceKey IS NOT NULL AND wv.DeviceKey = @DeviceKey)
              );

            IF @ExistingVoteId IS NOT NULL
            BEGIN
                DELETE FROM [AP].[WishVotes] WHERE Id = @ExistingVoteId;
                SET @NewMyVote = 0;
                SET @ReturnDesc = N'Szavazat visszavonva.';
            END
            ELSE
            BEGIN
                INSERT INTO [AP].[WishVotes] (WishId, UserId, DeviceKey, CreatedAt)
                VALUES (@WV_WishId, @UserID, @DeviceKey, @Now);
                SET @NewMyVote = 1;
                SET @ReturnDesc = N'Szavazat rögzítve.';
            END

            DECLARE @NewVoteCount INT = 0;
            SELECT @NewVoteCount = COUNT(*) FROM [AP].[WishVotes] WHERE WishId = @WV_WishId;

            UPDATE [AP].[Wishes]
            SET VoteCount = @NewVoteCount,
                UpdatedAt = @Now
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
                    @NewVoteCount AS VoteCount,
                    @NewMyVote AS MyVote
                FOR JSON PATH, WITHOUT_ARRAY_WRAPPER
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
                    w.VoteCount AS WishVoteCount
                FROM [AP].[SetlistItems] si
                INNER JOIN [AP].[Tracks] t ON t.Id = si.TrackId
                LEFT JOIN [AP].[Wishes] w ON w.Id = si.AcceptedFromWishId
                WHERE si.SessionId = @SessionId AND si.Status = N'Playing'
                FOR JSON PATH, WITHOUT_ARRAY_WRAPPER, INCLUDE_NULL_VALUES
            );

            DECLARE @SetlistArrJson NVARCHAR(MAX) = ISNULL((
                SELECT
                    si.Id, si.SessionId, si.TrackId, si.SortOrder, si.Status,
                    si.LikeCount, si.DislikeCount, si.Locked, si.AcceptedFromWishId,
                    si.StartedAt, si.PlayedAt, si.CreatedAt,
                    t.Title, t.Artist, t.Bpm, t.Genre, t.Era, t.EnergyScore,
                    t.SourceType, t.LocalFilePath, t.SpotifyTrackId, t.YouTubeVideoId, t.DurationSeconds,
                    w.VoteCount AS WishVoteCount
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
                    w.Id, w.SessionId, w.TrackId, w.RawQuery, w.SourceType,
                    w.SpotifyTrackId, w.YouTubeVideoId, w.RequestedByUserId, w.RequestedByName,
                    w.Status, w.VoteCount, w.ResolvedSetlistItemId,
                    si.Status AS ResolvedSetlistStatus,
                    w.CreatedAt,
                    t.Title AS TrackTitle, t.Artist AS TrackArtist,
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
