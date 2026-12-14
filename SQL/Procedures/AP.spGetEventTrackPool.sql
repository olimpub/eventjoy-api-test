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
