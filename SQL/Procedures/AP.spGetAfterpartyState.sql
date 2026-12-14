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
        t.AudioSearchQuery,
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
        t.AudioSearchQuery,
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
        w.ExternalId,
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
