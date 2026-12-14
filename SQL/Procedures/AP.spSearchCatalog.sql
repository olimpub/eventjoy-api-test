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
        NormFlat        NVARCHAR(520) NULL,
        NormTitle       NVARCHAR(250) NULL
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
        CatalogTrackId    BIGINT NULL,
        YouTubeVideoId    NVARCHAR(32) NULL,
        NormKey           NVARCHAR(520) NULL,
        NormFlat          NVARCHAR(520) NULL,
        ArtistlessTitle   NVARCHAR(250) NULL
    );

    IF @OpenSessionId IS NOT NULL
    BEGIN
        UPDATE p
        SET NormKey    = [AP].[fnNormalizeTrackKey](p.Artist, p.Title),
            NormRevKey = [AP].[fnNormalizeTrackKey](p.Title, p.Artist),
            NormFlat   = [AP].[fnNormalizeText](p.Artist + N' ' + p.Title),
            NormTitle  = [AP].[fnNormalizeText](p.Title)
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

        INSERT INTO @WishKeys (CatalogTrackId, YouTubeVideoId, NormKey, NormFlat, ArtistlessTitle)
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
            ),
            CASE
                WHEN NULLIF(LTRIM(RTRIM(ISNULL(COALESCE(t.Artist, w.Artist), N''))), N'') IS NULL
                THEN NULLIF([AP].[fnNormalizeText](COALESCE(t.Title, w.Title)), N'')
                ELSE NULL
            END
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
                   OR (LEN(ISNULL(p.NormTitle, N'')) >= 4 AND wk.ArtistlessTitle = p.NormTitle)
            ) THEN N'Wishlist'
            ELSE CAST(NULL AS NVARCHAR(20))
        END AS AlreadyOn
    FROM @Page p
    ORDER BY p.RowNum ASC;
END
GO
