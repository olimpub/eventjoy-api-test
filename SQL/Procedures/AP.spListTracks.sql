SET ANSI_NULLS ON;
SET QUOTED_IDENTIFIER ON;
GO

CREATE OR ALTER PROCEDURE [AP].[spListTracks]
    @EventID    BIGINT,
    @UserID     BIGINT,
    @Query      NVARCHAR(200) = NULL,
    @SourceType NVARCHAR(20) = NULL
AS
BEGIN
    SET NOCOUNT ON;

    SET @Query = NULLIF(LTRIM(RTRIM(@Query)), N'');
    SET @SourceType = NULLIF(LTRIM(RTRIM(@SourceType)), N'');

    DECLARE @IsDJ BIT = 0;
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

    IF @IsDJ = 0
    BEGIN
        SELECT CAST(-403 AS INT) AS ReturnValue,
               N'Nincs jogosultságod a zenei katalógus megtekintéséhez.' AS ReturnDescription;
        RETURN;
    END

    SELECT CAST(1 AS INT) AS ReturnValue, N'OK' AS ReturnDescription;

    SELECT TOP (200)
        t.Id,
        t.EventId,
        t.Title,
        t.Artist,
        t.Bpm,
        t.Genre,
        t.Era,
        t.EnergyScore,
        t.SourceType,
        t.LocalFilePath,
        t.SpotifyTrackId,
        t.YouTubeVideoId,
        t.AudioSearchQuery,
        t.DurationSeconds,
        t.CreatedAt
    FROM [AP].[Tracks] t
    WHERE t.ActiveFlg = 1
      AND (t.EventId = @EventID OR t.EventId IS NULL)
      AND (@SourceType IS NULL OR t.SourceType = @SourceType)
      AND (
          @Query IS NULL
          OR t.Title LIKE N'%' + @Query + N'%'
          OR t.Artist LIKE N'%' + @Query + N'%'
          OR (t.Artist + N' - ' + t.Title) LIKE N'%' + @Query + N'%'
          OR ISNULL(t.Genre, N'') LIKE N'%' + @Query + N'%'
      )
    ORDER BY
        CASE WHEN t.EventId = @EventID THEN 0 ELSE 1 END,
        t.Artist ASC,
        t.Title ASC,
        t.Id DESC;
END
GO
